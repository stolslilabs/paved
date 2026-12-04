//! The World (#1233; game-core's `chat.ts`, `social.md` 5.3): the checks a World message passes, in game-core's order,
//! and what they read besides the store: the players' levels (from the indexer, kept a minute) and the served word list
//! (`GET /v1/words`). A player writes a signed `WorldMessage` (part 3): its signature is checked with the session's key,
//! its counter must rise and its time be within 5 minutes of the service's; then game-core's rules, in their order (the
//! text, level 2, the rates and the repeat), then the reply's target. The text is filtered with the served word list and
//! both texts are kept. The routes that read, delete and report come in the next part;
//! `services/fixtures/social-rules.json`'s `world` section is replayed against these functions by the tests.

use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::text::{chat_length, filter_words, normal_message};
use paved_protocol::wire::chat::{ChatAuthor, ChatBody, ChatRow, WorldPost};
use paved_protocol::wire::social::{ErrorCode, WordList};
use paved_protocol::{Felt, TypedMessage, string_hash, verify};
use rusqlite::{Connection, OptionalExtension, params};
use sha2::{Digest, Sha256};

use crate::levels::{LEVEL_KEPT_S, Levels};
use crate::refusal::{Refusal, json};
use crate::rules::{CHAT_MESSAGE_MAX, CHAT_WORLD_INTERVAL_S, CHAT_WORLD_MIN_LEVEL, CHAT_WORLD_PER_MINUTE};
use crate::store::{hex, sql, time};
use crate::{Player, Social};

pub const WORLD: &str = "world";
/// A signed message's time is within this of the service's clock (seconds).
pub const SKEW_S: u64 = 300;
/// Past this many levels kept, the stale ones are dropped.
const LEVELS_KEPT_MAX: usize = 10_000;

/// What the World needs besides the store: the players' levels and the word list.
pub struct WorldSetup {
    pub levels: Arc<dyn Levels>,
    pub words: Vec<String>,
}

impl WorldSetup {
    /// The words of a list file: one a line, blank lines and `#` comments skipped.
    pub fn parse_words(list: &str) -> Vec<String> {
        let words = list.lines().map(str::trim);
        words
            .filter(|w| !w.is_empty() && !w.starts_with('#'))
            .map(String::from)
            .collect()
    }

    /// The list's version (`GET /v1/config`): 0 for none, else the first 4 bytes of the SHA-256 of its lines.
    pub fn version(&self) -> u32 {
        let digest = Sha256::digest(self.words.iter().map(|w| format!("{w}\n")).collect::<String>());
        let version = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]);
        if self.words.is_empty() { 0 } else { version.max(1) }
    }
}

/// What the repeat check compares of a text: the SHA-256 of its normal form in lower case. The store keeps it with a
/// message, so the check still holds once the author deletes the message and its text.
pub fn repeat_key(text: &str) -> [u8; 32] {
    Sha256::digest(normal_message(text).to_lowercase()).into()
}

/// One of the sender's own World messages, as the rates read it: when, and its text's `repeat_key`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Sent {
    pub at: u64,
    pub key: [u8; 32],
}

/// Why a World message is refused, or `None` (game-core's `sendRefusal`, in its order): the text (`empty`,
/// `too-long`), the level (`level-low`), then the rates on the sender's own messages (`sent`, any order): `too-fast`,
/// `per-minute`, `repeat`.
pub fn send_refusal(level: u64, sent: &[Sent], text: &str, now: u64) -> Option<ErrorCode> {
    let normal = normal_message(text);
    if normal.is_empty() {
        return Some(ErrorCode::Empty);
    }
    if chat_length(&normal) > CHAT_MESSAGE_MAX as usize {
        return Some(ErrorCode::TooLong);
    }
    if level < u64::from(CHAT_WORLD_MIN_LEVEL) {
        return Some(ErrorCode::LevelLow);
    }
    // The latest, the first of equals as game-core's stable sort takes it.
    let last = sent.iter().rev().max_by_key(|m| m.at)?;
    let since = |at: u64| i128::from(now) - i128::from(at);
    if since(last.at) < i128::from(CHAT_WORLD_INTERVAL_S) {
        return Some(ErrorCode::TooFast);
    }
    if sent.iter().filter(|m| since(m.at) < 60).count() >= CHAT_WORLD_PER_MINUTE as usize {
        return Some(ErrorCode::PerMinute);
    }
    (last.key == repeat_key(text)).then_some(ErrorCode::Repeat)
}

/// A player's last World messages: the rates need no more.
fn sent(db: &Connection, author: &str) -> rusqlite::Result<Vec<Sent>> {
    db.prepare_cached(
        "SELECT at, repeat_key FROM messages WHERE author = ?1 AND conversation = 'world' ORDER BY id DESC LIMIT ?2",
    )?
    .query_map(params![author, CHAT_WORLD_PER_MINUTE], |r| {
        Ok(Sent {
            at: time(r.get(0)?),
            key: r.get(1)?,
        })
    })?
    .collect()
}

/// The author of the World's message `id`, and whether it is deleted.
fn target(db: &Connection, id: i64) -> rusqlite::Result<Option<(String, bool)>> {
    let sql = "SELECT author, deleted_at IS NOT NULL FROM messages WHERE id = ?1 AND conversation = 'world'";
    db.query_row(sql, [id], |r| Ok((r.get(0)?, r.get(1)?))).optional()
}

impl Social {
    /// `account`'s level, kept `LEVEL_KEPT_S`; `chain-unavailable` when the indexer cannot tell it.
    pub async fn level(&self, account: Felt) -> Result<u64, Refusal> {
        let now = self.now();
        let kept = |levels: &mut std::collections::HashMap<Felt, (u64, u64)>| {
            if levels.len() > LEVELS_KEPT_MAX {
                levels.retain(|_, (_, at)| now < *at + LEVEL_KEPT_S);
            }
            let (level, at) = levels.get(&account)?;
            (now < at + LEVEL_KEPT_S).then_some(*level)
        };
        if let Some(level) = kept(&mut self.inner.levels.lock().unwrap_or_else(|p| p.into_inner())) {
            return Ok(level);
        }
        let level = self.inner.world.levels.level(account).await.map_err(|e| {
            tracing::warn!(error = %e, "a level could not be read from the indexer");
            Refusal::new(ErrorCode::ChainUnavailable, "the chain cannot be read: try again later")
        })?;
        self.inner
            .levels
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(account, (level, now));
        Ok(level)
    }
}

/// A refusal of a message's form (not a rule's).
fn invalid(detail: &str) -> Refusal {
    Refusal::new(ErrorCode::Invalid, detail)
}

impl Social {
    /// Takes `player`'s signed World message, or refuses it; the row kept, as its author is served it.
    pub async fn post_world(&self, player: Player, post: WorldPost) -> Result<ChatRow, Refusal> {
        let WorldPost {
            message,
            text,
            signature,
        } = post;
        let now = self.now();
        if message.conversation != WORLD || message.sender != player.account {
            return Err(invalid("a World message signed by the session's account"));
        }
        if string_hash(&text) != message.text_hash {
            return Err(invalid("the text is not the one signed"));
        }
        if message.at.abs_diff(now) > SKEW_S {
            return Err(invalid("the message's time is not within 5 minutes of the service's"));
        }
        let hash = message.message_hash(self.inner.login.chain_id, player.account);
        if !verify(player.public_key, hash, &signature) {
            return Err(Refusal::new(
                ErrorCode::BadSignature,
                "the signature is not the session's key's",
            ));
        }
        // The text's refusals first, as game-core's order, before the indexer is asked.
        if let Some(code) = send_refusal(u64::from(CHAT_WORLD_MIN_LEVEL), &[], &text, now) {
            return Err(Refusal::new(code, "the text is refused"));
        }
        let level = self.level(player.account).await?;
        let reply_to = match message.reply_to {
            r if r == Felt::ZERO => None,
            r => Some(
                u64::try_from(r)
                    .ok()
                    .and_then(|r| i64::try_from(r).ok())
                    .unwrap_or(i64::MAX),
            ),
        };
        let filtered = filter_words(&normal_message(&text), &self.inner.world.words);
        let (author, kept) = (hex(player.account), filtered.clone());
        let id = self
            .db(move |store| {
                store.write(|db| {
                    let tx = db.transaction()?;
                    let last: Option<String> =
                        tx.query_row("SELECT counter FROM counters WHERE account = ?1", [&author], |r| r.get(0)).optional()?;
                    if last.and_then(|c| c.parse::<u128>().ok()).is_some_and(|c| c >= message.counter) {
                        return Ok(Err(invalid("the counter must rise")));
                    }
                    if let Some(code) = send_refusal(level, &sent(&tx, &author)?, &text, now) {
                        return Ok(Err(Refusal::new(code, "the World's rules refuse it")));
                    }
                    if let Some(target_id) = reply_to {
                        let deleted = target(&tx, target_id)?.map(|(_, deleted)| deleted);
                        match deleted {
                            None => return Ok(Err(Refusal::new(ErrorCode::NotFound, "no such message to reply to"))),
                            Some(true) => return Ok(Err(Refusal::new(ErrorCode::Deleted, "the message replied to is deleted"))),
                            Some(false) => {}
                        }
                    }
                    tx.execute(
                        "INSERT INTO messages (conversation, author, author_level, at, text, original, reply_to, signed_at, \
                         counter, signature_r, signature_s, repeat_key) VALUES ('world', ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
                        params![author, level as i64, sql(now), kept, text, reply_to, sql(message.at), message.counter.to_string(),
                            hex(signature.r), hex(signature.s),
                            repeat_key(&text)],
                    )?;
                    let id = tx.last_insert_rowid();
                    tx.execute(
                        "INSERT INTO counters (account, counter) VALUES (?1, ?2) \
                         ON CONFLICT (account) DO UPDATE SET counter = excluded.counter",
                        params![author, message.counter.to_string()],
                    )?;
                    tx.commit()?;
                    Ok(Ok(id))
                })
            })
            .await??;
        let address = hex(player.account);
        Ok(ChatRow {
            id: id.to_string(),
            conversation: WORLD.into(),
            author: ChatAuthor {
                address,
                name: None,
                look: None,
                level,
                league: 0,
                guild_tag: None,
            },
            at: now,
            body: Some(ChatBody::Text {
                text: filtered,
                reply_to: reply_to.map(|id| id.to_string()),
            }),
            may_delete: true,
            may_report: false,
        })
    }
}

fn answer(body: Result<String, serde_json::Error>) -> Result<Response, Refusal> {
    Ok(json(StatusCode::OK, body.map_err(|e| Refusal::internal(&e))?))
}

/// `GET /v1/words`.
pub async fn words(State(social): State<Social>) -> Result<Response, Refusal> {
    let setup = &social.inner.world;
    answer(serde_json::to_string(&WordList {
        version: setup.version(),
        words: setup.words.clone(),
    }))
}

/// `POST /v1/conversations/world`: a `WorldPost`, answered with the `ChatRow` kept.
pub async fn post(State(social): State<Social>, player: Player, body: String) -> Result<Response, Refusal> {
    let post: WorldPost = serde_json::from_str(&body).map_err(|_| invalid("not a World message"))?;
    answer(serde_json::to_string(&social.post_world(player, post).await?))
}
