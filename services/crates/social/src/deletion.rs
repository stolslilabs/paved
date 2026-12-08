//! Deletion on request (S6, #1236 part 2; `social.md` 5.2): a player asks, by a request their account signs
//! (`DataDeletion`, SNIP-12 under `'Paved Social'`), that the service delete their data; the host's operator runs it,
//! `paved-services admin delete-account --request <file>`, within `REQUEST_VALID_S` of its signing. The request is
//! checked as a login is (the account's contract judges the signature; an account not deployed yet sends its key), then
//! one transaction of the writer deletes, logged in `moderation_log` with its operator:
//!
//! - their World messages: texts, original, signature and repeat key, served as "Message deleted" (a deletion's event
//!   each, as a sender's own), their author no longer named (`DELETED_AUTHOR`); their guild messages: envelopes
//!   emptied, likewise; their guild announcements and descriptions;
//! - their private conversations whole, both sides' messages, read marks and reports: a conversation's id names its two
//!   players;
//! - follows, blocks and mutes, both ways; the reports they made, and the texts of theirs any report revealed;
//! - their join requests, the invitations they sent or were sent; their messaging keys, read marks, sessions, counters,
//!   and the player's row and facts.
//!
//! Kept, and named in its answer: the moderation log (never edited, it names them in the actions taken about them and
//! in this deletion's own entry), a ban or World mute still in force (until its end: the retention deletes it then),
//! and the guilds' epoch records that wrap a key for them (signed by another member, needed by the others to read the
//! guild's messages; the membership they record is the chain's). Not removable: the chain's events. The backups age the
//! deleted data out within their 7 days. A later read of their profile or of a conversation with them caches the
//! chain's facts about the address again (`player_facts`: name and level, as for any address the indexer knows).

use paved_protocol::e2e::player_key;
use paved_protocol::wire::social::DeletionRequest;
use paved_protocol::{Felt, TypedMessage};
use rusqlite::{Transaction, params};
use serde_json::{Map, Value, json};

use crate::accounts::Accounts;
use crate::events;
use crate::login::signer_key;
use crate::moderation::{Moderator, Outcome, logged};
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
    "a ban or World mute still in force, until its end",
    "the guilds' epoch records that wrap a key for the address: signed by another member, and needed by the others to \
     read the guild's messages; the membership they record is the chain's",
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
    // A private conversation's id is `dm:<a>:<b>`, the two players' addresses in their short form.
    let dm = "(conversation LIKE 'dm:' || ?1 || ':%' OR conversation LIKE 'dm:%:' || ?1)";
    let conversations = format!(
        "SELECT count(*) FROM (SELECT conversation FROM envelopes WHERE {dm} UNION SELECT conversation FROM sides WHERE {dm})"
    );
    let n: i64 = tx.query_row(&conversations, [short], |r| r.get(0))?;
    removed.insert("private_conversations".into(), n.into());
    count(
        tx,
        &mut removed,
        "private_messages",
        &format!("DELETE FROM envelopes WHERE {dm}"),
        [short],
    )?;
    tx.execute(&format!("DELETE FROM sides WHERE {dm} OR player = ?2"), [short, full])?;
    count(
        tx,
        &mut removed,
        "read_marks",
        &format!("DELETE FROM reads WHERE {dm} OR player = ?2"),
        [short, full],
    )?;
    let reports = format!("SELECT id FROM reports WHERE reporter = ?2 OR {dm}");
    count(
        tx,
        &mut removed,
        "revealed_texts",
        &format!("DELETE FROM revealed WHERE author = ?2 OR report IN ({reports})"),
        [short, full],
    )?;
    count(
        tx,
        &mut removed,
        "reports",
        &format!("DELETE FROM reports WHERE reporter = ?2 OR {dm}"),
        [short, full],
    )?;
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
        ("guild_requests", by("guild_requests", "player")),
        ("guild_invitations", both("guild_invitations", "invitee", "inviter")),
        ("follows", both("follows", "follower", "followed")),
        ("follow_requests", by("follow_requests", "follower")),
        ("blocks", both("blocks", "blocker", "blocked")),
        ("mutes", both("mutes", "muter", "muted")),
        ("keys", by("keys", "account")),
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
        "sanctions_ended",
        "DELETE FROM sanctions WHERE account = ?1 AND until <= ?2",
        params![full, sql(now)],
    )?;
    Ok(removed)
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
