//! The private conversations (#1234 parts 2 and 3; game-core's `chat.ts`, `messaging-encryption.md` 5 and 7): a sealed
//! envelope the service cannot read. The checks, in this order (the first that fails is the answer): the form (a
//! private conversation of the session's account, a 24-byte nonce and a 1,040-byte ciphertext that give the signed
//! `sealed`, a time within 5 minutes, a counter and key versions from 1), the sender's signature over `Message`, then
//! game-core's rules in their order (a block either way, a declined request, a reader with no key), the two key versions
//! the directory's, the interval, the counter above the sender's last there, and a reply's target.
//! Friends talk directly; a stranger's first message waits in the other's Requests until they write or accept, and a
//! declined request refuses the next (part 3). Guildmates write in their guild's conversation (`guild_chat`, part 4).
//! The messages are kept a year. The overview, the read marks and the socket's events of
//! these conversations are a later part.

use axum::extract::{Path, RawQuery, State};
use axum::http::StatusCode;
use axum::response::Response;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use paved_protocol::e2e::player_key;
use paved_protocol::franking::check_envelope;
use paved_protocol::wire::chat::{
    AnswerRequest, ChatAuthor, ChatBody, ChatKind, ChatRow, ConversationPage, ConversationSummary, PrivateStanding,
    SealedEnvelope, SealedPost,
};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, TypedMessage};
use rusqlite::types::Type;
use rusqlite::{Connection, params};

use crate::guild_chat::guild_of;
use crate::profiles::public;
use crate::refusal::Refusal;
use crate::rules::{CHAT_INTERVAL_S, CHAT_PAGE_SIZE, CHAT_RETENTION_PRIVATE_S};
use crate::store::{hex, sql, time};
use crate::world::{SKEW_S, answer};
use crate::{Player, Social};

pub(crate) fn invalid(detail: &str) -> Refusal {
    Refusal::new(ErrorCode::Invalid, detail)
}

pub(crate) fn not_found() -> Refusal {
    Refusal::new(ErrorCode::NotFound, "no such conversation")
}

/// The other player of the private conversation `id` (`dm:<a>:<b>`, game-core's `privateConversation`: two distinct
/// player keys, sorted) when `me` is one of its two; `not-found` otherwise.
pub(crate) fn other_player(id: &str, me: Felt) -> Result<Felt, Refusal> {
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
    related: bool,
    mine: (bool, bool),
    theirs: (bool, bool),
    they_wrote: bool,
    blocking: bool,
    blocked: bool,
    last: Option<(u64, i64)>,
    keyed: bool,
}

/// `?1` the player, `?2` the other, `?3` the conversation, `?4` the time before which messages are no longer kept.
const PAIR: &str = "SELECT \
    EXISTS (SELECT 1 FROM follows WHERE follower = ?1 AND followed = ?2) \
      AND EXISTS (SELECT 1 FROM follows WHERE follower = ?2 AND followed = ?1), \
    coalesce((SELECT accepted FROM sides WHERE player = ?1 AND conversation = ?3), 0), \
    coalesce((SELECT declined FROM sides WHERE player = ?1 AND conversation = ?3), 0), \
    coalesce((SELECT accepted FROM sides WHERE player = ?2 AND conversation = ?3), 0), \
    coalesce((SELECT declined FROM sides WHERE player = ?2 AND conversation = ?3), 0), \
    EXISTS (SELECT 1 FROM envelopes WHERE conversation = ?3 AND author = ?2 AND at > ?4), \
    EXISTS (SELECT 1 FROM blocks WHERE blocker = ?1 AND blocked = ?2), \
    EXISTS (SELECT 1 FROM blocks WHERE blocker = ?2 AND blocked = ?1), \
    (SELECT max(at) FROM envelopes WHERE conversation = ?3 AND author = ?1), \
    (SELECT max(counter) FROM envelopes WHERE conversation = ?3 AND author = ?1), \
    EXISTS (SELECT 1 FROM keys WHERE account = ?2) AND EXISTS (SELECT 1 FROM players WHERE account = ?2)";

impl Pair {
    /// The pair at `now`: a request whose messages are no longer kept has lapsed.
    fn read(db: &Connection, (me, other): (&str, &str), id: &str, now: u64) -> rusqlite::Result<Pair> {
        db.prepare_cached(PAIR)?
            .query_row(params![me, other, id, kept_since(now)], |r| {
                let last: (Option<i64>, Option<i64>) = (r.get(8)?, r.get(9)?);
                Ok(Pair {
                    related: r.get(0)?,
                    mine: (r.get(1)?, r.get(2)?),
                    theirs: (r.get(3)?, r.get(4)?),
                    they_wrote: r.get(5)?,
                    blocking: r.get(6)?,
                    blocked: r.get(7)?,
                    last: last.0.zip(last.1).map(|(at, counter)| (time(at), counter)),
                    keyed: r.get(10)?,
                })
            })
    }

    /// `privateStanding`.
    fn standing(&self) -> PrivateStanding {
        match self {
            p if p.related || p.mine.0 => PrivateStanding::Open,
            p if p.mine.1 => PrivateStanding::Declined,
            p if p.they_wrote => PrivateStanding::Request,
            _ => PrivateStanding::None,
        }
    }

    /// `privateRefusal`, then a player with no messaging key (`messaging-encryption.md` 5): an account whose data was
    /// deleted on request has none to write to (its keys, kept only to check and open the messages already sent, have
    /// no player; `deletion`), so no new message extends what is kept of it.
    fn refusal(&self) -> Option<ErrorCode> {
        match self {
            p if p.blocking => Some(ErrorCode::Blocking),
            p if p.blocked => Some(ErrorCode::Blocked),
            p if !p.related && !p.theirs.0 && p.theirs.1 => Some(ErrorCode::Declined),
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

/// A number of a message (a counter, a key version, an epoch) from 1, as SQLite's integer.
pub(crate) fn from_one(n: u128) -> Option<i64> {
    i64::try_from(n).ok().filter(|n| *n >= 1)
}

/// The form every sealed envelope has, before its conversation's checks: a 24-byte nonce and a 1,040-byte ciphertext that
/// give the signed `sealed`, a time within 5 minutes, a counter and the sender's key version from 1, a reply's target as
/// a message's id. Answers the counter, the version and the target.
pub(crate) fn form(envelope: &SealedEnvelope, now: u64) -> Result<(i64, i64, Option<i64>), Refusal> {
    let message = &envelope.message;
    let bytes = |b64: &str| STANDARD.decode(b64).map_err(|_| invalid("not base64"));
    check_envelope(message, &bytes(&envelope.nonce)?, &bytes(&envelope.ciphertext)?)
        .map_err(|_| invalid("a 24-byte nonce and a 1,040-byte ciphertext, as signed"))?;
    if message.at.abs_diff(now) > SKEW_S {
        return Err(invalid("the message's time is not within 5 minutes of the service's"));
    }
    let (Some(counter), Some(version)) = (from_one(message.counter), from_one(message.sender_version)) else {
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
    Ok((counter, version, reply_to))
}

/// The messages kept: those of the last year.
fn kept_since(now: u64) -> i64 {
    sql(now.saturating_sub(u64::from(CHAT_RETENTION_PRIVATE_S)))
}

/// `id`'s messages as `me` is served them, the latest `limit` before `before` and after `since`, the latest first: none
/// of an author `me` blocks, nor with `muted` (a guild's conversation) one `me` mutes (`hiddenFrom`: a mute leaves private
/// messages be; one's own are never hidden).
pub(crate) fn rows(
    db: &Connection,
    (id, me): (&str, &str),
    before: i64,
    (limit, since): (u32, i64),
    muted: bool,
) -> rusqlite::Result<Vec<ChatRow>> {
    let sql = if muted {
        "SELECT id, author, at, envelope, deleted_at IS NOT NULL FROM envelopes WHERE conversation = ?1 AND id < ?2 AND at > ?3 AND \
        (author = ?4 OR author NOT IN (SELECT blocked FROM blocks WHERE blocker = ?4 \
        UNION ALL SELECT muted FROM mutes WHERE muter = ?4)) ORDER BY id DESC LIMIT ?5"
    } else {
        "SELECT id, author, at, envelope, deleted_at IS NOT NULL FROM envelopes WHERE conversation = ?1 AND id < ?2 AND at > ?3 AND \
        author NOT IN (SELECT blocked FROM blocks WHERE blocker = ?4) ORDER BY id DESC LIMIT ?5"
    };
    let mut query = db.prepare_cached(sql)?;
    let rows = query.query_map(params![id, before, since, me, limit], |r| {
        let (author, deleted): (String, bool) = (r.get(1)?, r.get(4)?);
        // A message a moderator deleted is served with no body ("Message deleted"); a reader reports another's.
        let envelope = match deleted {
            true => None,
            false => Some(
                serde_json::from_str(&r.get::<_, String>(3)?)
                    .map_err(|e| rusqlite::Error::FromSqlConversionFailure(3, Type::Text, e.into()))?,
            ),
        };
        let mut row = row(id, r.get(0)?, author, time(r.get(2)?), envelope);
        row.may_report = !deleted && row.author.address != me;
        Ok(row)
    })?;
    rows.collect()
}

pub(crate) fn row(
    conversation: &str,
    id: i64,
    address: String,
    at: u64,
    envelope: Option<Box<SealedEnvelope>>,
) -> ChatRow {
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
        body: envelope.map(|envelope| ChatBody::Sealed { envelope }),
        // A sender's own deletion of a sealed message is a later part (#1236); the moderators' is `moderation`'s.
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
        let (counter, mine, reply_to) = form(&envelope, now)?;
        let theirs = from_one(message.reader_version).ok_or_else(|| invalid("a counter and key versions from 1"))?;
        let hash = message.message_hash(self.inner.login.chain_id, player.account);
        self.signed_by(&player, hash, envelope.signature).await?;
        let json = serde_json::to_string(&envelope).map_err(|e| Refusal::internal(&e))?;
        let (id, me) = (id.to_owned(), hex(player.account));
        let (row_id, address) = (id.clone(), me.clone());
        let stored = self
            .db(move |store| {
                store.write(|db| {
                    let tx = db.transaction()?;
                    let pair = Pair::read(&tx, (&me, &hex(other)), &id, now)?;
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
                        let found = "SELECT count(*) FROM envelopes WHERE id = ?1 AND conversation = ?2 AND at > ?3";
                        if tx.query_row(found, params![target, id, kept_since(now)], |r| r.get::<_, i64>(0))? == 0 {
                            return Ok(Err(Refusal::new(ErrorCode::NotFound, "no such message to reply to")));
                        }
                    }
                    tx.execute(
                        "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![id, me, sql(now), counter, json],
                    )?;
                    let row = tx.last_insert_rowid();
                    side(&tx, &me, &id, true)?;
                    tx.commit()?;
                    Ok(Ok(row))
                })
            })
            .await??;
        Ok(row(&row_id, stored, address, now, Some(Box::new(envelope))))
    }

    /// `player` accepts or declines the other's request in `id` (`answerRequestRefusal`).
    pub async fn answer_private(&self, player: Player, id: &str, accept: bool) -> Result<(), Refusal> {
        let other = other_player(id, player.account)?;
        let (now, id, me) = (self.now(), id.to_owned(), hex(player.account));
        self.db(move |store| {
            store.write(|db| {
                let tx = db.transaction()?;
                if Pair::read(&tx, (&me, &hex(other)), &id, now)?.standing() != PrivateStanding::Request {
                    return Ok(Err(Refusal::new(ErrorCode::NotARequest, "no request waits here")));
                }
                side(&tx, &me, &id, accept)?;
                tx.commit()?;
                Ok(Ok(()))
            })
        })
        .await?
    }

    /// A page of the private conversation `id` for `player`: the latest `CHAT_PAGE_SIZE` before the message `before`,
    /// oldest first, with the conversation's standing for them.
    pub async fn private_page(
        &self,
        player: Player,
        id: &str,
        before: Option<i64>,
    ) -> Result<ConversationPage, Refusal> {
        let other = other_player(id, player.account)?;
        let (now, conversation, me) = (self.now(), id.to_owned(), hex(player.account));
        let (mut messages, last, pair) = self
            .db(move |store| {
                store.read(|db| {
                    let key = (conversation.as_str(), me.as_str());
                    let since = kept_since(now);
                    let messages = rows(db, key, before.unwrap_or(i64::MAX), (CHAT_PAGE_SIZE + 1, since), false)?;
                    let last = rows(db, key, i64::MAX, (1, since), false)?.pop();
                    Ok((messages, last, Pair::read(db, (&me, &hex(other)), &conversation, now)?))
                })
            })
            .await?;
        let facts = self.facts(other).await.unwrap_or_default();
        let last_seen = self
            .db(move |store| store.last_seen(Some(player.account), other))
            .await?;
        let older = messages.len() > CHAT_PAGE_SIZE as usize;
        messages.truncate(CHAT_PAGE_SIZE as usize);
        messages.reverse();
        Ok(ConversationPage {
            conversation: ConversationSummary {
                id: id.into(),
                kind: ChatKind::Private,
                guild: None,
                other: Some(public(other, facts, last_seen)),
                last,
                // The read marks of the private conversations are a later part.
                unread: 0,
            },
            before: messages.first().filter(|_| older).map(|m| m.id.clone()),
            messages,
            standing: Some(pair.standing()),
            awaits_reply: !pair.related && !pair.theirs.0,
            write_refusal: pair.refusal(),
            next_send_at: pair.next_send_at(now),
        })
    }
}

/// Writes `me`'s side of `id`: accepted (they wrote or accepted, which clears a decline), or declined.
fn side(db: &Connection, me: &str, id: &str, accepted: bool) -> rusqlite::Result<()> {
    db.prepare_cached(
        "INSERT INTO sides (player, conversation, accepted, declined) VALUES (?1, ?2, ?3, NOT ?3) \
         ON CONFLICT (player, conversation) DO UPDATE SET accepted = excluded.accepted OR accepted, \
         declined = excluded.declined",
    )?
    .execute(params![me, id, accepted])
    .map(drop)
}

/// `GET /v1/conversations/{id}?before=<id>` of a guild's or a private conversation.
pub async fn page(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    RawQuery(query): RawQuery,
) -> Result<Response, Refusal> {
    let mut before = None;
    for (key, value) in form_urlencoded::parse(query.unwrap_or_default().as_bytes()) {
        match (key.as_ref(), value.parse::<i64>()) {
            ("before", Ok(id)) if before.is_none() => before = Some(id),
            _ => return Err(invalid("the one parameter is before, a message's id")),
        }
    }
    match guild_of(&id) {
        Some(guild) => answer(serde_json::to_string(&social.guild_page(player, guild, before).await?)),
        None => answer(serde_json::to_string(&social.private_page(player, &id, before).await?)),
    }
}

/// `POST /v1/conversations/{id}`, a guild's or a private one: a `SealedPost`, answered with the `ChatRow` kept.
pub async fn post(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    body: String,
) -> Result<Response, Refusal> {
    let SealedPost { envelope } = serde_json::from_str(&body).map_err(|_| invalid("not a sealed message"))?;
    match guild_of(&id) {
        Some(guild) => answer(serde_json::to_string(
            &social.post_guild(player, guild, envelope).await?,
        )),
        None => answer(serde_json::to_string(
            &social.post_private(player, &id, envelope).await?,
        )),
    }
}

/// `POST /v1/conversations/{id}/answer`: an `AnswerRequest`.
pub async fn answer_request(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    body: String,
) -> Result<StatusCode, Refusal> {
    let AnswerRequest { accept } = serde_json::from_str(&body).map_err(|_| invalid("not an answer"))?;
    social.answer_private(player, &id, accept).await?;
    Ok(StatusCode::NO_CONTENT)
}
