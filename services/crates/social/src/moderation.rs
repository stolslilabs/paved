//! Moderation (S6, #1236 part 1; `social.md` 5.2, `messaging-encryption.md` 8): the reports' queue and the moderators'
//! actions. A World report names a message whose original signed text the service holds; a guild's or a private
//! conversation's report reveals the reported message and up to the 5 before it, each text with its franking key, and
//! enters the queue only when every one gives the commitment its sender signed: the queue keeps those texts, never the
//! keys, and nothing else of the conversation is readable. A stored envelope's signature was checked against its
//! sender's session key when the service took it: the row is the acceptance record `messaging-encryption.md` 8 names. The moderators act from the host's command line
//! (`paved-services admin`), on the database file, never over the network: they list and show the reports, handle
//! them, delete a message, mute an account in the World for a time, ban an address (its sessions end, its logins are
//! refused, with or without an end), and manage the World's word list. Each action is appended to `moderation_log`,
//! which the database itself refuses to edit (its triggers); the player sees a ban or a mute, with its end, in the
//! refusal (`banned`, `muted`, `retry_at`) and on the World's page (`write_refusal`, `next_send_at`).

use paved_protocol::e2e::{KEY_BYTES, Opened};
use paved_protocol::franking::{FrankingKey, verify_report};
use paved_protocol::wire::chat::SealedEnvelope;
use paved_protocol::wire::players::RevealedMessage;
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, string_hash};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::guild_chat::guild_of;
use crate::private::{not_found, other_player};
use crate::refusal::Refusal;
use crate::store::{self, Store, hex, sql, time};
use crate::world::{REASONS, WORLD};
use crate::{Player, Social, events};

pub const BAN: &str = "ban";
pub const MUTE: &str = "mute";
/// A sealed report reveals the reported message and at most this many before it.
pub const REVEALED_BEFORE: i64 = 5;
/// The World's messages a report shows on each side of the reported one (their filtered texts).
pub(crate) const AROUND: i64 = 5;
/// A moderator's name: what the log keeps of who acted.
const MODERATOR_MAX: usize = 64;
/// A word of the list, at most (characters).
const WORD_MAX: usize = 64;

/// How a sanction in force is kept once its account's data is deleted on request (`deletion`): under the SHA-256 of its
/// address, so that it still holds and a search of the file for the address no longer finds it.
pub fn sealed_account(account: &str) -> String {
    let digest = Sha256::digest(account.as_bytes());
    let hex: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
    format!("sha256:{hex}")
}

/// The end of `account`'s sanction of `kind` in force at `now` (kept under its address, or under its sealed form after a
/// deletion): `Some(None)` for one with no end.
pub(crate) fn sanction(db: &Connection, account: &str, kind: &str, now: u64) -> rusqlite::Result<Option<Option<u64>>> {
    let until = "SELECT until FROM sanctions WHERE account IN (?1, ?4) AND kind = ?2 AND (until IS NULL OR until > ?3) \
        ORDER BY until IS NOT NULL, until DESC LIMIT 1";
    db.prepare_cached(until)?
        .query_row(params![account, kind, sql(now), sealed_account(account)], |r| {
            Ok(r.get::<_, Option<i64>>(0)?.map(time))
        })
        .optional()
}

/// The refusal of a write by a player under a sanction, with its end.
pub(crate) fn sanctioned(kind: &str, until: Option<u64>) -> Refusal {
    let mut refusal = match kind {
        BAN => Refusal::new(ErrorCode::Banned, "banned from the service by a moderator"),
        _ => Refusal::new(ErrorCode::Muted, "muted in the World by a moderator"),
    };
    refusal.0.retry_at = until;
    refusal
}

/// The World's word list, in its order.
pub fn words(db: &Connection) -> rusqlite::Result<Vec<String>> {
    let mut query = db.prepare_cached("SELECT word FROM words ORDER BY rowid")?;
    let rows = query.query_map([], |r| r.get(0))?;
    rows.collect()
}

/// A list's version (`GET /v1/config`): 0 for none, else the first 4 bytes of the SHA-256 of its lines.
pub fn version(words: &[String]) -> u32 {
    let digest = Sha256::digest(words.iter().map(|w| format!("{w}\n")).collect::<String>());
    let version = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]);
    if words.is_empty() { 0 } else { version.max(1) }
}

/// The list of `--social-words` taken as the database's, once: while it holds no word and no moderator ever changed it.
pub(crate) fn seed_words(store: &Store, seed: &[String]) -> store::Result<()> {
    store.write(|db| {
        let tx = db.transaction()?;
        let touched =
            "SELECT EXISTS (SELECT 1 FROM words) OR EXISTS (SELECT 1 FROM moderation_log WHERE action LIKE 'word-%')";
        if !tx.query_row(touched, [], |r| r.get::<_, bool>(0))? {
            for word in seed {
                tx.execute("INSERT OR IGNORE INTO words (word) VALUES (?1)", [word])?;
            }
        }
        tx.commit()?;
        Ok(())
    })
}

/// A franking key as a report sends it: 64 hexadecimal digits.
fn franking_key(text: &str) -> Option<FrankingKey> {
    let mut bytes = [0u8; KEY_BYTES];
    if text.len() != KEY_BYTES * 2 || !text.is_ascii() {
        return None;
    }
    for (n, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&text[2 * n..2 * n + 2], 16).ok()?;
    }
    Some(FrankingKey::from_bytes(bytes))
}

/// The revealed messages proved, oldest first, as kept: (id, author, time signed, text). `window` is the reported message
/// and the ones before it, the latest first, as stored: (id, author, envelope). A message revealed twice, outside the
/// window, or whose text and key do not give its signed commitment refuses the whole report.
fn proved(window: &[(i64, String, String)], revealed: &[RevealedMessage]) -> Option<Vec<(i64, String, u64, String)>> {
    let mut kept: Vec<(i64, String, u64, String)> = Vec::with_capacity(revealed.len());
    for shown in revealed {
        let id = shown.id.parse::<i64>().ok()?;
        let (_, author, envelope) = window.iter().find(|(stored, ..)| *stored == id)?;
        let envelope: SealedEnvelope = serde_json::from_str(envelope).ok()?;
        let opened = Opened {
            text: shown.text.clone(),
            franking_key: franking_key(&shown.franking_key)?,
        };
        verify_report(&envelope.message, &opened).ok()?;
        if kept.iter().any(|(k, ..)| *k == id) {
            return None;
        }
        kept.push((id, author.clone(), envelope.message.at, opened.text));
    }
    kept.sort_by_key(|(id, ..)| *id);
    Some(kept)
}

impl Social {
    /// `player` reports a message of a guild's or a private conversation they read, revealing it and up to the 5 before
    /// it: game-core's `reportRefusal` in its order, then the proofs (`invalid` for any that fails).
    pub(crate) async fn report_sealed(
        &self,
        player: Player,
        conversation: &str,
        message: i64,
        reason: &str,
        revealed: Vec<RevealedMessage>,
    ) -> Result<(), Refusal> {
        match guild_of(conversation) {
            Some(guild) => {
                self.member_of(&player, guild).await.map_err(|e| match e.0.code {
                    ErrorCode::NotInGuild | ErrorCode::NotFound => not_found(),
                    _ => e,
                })?;
            }
            None => {
                other_player(conversation, player.account)?;
            }
        }
        let (me, now) = (hex(player.account), self.now());
        let (conversation, reason) = (conversation.to_owned(), reason.to_owned());
        self.db(move |store| {
            store.write(|db| {
                let tx = db.transaction()?;
                let window = "SELECT id, author, envelope, deleted_at IS NOT NULL FROM envelopes \
                    WHERE conversation = ?1 AND id <= ?2 ORDER BY id DESC LIMIT ?3";
                let mut query = tx.prepare_cached(window)?;
                let rows = query.query_map(params![conversation, message, REVEALED_BEFORE + 1], |r| {
                    Ok(((r.get(0)?, r.get(1)?, r.get(2)?), r.get::<_, bool>(3)?))
                })?;
                let window: Vec<((i64, String, String), bool)> = rows.collect::<rusqlite::Result<_>>()?;
                drop(query);
                let code = match window.first() {
                    Some(((id, ..), _)) if *id != message => return Ok(Err(not_found())),
                    None => return Ok(Err(not_found())),
                    Some(((_, author, _), _)) if *author == me => ErrorCode::SelfTarget,
                    Some((_, true)) => ErrorCode::Deleted,
                    _ if !REASONS.contains(&reason.as_str()) => ErrorCode::Reason,
                    _ => {
                        let filed = "SELECT EXISTS (SELECT 1 FROM reports WHERE conversation = ?1 AND message = ?2 AND reporter = ?3)";
                        if tx.query_row(filed, params![conversation, message, me], |r| r.get::<_, bool>(0))? {
                            ErrorCode::ReportedAlready
                        } else {
                            let window: Vec<_> = window.into_iter().filter(|(_, deleted)| !deleted).map(|(w, _)| w).collect();
                            let proved = proved(&window, &revealed).filter(|kept| kept.iter().any(|(id, ..)| *id == message));
                            let Some(kept) = proved else {
                                return Ok(Err(Refusal::new(
                                    ErrorCode::Invalid,
                                    "the reported message and the ones revealed with it must give their signed commitments",
                                )));
                            };
                            tx.execute(
                                "INSERT INTO reports (conversation, message, reporter, reason, at) VALUES (?1, ?2, ?3, ?4, ?5)",
                                params![conversation, message, me, reason, sql(now)],
                            )?;
                            let report = tx.last_insert_rowid();
                            for (id, author, at, text) in kept {
                                tx.execute(
                                    "INSERT INTO revealed (report, message, author, at, text) VALUES (?1, ?2, ?3, ?4, ?5)",
                                    params![report, id, author, sql(at), text],
                                )?;
                            }
                            tx.commit()?;
                            return Ok(Ok(()));
                        }
                    }
                };
                Ok(Err(Refusal::new(code, "the report is refused")))
            })
        })
        .await?
    }
}

/// What a moderator's command answers: its JSON, or why it is refused (nothing was written then).
pub type Outcome = std::result::Result<Value, String>;

/// A moderator at the host's command line: who they are and the time of their actions.
pub struct Moderator<'a> {
    store: &'a Store,
    name: String,
    now: u64,
}

fn report_json(r: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    Ok(json!({
        "id": r.get::<_, i64>(0)?,
        "conversation": r.get::<_, String>(1)?,
        "message": r.get::<_, i64>(2)?.to_string(),
        "reporter": r.get::<_, String>(3)?,
        "reason": r.get::<_, String>(4)?,
        "at": time(r.get(5)?),
        "handled_at": r.get::<_, Option<i64>>(6)?.map(time),
        "handled_by": r.get::<_, Option<String>>(7)?,
    }))
}

const REPORT: &str = "SELECT id, conversation, message, reporter, reason, at, handled_at, handled_by FROM reports";

/// The reports, the oldest first: the open ones, or every one with `all`.
pub fn reports(store: &Store, all: bool) -> store::Result<Vec<Value>> {
    store.read(|db| {
        let filter = if all { "" } else { " WHERE handled_at IS NULL" };
        let mut query = db.prepare(&format!("{REPORT}{filter} ORDER BY id"))?;
        let rows = query.query_map([], report_json)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    })
}

/// One report as its moderator reads it. A World report: the message's original signed text, its signature and signed
/// fields, its filtered text, and the filtered texts of the 5 messages on each side of it. A sealed report: the messages
/// its reporter revealed and proved, and nothing else of the conversation.
pub fn report(store: &Store, id: i64) -> store::Result<Outcome> {
    store.read(|db| {
        let Some(mut report) = db.query_row(&format!("{REPORT} WHERE id = ?1"), [id], report_json).optional()? else {
            return Ok(Err(format!("no report {id}")));
        };
        let message = report["message"].as_str().and_then(|m| m.parse::<i64>().ok()).unwrap_or(0);
        if report["conversation"] == WORLD {
            let reported = "SELECT id, author, at, text, original, signed_at, counter, reply_to, signature_r, signature_s, \
                deleted_at FROM messages WHERE id = ?1";
            report["reported"] = db
                .query_row(reported, [message], |r| {
                    let original: Option<String> = r.get(4)?;
                    Ok(json!({
                        "id": r.get::<_, i64>(0)?.to_string(),
                        "author": r.get::<_, String>(1)?,
                        "at": time(r.get(2)?),
                        "text": r.get::<_, Option<String>>(3)?,
                        "original": original,
                        "text_hash": original.as_deref().map(|o| hex(string_hash(o))),
                        "signed_at": time(r.get(5)?),
                        "counter": r.get::<_, String>(6)?,
                        "reply_to": r.get::<_, Option<i64>>(7)?.map(|id| id.to_string()),
                        "signature": { "r": r.get::<_, Option<String>>(8)?, "s": r.get::<_, Option<String>>(9)? },
                        "deleted_at": r.get::<_, Option<i64>>(10)?.map(time),
                    }))
                })
                .optional()?
                .unwrap_or(Value::Null);
            let around = "SELECT id, author, at, text FROM messages WHERE id IN \
                (SELECT id FROM (SELECT id FROM messages WHERE conversation = 'world' AND id < ?1 ORDER BY id DESC LIMIT ?2) \
                UNION ALL SELECT id FROM (SELECT id FROM messages WHERE conversation = 'world' AND id > ?1 ORDER BY id LIMIT ?2)) \
                ORDER BY id";
            let mut query = db.prepare(around)?;
            let rows = query.query_map(params![message, AROUND], |r| {
                Ok(json!({
                    "id": r.get::<_, i64>(0)?.to_string(),
                    "author": r.get::<_, String>(1)?,
                    "at": time(r.get(2)?),
                    "text": r.get::<_, Option<String>>(3)?,
                }))
            })?;
            report["around"] = Value::Array(rows.collect::<rusqlite::Result<_>>()?);
        } else {
            let mut query = db.prepare("SELECT message, author, at, text FROM revealed WHERE report = ?1 ORDER BY message")?;
            let rows = query.query_map([id], |r| {
                Ok(json!({
                    "id": r.get::<_, i64>(0)?.to_string(),
                    "author": r.get::<_, String>(1)?,
                    "at": time(r.get(2)?),
                    "text": r.get::<_, String>(3)?,
                }))
            })?;
            report["revealed"] = Value::Array(rows.collect::<rusqlite::Result<_>>()?);
        }
        Ok(Ok(report))
    })
}

/// The log, the latest `limit` entries, oldest first.
pub fn log(store: &Store, limit: u32) -> store::Result<Vec<Value>> {
    store.read(|db| {
        let mut query = db.prepare(
            "SELECT * FROM (SELECT id, at, moderator, action, target, detail FROM moderation_log ORDER BY id DESC LIMIT ?1) \
             ORDER BY id",
        )?;
        let rows = query.query_map([limit], |r| {
            let detail: String = r.get(5)?;
            Ok(json!({
                "id": r.get::<_, i64>(0)?,
                "at": time(r.get(1)?),
                "moderator": r.get::<_, String>(2)?,
                "action": r.get::<_, String>(3)?,
                "target": r.get::<_, String>(4)?,
                "detail": serde_json::from_str::<Value>(&detail).unwrap_or(Value::String(detail)),
            }))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    })
}

/// Appends one action to the log.
pub(crate) fn logged(
    db: &Connection,
    (at, moderator): (u64, &str),
    action: &str,
    target: &str,
    detail: &Value,
) -> rusqlite::Result<()> {
    db.execute(
        "INSERT INTO moderation_log (at, moderator, action, target, detail) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![sql(at), moderator, action, target, detail.to_string()],
    )?;
    Ok(())
}

impl<'a> Moderator<'a> {
    /// `name` acting at `now`: a name of 1 to 64 characters, no control character.
    pub fn new(store: &'a Store, name: &str, now: u64) -> std::result::Result<Moderator<'a>, String> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > MODERATOR_MAX || name.chars().any(char::is_control) {
            return Err(format!(
                "a moderator's name is 1 to {MODERATOR_MAX} characters, none a control one"
            ));
        }
        Ok(Moderator {
            store,
            name: name.to_owned(),
            now,
        })
    }

    /// Runs `f` in one transaction of the writer, its action logged in it; a refusal writes nothing.
    pub(crate) fn act(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>, (u64, &str)) -> rusqlite::Result<Outcome>,
    ) -> store::Result<Outcome> {
        self.store.write(|db| {
            let tx = db.transaction()?;
            let outcome = f(&tx, (self.now, &self.name))?;
            if outcome.is_ok() {
                tx.commit()?;
            }
            Ok(outcome)
        })
    }

    /// Marks report `id` handled, with an optional note for the log.
    pub fn handle(&self, id: i64, note: Option<&str>) -> store::Result<Outcome> {
        self.act(|tx, (now, me)| {
            let done = tx.execute(
                "UPDATE reports SET handled_at = ?2, handled_by = ?3 WHERE id = ?1 AND handled_at IS NULL",
                params![id, sql(now), me],
            )?;
            if done == 0 {
                return Ok(Err(format!("no open report {id}")));
            }
            logged(tx, (now, me), "handle", &id.to_string(), &json!({ "note": note }))?;
            Ok(Ok(json!({ "handled": id })))
        })
    }

    /// Deletes message `message` of `conversation`: a World message's texts and signature go (but for a reported one's:
    /// its original, filtered text and signature are kept for review), its deletion numbered as the World's event; a sealed message's envelope is
    /// emptied. Its readers are served "Message deleted" either way. `report` names the report it answers, if any.
    pub fn delete(&self, conversation: &str, message: i64, report: Option<i64>) -> store::Result<Outcome> {
        let target = format!("{conversation}#{message}");
        self.act(|tx, (now, me)| {
            let deleted = if conversation == WORLD {
                let done = tx.execute(
                    "UPDATE messages SET text = iif(reported, text, NULL), deleted_at = ?2, original = iif(reported, original, NULL), \
                     signature_r = iif(reported, signature_r, NULL), signature_s = iif(reported, signature_s, NULL) \
                     FROM (SELECT EXISTS (SELECT 1 FROM reports WHERE conversation = 'world' AND message = ?1) AS reported) \
                     WHERE id = ?1 AND conversation = 'world' AND deleted_at IS NULL",
                    params![message, sql(now)],
                )?;
                if done > 0 {
                    events::record(tx, WORLD, message, true)?;
                }
                done
            } else {
                tx.execute(
                    "UPDATE envelopes SET envelope = '', deleted_at = ?3 \
                     WHERE id = ?1 AND conversation = ?2 AND deleted_at IS NULL",
                    params![message, conversation, sql(now)],
                )?
            };
            if deleted == 0 {
                return Ok(Err(format!("no message {target} to delete")));
            }
            logged(tx, (now, me), "delete", &target, &json!({ "report": report }))?;
            Ok(Ok(json!({ "deleted": target })))
        })
    }

    /// Bans `account` (`BAN`: its sessions end, its logins are refused) or mutes it in the World (`MUTE`), until `until`
    /// (none: a ban with no end; a mute always has one). A second sanction of a kind replaces the first, also one kept
    /// under the SHA-256 of the address after a deletion on request.
    pub fn sanction(
        &self,
        account: Felt,
        kind: &str,
        until: Option<u64>,
        reason: Option<&str>,
    ) -> store::Result<Outcome> {
        let target = hex(account);
        self.act(|tx, (now, me)| {
            if until.is_some_and(|until| until <= now) || (kind == MUTE && until.is_none()) {
                return Ok(Err("the end must be ahead; a mute has one".into()));
            }
            // One sanction of a kind per account, under either form: one kept under the SHA-256 of the address after a
            // deletion on request is replaced too, and its replacement stays under that form (the address is not
            // written back).
            let sealed = sealed_account(&target);
            let held = "SELECT EXISTS (SELECT 1 FROM sanctions WHERE account = ?1 AND kind = ?2)";
            let under = match tx.query_row(held, params![sealed, kind], |r| r.get::<_, bool>(0))? {
                true => &sealed,
                false => &target,
            };
            tx.execute(
                "DELETE FROM sanctions WHERE account IN (?1, ?2) AND kind = ?3",
                params![target, sealed, kind],
            )?;
            tx.execute(
                "INSERT INTO sanctions (account, kind, until, at) VALUES (?1, ?2, ?3, ?4)",
                params![under, kind, until.map(sql), sql(now)],
            )?;
            let ended = match kind {
                BAN => tx.execute("DELETE FROM sessions WHERE account = ?1", [&target])?,
                _ => 0,
            };
            logged(
                tx,
                (now, me),
                kind,
                &target,
                &json!({ "until": until, "reason": reason }),
            )?;
            Ok(Ok(
                json!({ "action": kind, "account": target, "until": until, "sessions_ended": ended }),
            ))
        })
    }

    /// Lifts `account`'s sanction of `kind`.
    pub fn lift(&self, account: Felt, kind: &str, reason: Option<&str>) -> store::Result<Outcome> {
        let target = hex(account);
        self.act(|tx, (now, me)| {
            let lifted = tx.execute(
                "DELETE FROM sanctions WHERE account IN (?1, ?4) AND kind = ?2 AND (until IS NULL OR until > ?3)",
                params![target, kind, sql(now), sealed_account(&target)],
            )?;
            if lifted == 0 {
                return Ok(Err(format!("no {kind} of {target} in force")));
            }
            logged(
                tx,
                (now, me),
                &format!("un{kind}"),
                &target,
                &json!({ "reason": reason }),
            )?;
            Ok(Ok(json!({ "action": format!("un{kind}"), "account": target })))
        })
    }

    /// Adds `word` to the World's list (served at once; the messages already written keep their filtered text).
    pub fn add_word(&self, word: &str) -> store::Result<Outcome> {
        let word = word.trim();
        self.act(|tx, (now, me)| {
            if word.is_empty() || word.chars().count() > WORD_MAX || word.chars().any(char::is_control) {
                return Ok(Err(format!("a word is 1 to {WORD_MAX} characters, none a control one")));
            }
            if tx.execute("INSERT OR IGNORE INTO words (word) VALUES (?1)", [word])? == 0 {
                return Ok(Err(format!("{word:?} is listed already")));
            }
            logged(tx, (now, me), "word-add", word, &json!({}))?;
            Ok(Ok(json!({ "added": word })))
        })
    }

    /// Takes `word` off the World's list.
    pub fn remove_word(&self, word: &str) -> store::Result<Outcome> {
        let word = word.trim();
        self.act(|tx, (now, me)| {
            if tx.execute("DELETE FROM words WHERE word = ?1", [word])? == 0 {
                return Ok(Err(format!("{word:?} is not listed")));
            }
            logged(tx, (now, me), "word-remove", word, &json!({}))?;
            Ok(Ok(json!({ "removed": word })))
        })
    }
}
