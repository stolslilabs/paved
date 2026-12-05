//! The private conversations' messages (#1234 part 2; game-core's `chat.ts`, `messaging-encryption.md` 5 and 7): a
//! sealed envelope the service cannot read. The checks, in this order (the first that fails is the answer): the form (a
//! private conversation of the session's account, a 24-byte nonce and a 1,040-byte ciphertext that give the signed
//! `sealed`, a time within 5 minutes, a counter and key versions from 1), the sender's signature over `Message`, then
//! game-core's rules in their order (a block either way, a reader with no key), the two key versions the directory's,
//! the interval, the counter above the sender's last there, and a reply's target. The requests, the page and the
//! retention are part 3; the overview, the read marks and the socket's events a later part.

use axum::extract::{Path, State};
use axum::response::Response;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use paved_protocol::e2e::player_key;
use paved_protocol::franking::check_envelope;
use paved_protocol::wire::chat::{ChatAuthor, ChatBody, ChatRow, SealedEnvelope, SealedPost};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, TypedMessage};
use rusqlite::{Connection, params};

use crate::refusal::Refusal;
use crate::rules::CHAT_INTERVAL_S;
use crate::store::{hex, sql, time};
use crate::world::{SKEW_S, answer};
use crate::{Player, Social};

fn invalid(detail: &str) -> Refusal {
    Refusal::new(ErrorCode::Invalid, detail)
}

fn not_found() -> Refusal {
    Refusal::new(ErrorCode::NotFound, "no such conversation")
}

/// The other player of the private conversation `id` (`dm:<a>:<b>`, game-core's `privateConversation`: two distinct
/// player keys, sorted) when `me` is one of its two; `not-found` otherwise.
fn other_player(id: &str, me: Felt) -> Result<Felt, Refusal> {
    let mut keys = id.strip_prefix("dm:").ok_or_else(not_found)?.split(':');
    let key = |k: Option<&str>| k.and_then(|k| Felt::from_hex(k).ok().filter(|f| player_key(*f) == k));
    let (Some(a), Some(b), None) = (key(keys.next()), key(keys.next()), keys.next()) else {
        return Err(not_found());
    };
    match (player_key(a) < player_key(b), a == me, b == me) {
        (true, true, _) => Ok(b),
        (true, _, true) => Ok(a),
        _ => Err(not_found()),
    }
}

/// A private conversation as one of its players sees it (game-core's `PrivatePair`), with their last message's time and
/// counter there.
struct Pair {
    blocking: bool,
    blocked: bool,
    last: Option<(u64, i64)>,
    keyed: bool,
}

/// `?1` the player, `?2` the other, `?3` the conversation.
const PAIR: &str = "SELECT \
    EXISTS (SELECT 1 FROM blocks WHERE blocker = ?1 AND blocked = ?2), \
    EXISTS (SELECT 1 FROM blocks WHERE blocker = ?2 AND blocked = ?1), \
    (SELECT max(at) FROM envelopes WHERE conversation = ?3 AND author = ?1), \
    (SELECT max(counter) FROM envelopes WHERE conversation = ?3 AND author = ?1), \
    EXISTS (SELECT 1 FROM keys WHERE account = ?2)";

impl Pair {
    fn read(db: &Connection, me: &str, other: &str, id: &str) -> rusqlite::Result<Pair> {
        db.prepare_cached(PAIR)?.query_row([me, other, id], |r| {
            let last: (Option<i64>, Option<i64>) = (r.get(2)?, r.get(3)?);
            Ok(Pair {
                blocking: r.get(0)?,
                blocked: r.get(1)?,
                last: last.0.zip(last.1).map(|(at, counter)| (time(at), counter)),
                keyed: r.get(4)?,
            })
        })
    }

    /// `privateRefusal`'s block, then a player with no messaging key (`messaging-encryption.md` 5).
    fn refusal(&self) -> Option<ErrorCode> {
        match self {
            p if p.blocking => Some(ErrorCode::Blocking),
            p if p.blocked => Some(ErrorCode::Blocked),
            p if !p.keyed => Some(ErrorCode::NoKey),
            _ => None,
        }
    }

    /// `nextSendAt`: the interval after the player's last message.
    fn next_send_at(&self, now: u64) -> u64 {
        self.last
            .map_or(now, |(at, _)| now.max(at + u64::from(CHAT_INTERVAL_S)))
    }
}

fn row(conversation: &str, id: i64, address: String, at: u64, envelope: Box<SealedEnvelope>) -> ChatRow {
    ChatRow {
        id: id.to_string(),
        conversation: conversation.into(),
        author: ChatAuthor {
            address,
            name: None,
            look: None,
            level: 0,
            league: 0,
            guild_tag: None,
        },
        at,
        body: Some(ChatBody::Sealed { envelope }),
        // Deleting and reporting a sealed message are later parts (#1236).
        may_delete: false,
        may_report: false,
    }
}

impl Social {
    /// Takes `player`'s sealed message to the private conversation `id`, or refuses it; the row kept.
    pub async fn post_private(&self, player: Player, id: &str, envelope: SealedEnvelope) -> Result<ChatRow, Refusal> {
        let other = other_player(id, player.account)?;
        let (now, message) = (self.now(), &envelope.message);
        if message.conversation != id || message.sender != player.account || message.epoch != 0 {
            return Err(invalid("a private message signed by the session's account"));
        }
        let bytes = |b64: &str| STANDARD.decode(b64).map_err(|_| invalid("not base64"));
        check_envelope(message, &bytes(&envelope.nonce)?, &bytes(&envelope.ciphertext)?)
            .map_err(|_| invalid("a 24-byte nonce and a 1,040-byte ciphertext, as signed"))?;
        if message.at.abs_diff(now) > SKEW_S {
            return Err(invalid("the message's time is not within 5 minutes of the service's"));
        }
        let number = |n: u128| i64::try_from(n).ok().filter(|n| *n >= 1);
        let (Some(counter), Some(mine), Some(theirs)) = (
            number(message.counter),
            number(message.sender_version),
            number(message.reader_version),
        ) else {
            return Err(invalid("a counter and key versions from 1"));
        };
        let reply_to = match envelope.reply_to.as_deref() {
            Some(target) => Some(
                target
                    .parse::<i64>()
                    .map_err(|_| invalid("a message's id to reply to"))?,
            ),
            None => None,
        };
        let hash = message.message_hash(self.inner.login.chain_id, player.account);
        self.signed_by(&player, hash, envelope.signature).await?;
        let json = serde_json::to_string(&envelope).map_err(|e| Refusal::internal(&e))?;
        let (id, me) = (id.to_owned(), hex(player.account));
        let (row_id, address) = (id.clone(), me.clone());
        let stored = self
            .db(move |store| {
                store.write(|db| {
                    let tx = db.transaction()?;
                    let pair = Pair::read(&tx, &me, &hex(other), &id)?;
                    if let Some(code) = pair.refusal() {
                        return Ok(Err(Refusal::new(code, "the conversation refuses it")));
                    }
                    let versions = "SELECT count(*) FROM keys WHERE (account = ?1 AND version = ?2) \
                        OR (account = ?3 AND version = ?4)";
                    let known: i64 = tx.query_row(versions, params![me, mine, hex(other), theirs], |r| r.get(0))?;
                    if known != 2 {
                        return Ok(Err(invalid("the key versions are not the directory's")));
                    }
                    if pair.next_send_at(now) > now {
                        return Ok(Err(Refusal::new(ErrorCode::TooFast, "the interval refuses it")));
                    }
                    if pair.last.is_some_and(|(_, last)| last >= counter) {
                        return Ok(Err(invalid("the counter must rise")));
                    }
                    if let Some(target) = reply_to {
                        let found = "SELECT count(*) FROM envelopes WHERE id = ?1 AND conversation = ?2";
                        if tx.query_row(found, params![target, id], |r| r.get::<_, i64>(0))? == 0 {
                            return Ok(Err(Refusal::new(ErrorCode::NotFound, "no such message to reply to")));
                        }
                    }
                    tx.execute(
                        "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![id, me, sql(now), counter, json],
                    )?;
                    let row = tx.last_insert_rowid();
                    tx.commit()?;
                    Ok(Ok(row))
                })
            })
            .await??;
        Ok(row(&row_id, stored, address, now, Box::new(envelope)))
    }
}

/// `POST /v1/conversations/{id}`: a `SealedPost`, answered with the `ChatRow` kept.
pub async fn post(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    body: String,
) -> Result<Response, Refusal> {
    let SealedPost { envelope } = serde_json::from_str(&body).map_err(|_| invalid("not a sealed message"))?;
    answer(serde_json::to_string(
        &social.post_private(player, &id, envelope).await?,
    ))
}
