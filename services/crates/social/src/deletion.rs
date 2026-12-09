//! Deletion on request (S6, #1236 part 2; `social.md` 5.2): a player asks, by a request their account signs
//! (`DataDeletion`, SNIP-12 under `'Paved Social'`), that the service delete their data; the host's operator runs it,
//! `paved-services admin delete-account --request <file>`, within `REQUEST_VALID_S` of its signing. The request is
//! checked as a login is (the account's contract judges the signature; an account not deployed yet sends its key), then
//! one transaction of the writer deletes, logged in `moderation_log` with its operator:
//!
//! - their World messages: texts, original, signature and repeat key, served as "Message deleted" (a deletion's event
//!   each, as a sender's own), their author no longer named (`DELETED_AUTHOR`); their guild messages: envelopes
//!   emptied, likewise; their guild announcements and descriptions;
//! - in their private conversations, their messages emptied likewise and their side; a conversation that keeps another
//!   player's message stays as signed (the default decision on #1236 while the owner's answer is pending): that
//!   player's messages, side and reports are untouched; any other goes whole (the placeholders, the other player's side
//!   and read mark, and the reports of it);
//! - follows, blocks and mutes, both ways; the reports they made, and the texts of theirs any report revealed;
//! - their join requests, the invitations they sent or were sent; their read marks, sessions, counters, the player's
//!   row and facts, and their messaging keys once no other player's private message to them is kept;
//! - the guilds' epoch records stay as signed; each guild's latest that wraps a key for them falls due, and the next
//!   may leave them out while they have no messaging key (they are still a member on chain: `deleted_accounts` keeps
//!   the SHA-256 of their address, not the address); a ban or World mute in force is kept under that SHA-256 too, so
//!   that it still holds.
//!
//! What still names the address, and the answer says so, as long as the private messages kept for the other player (the
//! default decision on #1236 while the owner's answer is pending): the moderation log (the actions taken about them and
//! this deletion's own entry); as signed, the private conversations in which the other player's messages to them are
//! kept, with their messaging keys; and the guilds' epoch records that name them. The retention removes each: the
//! messages at their year (or 90 days after a report on them is handled), then the keys and the conversations' sides,
//! read marks and reports; an epoch record 90 days after a later epoch of its guild; and, a year after the deletion
//! once none of those messages is kept, it seals the address in the moderation log (its SHA-256, the one edit the log
//! allows). Not removable: the chain's events. The backups age the deleted data out within their 7 days. A later read
//! of their profile caches the chain's facts about the address again (`player_facts`: name and level, as for any
//! address the indexer knows).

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
    "the moderation log's entries about the address, and this deletion's own, as long as the private messages kept for \
     the other player: a year after the deletion, once none is kept, the retention replaces the address there by its \
     SHA-256",
    "the private conversations with another player, as signed, while that player's messages are kept (a year at most): \
     their ids name the address, and the deleted player's messaging keys stay to check and open those messages; the \
     retention deletes the keys and the conversations' sides, read marks and reports after the last of them",
    "the guilds' epoch records that name the address, as signed, until 90 days after a later epoch of their guild (each \
     guild's latest falls due now)",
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
    epochs(tx, full, now)?;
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
/// their side gone. A conversation that keeps another player's message stays as signed (the default decision on #1236
/// while the owner's answer is pending): that player's messages, side and reports are untouched, and their signed
/// envelopes name the conversation, hence the deleted address; any other goes whole, at once. The deleted player's messaging keys stay while such a message does, so that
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
    // A conversation in which no other player's message is kept goes whole at once: its emptied messages, the other
    // player's side and read mark, and the reports of it (their revealed texts with them).
    let empty = format!(
        "SELECT DISTINCT conversation FROM (SELECT conversation FROM envelopes WHERE {dm} \
         UNION SELECT conversation FROM sides WHERE {dm} UNION SELECT conversation FROM reads WHERE {dm} \
         UNION SELECT conversation FROM reports WHERE {dm}) c \
         WHERE NOT EXISTS (SELECT 1 FROM envelopes e WHERE e.conversation = c.conversation AND e.envelope <> '')"
    );
    let mut query = tx.prepare(&empty)?;
    let empty: Vec<String> = query
        .query_map([short], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    drop(query);
    let mut gone = 0;
    for conversation in &empty {
        tx.execute(
            "DELETE FROM revealed WHERE report IN (SELECT id FROM reports WHERE conversation = ?1)",
            [conversation],
        )?;
        for table in ["reports", "reads", "sides"] {
            tx.execute(&format!("DELETE FROM {table} WHERE conversation = ?1"), [conversation])?;
        }
        gone += tx.execute("DELETE FROM envelopes WHERE conversation = ?1", [conversation])?;
    }
    removed.insert("private_conversations_gone_whole".into(), empty.len().into());
    removed.insert("private_placeholders_gone".into(), gone.into());
    let others = format!("SELECT EXISTS (SELECT 1 FROM envelopes WHERE {dm} AND envelope <> '')");
    let kept: bool = tx.query_row(&others, [short], |r| r.get(0))?;
    let keys = match kept {
        true => 0,
        false => tx.execute("DELETE FROM keys WHERE account = ?1", [full])?,
    };
    removed.insert("keys".into(), keys.into());
    Ok(())
}

/// The guilds' epoch records that wrap a key for `full`: kept as signed (their wraps and their creator are authenticated),
/// and the latest of each such guild falls due, so that its members start the next, which may leave them out while
/// they have no messaging key (`deleted_accounts`); the retention deletes an epoch record 90 days after a later one of its
/// guild.
fn epochs(tx: &Transaction<'_>, full: &str, now: u64) -> rusqlite::Result<()> {
    crate::guild_chat::binding_taken(tx, full, now)?;
    tx.execute(
        "INSERT INTO deleted_accounts (account_hash, at) VALUES (?1, ?2) ON CONFLICT (account_hash) DO NOTHING",
        params![sealed_account(full), sql(now)],
    )?;
    Ok(())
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
