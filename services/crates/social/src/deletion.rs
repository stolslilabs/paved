//! Deletion on request (S6, #1236 part 2; `social.md` 5.2): a player asks, by a request their account signs
//! (`DataDeletion`, SNIP-12 under `'Paved Social'`), that the service delete their data; the host's operator runs it,
//! `paved-services admin delete-account --request <file>`, within `REQUEST_VALID_S` of its signing. The request is
//! checked as a login is (the account's contract judges the signature; an account not deployed yet sends its key), then
//! one transaction of the writer deletes, logged in `moderation_log` with its operator:
//!
//! - their World messages: texts, original, signature and repeat key, served as "Message deleted" (a deletion's event
//!   each, as a sender's own), their author no longer named (`DELETED_AUTHOR`); their guild messages: envelopes
//!   emptied, likewise; their guild announcements and descriptions;
//! - in their private conversations, their messages emptied likewise and their side; the conversations stay as signed
//!   (the default decision on #1236 while the owner's answer is pending): the other player's messages, side and reports
//!   are untouched;
//! - follows, blocks and mutes, both ways; the reports they made, and the texts of theirs any report revealed;
//! - their join requests, the invitations they sent or were sent; their read marks, sessions, counters, the player's
//!   row and facts, and their messaging keys once no other player's private message to them is kept;
//! - the guilds' epoch records: their wrap taken out, and their name as an epoch's creator (each guild's latest epoch
//!   falls due); a ban or World mute in force is kept under the SHA-256 of the address, so that it still holds.
//!
//! What still names the address, and the answer says so: the moderation log (never edited: the actions taken about them
//! and this deletion's own entry), and, while the other player's messages to them are kept (a year at most, the
//! retention's), those conversations as signed (their ids, the other's side, messages and reports) and their messaging
//! keys, needed to check those signatures and open those messages. Not removable: the chain's events. The backups age
//! the deleted data out within their 7 days. A later read of their profile caches the chain's facts about the address
//! again (`player_facts`: name and level, as for any address the indexer knows).

use paved_protocol::e2e::player_key;
use paved_protocol::wire::social::DeletionRequest;
use paved_protocol::{Felt, TypedMessage};
use rusqlite::{Transaction, params};
use serde_json::{Map, Value, json};

use crate::accounts::Accounts;
use crate::events;
use crate::login::signer_key;
use crate::moderation::{Moderator, Outcome, logged, sealed_account};
use crate::store::{self, hex, sql};
use crate::world::WORLD;

/// A request is run at most this long after its signing.
pub const REQUEST_VALID_S: u64 = 30 * 86_400;
/// A request signed this far ahead of the host's clock at most.
pub const REQUEST_AHEAD_S: u64 = 300;
/// The author a deleted player's messages keep: no account's address.
pub const DELETED_AUTHOR: Felt = Felt::ZERO;

/// What the deletion keeps that names the address, and why.
pub const KEPT: &[&str] = &[
    "the moderation log's entries about the address, and this deletion's own: the log is never edited",
    "the private conversations with another player, as signed, while that player's messages are kept (a year at most): \
     their ids name the address, and the deleted player's messaging keys stay to check and open those messages",
];

/// What the service cannot delete.
pub const NOT_REMOVABLE: &[&str] = &[
    "the chain's events about the address (a guild joined, a promotion, a departure, every game and purchase): they stay \
     on chain and in any indexer",
    "the service's backups, until they age out (7 days)",
];

/// The account whose request this is, once its chain, its time (at `now`) and its signature are checked.
pub async fn verify(
    accounts: &dyn Accounts,
    chain_id: Felt,
    request: &DeletionRequest,
    now: u64,
) -> Result<Felt, String> {
    let DeletionRequest {
        chain_id: signed_for,
        deletion,
        signature,
        public_key,
    } = request;
    if *signed_for != chain_id {
        return Err("the request is signed for another chain".into());
    }
    if deletion.at > now.saturating_add(REQUEST_AHEAD_S) || now.saturating_sub(deletion.at) > REQUEST_VALID_S {
        return Err(format!(
            "the request was signed at {}: it is run within {} days of its signing, never before",
            deletion.at,
            REQUEST_VALID_S / 86_400
        ));
    }
    if deletion.account == DELETED_AUTHOR {
        return Err("no account has the address 0".into());
    }
    let hash = deletion.message_hash(chain_id, deletion.account);
    signer_key(accounts, deletion.account, hash, *signature, *public_key)
        .await
        .map_err(|refusal| refusal.0.detail)?;
    Ok(deletion.account)
}

/// Runs `sql` with `args`, its count under `name` in `removed`.
fn count(
    tx: &Transaction<'_>,
    removed: &mut Map<String, Value>,
    name: &str,
    sql: &str,
    args: impl rusqlite::Params,
) -> rusqlite::Result<()> {
    let n = tx.execute(sql, args)?;
    removed.insert(name.into(), n.into());
    Ok(())
}

/// Deletes `full`'s data (`short` the form of the address a private conversation's id holds) at `now`: what went, by
/// kind.
fn remove(tx: &Transaction<'_>, (full, short): (&str, &str), now: u64) -> rusqlite::Result<Map<String, Value>> {
    let mut removed = Map::new();
    let gone = hex(DELETED_AUTHOR);
    let mut ids = tx.prepare("SELECT id FROM messages WHERE author = ?1 AND deleted_at IS NULL ORDER BY id")?;
    let ids: Vec<i64> = ids.query_map([full], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
    for id in ids {
        events::record(tx, WORLD, id, true)?;
    }
    count(
        tx,
        &mut removed,
        "world_messages",
        "UPDATE messages SET author = ?2, text = NULL, original = NULL, signature_r = NULL, signature_s = NULL, \
         repeat_key = x'', deleted_at = coalesce(deleted_at, ?3) WHERE author = ?1",
        params![full, gone, sql(now)],
    )?;
    private(tx, (full, short), now, &mut removed)?;
    count(
        tx,
        &mut removed,
        "guild_messages",
        "UPDATE envelopes SET author = ?2, envelope = '', deleted_at = coalesce(deleted_at, ?3) WHERE author = ?1",
        params![full, gone, sql(now)],
    )?;
    let by = |table: &str, column: &str| format!("DELETE FROM {table} WHERE {column} = ?1");
    let both = |table: &str, a: &str, b: &str| format!("DELETE FROM {table} WHERE {a} = ?1 OR {b} = ?1");
    for (name, sql) in [
        ("guild_announcements", by("guild_announcements", "author")),
        ("guild_descriptions", by("guild_descriptions", "author")),
        ("guild_counters", by("guild_text_counters", "author")),
        ("guild_read_marks", by("guild_reads", "player")),
        ("read_marks", by("reads", "player")),
        ("guild_requests", by("guild_requests", "player")),
        ("guild_invitations", both("guild_invitations", "invitee", "inviter")),
        ("follows", both("follows", "follower", "followed")),
        ("follow_requests", by("follow_requests", "follower")),
        ("blocks", both("blocks", "blocker", "blocked")),
        ("mutes", both("mutes", "muter", "muted")),
        ("sessions", by("sessions", "account")),
        ("counters", by("counters", "account")),
        ("facts", by("player_facts", "account")),
        ("player", by("players", "account")),
    ] {
        count(tx, &mut removed, name, &sql, [full])?;
    }
    count(
        tx,
        &mut removed,
        "revealed_texts",
        "DELETE FROM revealed WHERE author = ?1 OR report IN (SELECT id FROM reports WHERE reporter = ?1)",
        [full],
    )?;
    count(
        tx,
        &mut removed,
        "reports",
        "DELETE FROM reports WHERE reporter = ?1",
        [full],
    )?;
    let n = epochs(tx, full, now)?;
    removed.insert("epoch_records".into(), n.into());
    tx.execute(
        "DELETE FROM sanctions WHERE account = ?1 AND until <= ?2",
        params![full, sql(now)],
    )?;
    count(
        tx,
        &mut removed,
        "sanctions_sealed",
        "UPDATE OR REPLACE sanctions SET account = ?2 WHERE account = ?1",
        params![full, sealed_account(full)],
    )?;
    Ok(removed)
}

/// Each private conversation of `full` (`short` in its id): their messages emptied ("Message deleted", no author named),
/// their side gone. The conversations stay as signed (the default decision on #1236 while the owner's answer is
/// pending): the other player's messages, side and reports are untouched, and their signed envelopes name the
/// conversation, hence the deleted address. The deleted player's messaging keys stay while such a message does, so that
/// its signature and its sealing can still be checked; the retention deletes both with the last of them (a year).
fn private(
    tx: &Transaction<'_>,
    (full, short): (&str, &str),
    now: u64,
    removed: &mut Map<String, Value>,
) -> rusqlite::Result<()> {
    let dm = "(conversation LIKE 'dm:' || ?1 || ':%' OR conversation LIKE 'dm:%:' || ?1)";
    let conversations =
        format!("SELECT count(DISTINCT conversation) FROM envelopes WHERE {dm} AND author = ?2 AND envelope <> ''");
    let n: i64 = tx.query_row(&conversations, [short, full], |r| r.get(0))?;
    removed.insert("private_conversations".into(), n.into());
    let emptied = tx.execute(
        &format!(
            "UPDATE envelopes SET author = ?3, envelope = '', deleted_at = coalesce(deleted_at, ?4) \
             WHERE {dm} AND author = ?2"
        ),
        params![short, full, hex(DELETED_AUTHOR), sql(now)],
    )?;
    removed.insert("private_messages".into(), emptied.into());
    tx.execute("DELETE FROM sides WHERE player = ?1", [full])?;
    let others = format!("SELECT EXISTS (SELECT 1 FROM envelopes WHERE {dm} AND envelope <> '')");
    let kept: bool = tx.query_row(&others, [short], |r| r.get(0))?;
    let keys = match kept {
        true => 0,
        false => tx.execute("DELETE FROM keys WHERE account = ?1", [full])?,
    };
    removed.insert("keys".into(), keys.into());
    Ok(())
}

/// The guilds' epoch records that name `full`: their wrap for them taken out, and their creator no longer named when it
/// was them (a reader opens their own wrap, checked against the epoch's key commitment, which stays; the record's
/// signature and member hashes, checked when the service took it, no longer match it). The latest epoch of each guild
/// concerned falls due, so its members start the next. How many records changed.
fn epochs(tx: &Transaction<'_>, full: &str, now: u64) -> rusqlite::Result<usize> {
    let digits = full.trim_start_matches("0x").trim_start_matches('0');
    let mut query = tx.prepare("SELECT guild, number, record FROM epochs WHERE record LIKE '%' || ?1 || '%'")?;
    let rows: Vec<(i64, i64, String)> = query
        .query_map([digits], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
        .collect::<rusqlite::Result<_>>()?;
    drop(query);
    let theirs = |value: &Value| value.as_str().and_then(|a| Felt::from_hex(a).ok()).map(hex).as_deref() == Some(full);
    for (guild, number, record) in &rows {
        let Ok(mut record) = serde_json::from_str::<Value>(record) else {
            continue;
        };
        if let Some(wraps) = record.get_mut("wraps").and_then(Value::as_array_mut) {
            wraps.retain(|wrap| !theirs(&wrap["member"]));
        }
        if let Some(creator) = record.get_mut("epoch").and_then(|e| e.get_mut("creator"))
            && theirs(creator)
        {
            *creator = Value::String(hex(DELETED_AUTHOR));
        }
        tx.execute(
            "UPDATE epochs SET record = ?3 WHERE guild = ?1 AND number = ?2",
            params![guild, number, record.to_string()],
        )?;
        tx.execute(
            "UPDATE epochs SET due_at = coalesce(due_at, ?2) WHERE guild = ?1 \
             AND number = (SELECT max(number) FROM epochs WHERE guild = ?1)",
            params![guild, sql(now)],
        )?;
    }
    Ok(rows.len())
}

impl Moderator<'_> {
    /// Deletes `account`'s data (the module's list), logged as `delete-account`: what was removed, what is kept and why,
    /// and what cannot be removed. Run again, it removes what came since (nothing, unless the account signed in again).
    pub fn delete_account(&self, account: Felt) -> store::Result<Outcome> {
        let (full, short) = (hex(account), player_key(account));
        self.act(|tx, (now, me)| {
            if account == DELETED_AUTHOR {
                return Ok(Err("no account has the address 0".into()));
            }
            let removed = Value::Object(remove(tx, (&full, &short), now)?);
            logged(tx, (now, me), "delete-account", &full, &json!({ "removed": removed }))?;
            Ok(Ok(json!({
                "account": full,
                "removed": removed,
                "kept": KEPT,
                "not_removable": NOT_REMOVABLE,
            })))
        })
    }
}
