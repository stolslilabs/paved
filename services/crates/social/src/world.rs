//! The World (#1233; game-core's `chat.ts`, `social.md` 5.2 to 5.4): the checks a World message passes, in game-core's
//! order, and what they read besides the store: the players' levels (from the indexer, kept a minute) and the served word
//! list (`GET /v1/words`). Anyone reads its pages, a guest too (open point 1). A player writes a signed `WorldMessage`
//! (part 3): its signature is checked with the session's key, its counter must rise and its time be within 5 minutes of
//! the service's; then game-core's rules, in their order (the text, level 2, the rates and the repeat), then the reply's
//! target. The text is filtered with the served word list and both texts are kept. The author deletes; another player
//! reports, once (part 4). Each message and deletion is numbered as an event of the World (part 5, `events`) and sent
//! to the sockets (parts 6 and 8, `socket`); the overview is a later part; `services/fixtures/social-rules.json`'s
//! `world` section is replayed against these functions by the tests.
use std::sync::Arc;

use axum::extract::{Path, RawQuery, State};
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::text::{chat_length, filter_words, normal_message};
use paved_protocol::wire::chat::{ChatAuthor, ChatBody, ChatRow, ConversationPage, WorldPost};
use paved_protocol::wire::players::RevealedMessage;
use paved_protocol::wire::social::{ErrorCode, WordList};
use paved_protocol::{Felt, TypedMessage, string_hash, verify};
use rusqlite::{Connection, OptionalExtension, params};
use sha2::{Digest, Sha256};

use crate::levels::{LEVEL_KEPT_S, Levels};
use crate::limits::{Limit, Rule, Subject};
use crate::moderation::{self, MUTE};
use crate::refusal::{Refusal, json};
use crate::rules::{
    CHAT_MESSAGE_MAX, CHAT_PAGE_SIZE, CHAT_WORLD_INTERVAL_S, CHAT_WORLD_MIN_LEVEL, CHAT_WORLD_PER_MINUTE,
};
use crate::store::{hex, sql, time};
use crate::{Player, Social};
use crate::{events, reads};

pub const WORLD: &str = "world";
/// A signed message's time is within this of the service's clock (seconds).
pub const SKEW_S: u64 = 300;
/// The reports a player files, at most (a public write; game-core has no figure for it).
pub const REPORTS_PER_PLAYER: Limit = Limit {
    name: "reports",
    rule: Rule::Window { max: 20, period_s: 60 },
};
/// Past this many levels kept, the stale ones are dropped.
const LEVELS_KEPT_MAX: usize = 10_000;
/// game-core's `CHAT_REPORT_REASONS`.
pub(crate) const REASONS: [&str; 4] = ["spam", "scam", "harassment", "other"];

/// What the World needs besides the store: the players' levels and the word list.
pub struct WorldSetup {
    pub levels: Arc<dyn Levels>,
    /// The word list the database takes while it has none of its own (`moderation::seed_words`): afterwards the
    /// moderators manage it (`paved-services admin words`).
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
        moderation::version(&self.words)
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

/// When the sender may write next (game-core's `nextSendAt`): the interval after the last, a minute after the 10th
/// latest when 10 fall within the last minute.
pub fn next_send_at(sent: &[Sent], now: u64) -> u64 {
    let mut times: Vec<u64> = sent.iter().map(|m| m.at).collect();
    times.sort_unstable_by(|a, b| b.cmp(a));
    let Some(last) = times.first() else { return now };
    let mut next = last + u64::from(CHAT_WORLD_INTERVAL_S);
    if let Some(tenth) = times.get(CHAT_WORLD_PER_MINUTE as usize - 1).filter(|t| now < **t + 60) {
        next = next.max(tenth + 60);
    }
    next.max(now)
}

/// A player's last World messages: the rates need no more.
pub(crate) fn sent(db: &Connection, author: &str) -> rusqlite::Result<Vec<Sent>> {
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

/// The authors whose messages `?1` sees: none they block or mute (`?1` is a player's address, `""` a guest's).
macro_rules! shown {
    () => {
        "author NOT IN (SELECT blocked FROM blocks WHERE blocker = ?1 UNION ALL SELECT muted FROM mutes WHERE muter = ?1)"
    };
}
pub(crate) use shown;

/// The rows of the World as `me` (`""` a guest) is served them: `?1` is `me`. The authors `me` blocks or mutes are left
/// out (`follow.ts`'s `hidesMessages`, `chat.ts`'s `hiddenFrom`).
pub(crate) const ROWS: &str = concat!(
    "SELECT id, author, author_level, at, text, reply_to, deleted_at IS NOT NULL, \
    EXISTS (SELECT 1 FROM reports r WHERE r.conversation = 'world' AND r.message = m.id AND r.reporter = ?1) FROM messages m WHERE conversation = 'world' \
    AND ",
    shown!()
);

pub(crate) fn row(me: &str, r: &rusqlite::Row<'_>) -> rusqlite::Result<ChatRow> {
    let (author, deleted, reported): (String, bool, bool) = (r.get(1)?, r.get(6)?, r.get(7)?);
    let text: Option<String> = r.get(4)?;
    let mine = author == me;
    Ok(ChatRow {
        id: r.get::<_, i64>(0)?.to_string(),
        conversation: WORLD.into(),
        author: ChatAuthor {
            address: author,
            name: None,
            look: None,
            level: r.get::<_, i64>(2)?.try_into().unwrap_or(0),
            league: 0,
            guild_tag: None,
        },
        at: time(r.get(3)?),
        body: text.filter(|_| !deleted).map(|text| ChatBody::Text {
            text,
            reply_to: r.get::<_, Option<i64>>(5).ok().flatten().map(|id| id.to_string()),
        }),
        may_delete: mine && !deleted,
        may_report: !me.is_empty() && !mine && !deleted && !reported,
    })
}

/// The World's last message, as `me` is served it.
pub(crate) fn last_row(db: &Connection, me: &str) -> rusqlite::Result<Option<ChatRow>> {
    db.prepare_cached(&format!("{ROWS} ORDER BY id DESC LIMIT 1"))?
        .query_row([me], |r| row(me, r))
        .optional()
}

/// The author of the World's message `id`, and whether it is deleted.
fn target(db: &Connection, id: i64) -> rusqlite::Result<Option<(String, bool)>> {
    let sql = "SELECT author, deleted_at IS NOT NULL FROM messages WHERE id = ?1 AND conversation = 'world'";
    db.query_row(sql, [id], |r| Ok((r.get(0)?, r.get(1)?))).optional()
}

/// A message id of the path or of a report, `None` when it cannot be one.
fn message_id(id: &str) -> Option<i64> {
    id.parse().ok().filter(|id| *id > 0)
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

    /// A page of the World for `me`: the latest `CHAT_PAGE_SIZE` before the message `before`, oldest first.
    pub async fn world_page(&self, me: Option<Player>, before: Option<i64>) -> Result<ConversationPage, Refusal> {
        let now = self.now();
        let guest = me.is_none();
        // A level that cannot be read refuses the write as `post_world` would: the page says so.
        let level = match &me {
            Some(player) => Some(self.level(player.account).await),
            None => None,
        };
        let me = me.map(|p| hex(p.account)).unwrap_or_default();
        let (mut messages, ((last, unread), muted), sent) = self
            .db(move |store| {
                store.read(|db| {
                    let mut page = db.prepare_cached(&format!("{ROWS} AND id < ?2 ORDER BY id DESC LIMIT ?3"))?;
                    let rows = page.query_map(params![me, before.unwrap_or(i64::MAX), CHAT_PAGE_SIZE + 1], |r| {
                        row(&me, r)
                    })?;
                    let messages = rows.collect::<rusqlite::Result<Vec<_>>>()?;
                    let last = (last_row(db, &me)?, reads::unread(db, &me)?);
                    let muted = moderation::sanction(db, &me, MUTE, now)?.flatten();
                    Ok((
                        messages,
                        (last, muted),
                        if me.is_empty() { Vec::new() } else { sent(db, &me)? },
                    ))
                })
            })
            .await?;
        let older = messages.len() > CHAT_PAGE_SIZE as usize;
        messages.truncate(CHAT_PAGE_SIZE as usize);
        messages.reverse();
        let write_refusal = match level {
            _ if guest => Some(ErrorCode::Unauthenticated),
            Some(Err(refusal)) => Some(refusal.0.code),
            Some(Ok(level)) if level < u64::from(CHAT_WORLD_MIN_LEVEL) => Some(ErrorCode::LevelLow),
            _ if muted.is_some() => Some(ErrorCode::Muted),
            _ => None,
        };
        Ok(ConversationPage {
            before: messages.first().filter(|_| older).map(|m| m.id.clone()),
            conversation: reads::world_summary(last, unread),
            messages,
            standing: None,
            awaits_reply: false,
            write_refusal,
            next_send_at: next_send_at(&sent, now).max(muted.unwrap_or(0)),
        })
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
        let filtered = filter_words(&normal_message(&text), &self.words().await?);
        let (author, kept, hub) = (hex(player.account), filtered.clone(), self.inner.hub.clone());
        let id = self
            .db(move |store| {
                store.write(|db| {
                    let tx = db.transaction()?;
                    if let Some(until) = moderation::sanction(&tx, &author, MUTE, now)? {
                        return Ok(Err(moderation::sanctioned(MUTE, until)));
                    }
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
                    let seq = events::record(&tx, WORLD, id, false)?;
                    let next = next_send_at(&sent(&tx, &author)?, now);
                    // The row as a guest is served it: each socket makes it its reader's.
                    let row = tx.query_row(&format!("{ROWS} AND id = ?2"), params!["", id], |r| row("", r))?;
                    tx.commit()?;
                    hub.message(WORLD, seq, row, next);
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

    /// The author deletes their World message: its texts and signature go, but for a report's (`social.md` 5.2).
    pub async fn delete_world(&self, player: Player, id: &str) -> Result<(), Refusal> {
        let not_found = || Refusal::new(ErrorCode::NotFound, "no such message");
        let id = message_id(id).ok_or_else(not_found)?;
        let (me, now, hub) = (hex(player.account), self.now(), self.inner.hub.clone());
        self.db(move |store| {
            store.write(|db| {
                let db = db.transaction()?;
                let found = target(&db, id)?;
                let refused = match found {
                    None => Some(not_found()),
                    Some((_, true)) => Some(Refusal::new(ErrorCode::Deleted, "the message is deleted already")),
                    Some((author, _)) if author != me => {
                        Some(Refusal::new(ErrorCode::NotAuthor, "another player's message"))
                    }
                    _ => None,
                };
                if let Some(refused) = refused {
                    return Ok(Err(refused));
                }
                db.execute(
                    "UPDATE messages SET text = iif(reported, text, NULL), deleted_at = ?2, original = iif(reported, original, NULL), \
                     signature_r = iif(reported, signature_r, NULL), signature_s = iif(reported, signature_s, NULL) \
                     FROM (SELECT EXISTS (SELECT 1 FROM reports WHERE conversation = 'world' AND message = ?1) AS reported) WHERE id = ?1",
                    params![id, sql(now)],
                )?;
                let seq = events::record(&db, WORLD, id, true)?;
                db.commit()?;
                hub.deleted(WORLD, seq, id, me);
                Ok(Ok(()))
            })
        })
        .await?
    }

    /// `player` reports a World message: another's, not deleted, for one of the four reasons, once (game-core's
    /// `reportRefusal`, its order). Its handling is the moderators' (S6, #1236).
    pub async fn report(&self, player: Player, conversation: &str, message: &str, reason: &str) -> Result<(), Refusal> {
        let not_found = || Refusal::new(ErrorCode::NotFound, "no such message");
        let id = message_id(message)
            .filter(|_| conversation == WORLD)
            .ok_or_else(not_found)?;
        let now = self.now();
        self.limits()
            .check(REPORTS_PER_PLAYER, Subject::Player(player.account), now)
            .map_err(|exceeded| Refusal::limited(ErrorCode::RateLimited, exceeded))?;
        let (me, reason) = (hex(player.account), reason.to_owned());
        self.db(move |store| {
            store.write(|db| {
                let found = target(db, id)?;
                let code = match found {
                    None => return Ok(Err(not_found())),
                    Some((author, _)) if author == me => ErrorCode::SelfTarget,
                    Some((_, true)) => ErrorCode::Deleted,
                    _ if !REASONS.contains(&reason.as_str()) => ErrorCode::Reason,
                    _ => {
                        let added = db.execute(
                            "INSERT OR IGNORE INTO reports (conversation, message, reporter, reason, at) VALUES ('world', ?1, ?2, ?3, ?4)",
                            params![id, me, reason, sql(now)],
                        )?;
                        if added > 0 {
                            return Ok(Ok(()));
                        }
                        ErrorCode::ReportedAlready
                    }
                };
                Ok(Err(Refusal::new(code, "the report is refused")))
            })
        })
        .await?
    }
}

pub(crate) fn answer(body: Result<String, serde_json::Error>) -> Result<Response, Refusal> {
    Ok(json(StatusCode::OK, body.map_err(|e| Refusal::internal(&e))?))
}

/// `GET /v1/words`.
pub async fn words(State(social): State<Social>) -> Result<Response, Refusal> {
    let words = social.words().await?;
    answer(serde_json::to_string(&WordList {
        version: moderation::version(&words),
        words,
    }))
}

/// `GET /v1/conversations/world?before=<id>`: a guest's or a player's page.
pub async fn page(
    State(social): State<Social>,
    me: Option<Player>,
    RawQuery(query): RawQuery,
) -> Result<Response, Refusal> {
    let mut before = None;
    for (key, value) in form_urlencoded::parse(query.unwrap_or_default().as_bytes()) {
        match (key.as_ref(), message_id(&value)) {
            ("before", Some(id)) if before.is_none() => before = Some(id),
            _ => return Err(invalid("the one parameter is before, a message's id")),
        }
    }
    answer(serde_json::to_string(&social.world_page(me, before).await?))
}

/// `POST /v1/conversations/world`: a `WorldPost`, answered with the `ChatRow` kept.
pub async fn post(State(social): State<Social>, player: Player, body: String) -> Result<Response, Refusal> {
    let post: WorldPost = serde_json::from_str(&body).map_err(|_| invalid("not a World message"))?;
    answer(serde_json::to_string(&social.post_world(player, post).await?))
}

/// `POST /v1/conversations/world/messages/{id}/delete`.
pub async fn delete(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
) -> Result<StatusCode, Refusal> {
    social.delete_world(player, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/reports`: a `ReportRequest`; its reason is read as a string, so that an unknown one is refused `reason`. A
/// World report reveals nothing; a guild's or a private conversation's reveals its messages (`moderation`).
pub async fn report(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let mut request: serde_json::Value = serde_json::from_str(&body).map_err(|_| invalid("not a report"))?;
    let revealed: Vec<RevealedMessage> = match request.get_mut("revealed").map(serde_json::Value::take) {
        None | Some(serde_json::Value::Null) => Vec::new(),
        Some(list) => {
            serde_json::from_value(list).map_err(|_| invalid("revealed: messages with their franking keys"))?
        }
    };
    let field = |name: &str| {
        request[name]
            .as_str()
            .ok_or_else(|| invalid("a report names its conversation, message and reason"))
    };
    let (conversation, message, reason) = (field("conversation")?, field("message")?, field("reason")?);
    if conversation == WORLD {
        if !revealed.is_empty() {
            return Err(invalid("a World report reveals nothing: the service holds its texts"));
        }
        social.report(player, conversation, message, reason).await?;
    } else {
        let id = message_id(message).ok_or_else(|| Refusal::new(ErrorCode::NotFound, "no such message"))?;
        social
            .limits()
            .check(REPORTS_PER_PLAYER, Subject::Player(player.account), social.now())
            .map_err(|exceeded| Refusal::limited(ErrorCode::RateLimited, exceeded))?;
        social.report_sealed(player, conversation, id, reason, revealed).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}
