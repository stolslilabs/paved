//! Retention (S6, #1236 part 2; `social.md` 5.2): what the service keeps, and for how long. A job run once a day (and by
//! hand, `paved-services admin retention`) deletes, in small transactions of at most `BATCH` rows each so that the
//! service's writes go on between them:
//!
//! - the World's messages older than 7 days, a guild's older than 90 days, a private conversation's older than a year
//!   (`CHAT_RETENTION_*_S`); a message a report names goes instead 90 days after its last report is handled
//!   (`HANDLED_KEPT_S`), whatever its conversation's retention, sooner or later than its class's limit, and never
//!   while a report of it is open; the World messages a moderator reads around a reported one (`moderation::AROUND`
//!   on each side, its context) stay as long as it;
//! - the texts a sealed report revealed, 90 days after the report is handled (the report itself stays, without them);
//! - the join requests and invitations past their expiry (each write deletes them too, and no read serves one);
//! - the sessions and the login's challenges past their expiry, the follows' rate window past its minute, and the
//!   moderators' sanctions past their end (the moderation log keeps each);
//! - a deleted player's messaging keys, once no other player's message to them is kept (`deletion`), then what their
//!   private conversations keep: the other player's side and read mark, and the reports of messages no longer kept;
//! - an epoch record 90 days after a later epoch of its guild;
//! - a deleted account's address in the moderation log, sealed (its SHA-256) a year after the deletion, once no private
//!   message kept for the other player names it.
//!
//! The reads never serve a message past its retention meanwhile: the guilds' and the private conversations' filter by
//! time; the World's last 7 days are what a reader scrolls back, the job's delay at most a day.

use rusqlite::{params, params_from_iter};
use serde_json::{Value, json};

use crate::Social;
use crate::moderation::{AROUND, sealed_account};
use crate::rules::{CHAT_RETENTION_GUILD_S, CHAT_RETENTION_PRIVATE_S, CHAT_RETENTION_WORLD_S};
use crate::store::{self, Store, sql};

/// The rows one transaction deletes at most.
pub const BATCH: i64 = 500;
/// A reported message is kept this long after its report is handled, so that the moderation can be reviewed.
pub const HANDLED_KEPT_S: u64 = 90 * 86_400;
/// The job runs this often.
pub const EVERY_S: u64 = 86_400;

/// What one run deleted, by class.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Swept {
    pub world: u64,
    pub guild: u64,
    pub private: u64,
    pub revealed: u64,
    pub requests: u64,
    pub invitations: u64,
    pub sessions: u64,
    pub challenges: u64,
    pub follow_requests: u64,
    pub sanctions: u64,
    pub keys: u64,
    pub epochs: u64,
    pub orphaned: u64,
    pub log_sealed: u64,
}

impl Swept {
    /// The counts as the command line prints them.
    pub fn json(&self) -> Value {
        json!({
            "world": self.world,
            "guild": self.guild,
            "private": self.private,
            "revealed": self.revealed,
            "requests": self.requests,
            "invitations": self.invitations,
            "sessions": self.sessions,
            "challenges": self.challenges,
            "follow_requests": self.follow_requests,
            "sanctions": self.sanctions,
            "keys": self.keys,
            "epochs": self.epochs,
            "orphaned": self.orphaned,
            "log_sealed": self.log_sealed,
        })
    }
}

/// A message `m` that a report names.
const REPORTED: &str = "EXISTS (SELECT 1 FROM reports r WHERE r.conversation = m.conversation AND r.message = m.id)";

/// A World message `m` that a moderator reads around a report still held (open, or handled after `handled`, an SQL
/// parameter): the `moderation::AROUND` nearest World messages on each side of the reported one, its context, kept as
/// long as the reported message.
fn context(handled: &str) -> String {
    let side = |cmp: &str, order: &str| {
        format!(
            "m.id IN (SELECT x.id FROM messages x WHERE x.conversation = 'world' AND x.id {cmp} r.message \
             ORDER BY x.id {order} LIMIT {AROUND})"
        )
    };
    format!(
        "EXISTS (SELECT 1 FROM reports r WHERE r.conversation = 'world' AND (r.handled_at IS NULL OR r.handled_at > \
         {handled}) AND ({} OR {}))",
        side("<", "DESC"),
        side(">", "ASC")
    )
}

/// The messages of `table` whose reports are all handled, the last at `?1` or before: their 90 days are over, whatever
/// their conversation's retention. `kind` the conversations' prefix.
fn released(table: &str, kind: &str) -> String {
    // A World message also stays while it is the context of another report still held.
    let held = match kind {
        "world" => format!("WHERE NOT {}", context("?1")),
        _ => String::new(),
    };
    format!(
        "DELETE FROM {table} WHERE id IN (SELECT m.id FROM {table} m JOIN (SELECT conversation, message FROM reports \
         WHERE conversation LIKE '{kind}%' GROUP BY conversation, message \
         HAVING count(handled_at) = count(*) AND max(handled_at) <= ?1) r \
         ON r.conversation = m.conversation AND r.message = m.id {held} LIMIT ?2)"
    )
}

/// Runs `delete` (its last parameter the batch's size, after `args`) in transactions of its own until one deletes fewer
/// than `BATCH` rows: how many it deleted in all.
fn batched(store: &Store, delete: &str, args: &[i64]) -> store::Result<u64> {
    let mut total = 0;
    loop {
        let all = args.iter().copied().chain([BATCH]);
        let deleted = store.write(|db| Ok(db.prepare_cached(delete)?.execute(params_from_iter(all))?))?;
        total += deleted as u64;
        if (deleted as i64) < BATCH {
            return Ok(total);
        }
    }
}

/// Deletes, at `now`, everything past its retention (the module's list).
pub fn sweep(store: &Store, now: u64) -> store::Result<Swept> {
    let before = |seconds: u32| sql(now.saturating_sub(u64::from(seconds)));
    let handled = sql(now.saturating_sub(HANDLED_KEPT_S));
    // A message no report names goes at its class's limit; a reported one, 90 days after its last report's handling.
    // A World message also stays while it is the context of a report still held (`context`).
    let world = format!(
        "DELETE FROM messages WHERE id IN (SELECT id FROM messages m WHERE conversation = 'world' AND at <= ?1 \
         AND NOT {REPORTED} AND NOT {} ORDER BY id LIMIT ?3)",
        context("?2")
    );
    let sealed = |kind: &str| {
        format!(
            "DELETE FROM envelopes WHERE id IN (SELECT id FROM envelopes m WHERE at <= ?1 AND conversation LIKE '{kind}:%' \
             AND NOT {REPORTED} ORDER BY at LIMIT ?2)"
        )
    };
    let class = |plain: &str, table: &str, kind: &str, limit: u32| -> store::Result<u64> {
        Ok(batched(store, plain, &[before(limit)])? + batched(store, &released(table, kind), &[handled])?)
    };
    let revealed = "DELETE FROM revealed WHERE report IN (SELECT id FROM reports r WHERE handled_at <= ?1 \
        AND EXISTS (SELECT 1 FROM revealed v WHERE v.report = r.id) LIMIT ?2)";
    let expired = |table: &str, key: &str, column: &str| {
        format!("DELETE FROM {table} WHERE {key} IN (SELECT {key} FROM {table} WHERE {column} <= ?1 LIMIT ?2)")
    };
    // A deleted player's messaging keys (no player row: a player publishes keys signed in), once no other player's
    // message in their private conversations is kept (`deletion`): its id names them in its short form.
    let keys = "DELETE FROM keys WHERE (account, version) IN (SELECT account, version FROM keys k \
        WHERE NOT EXISTS (SELECT 1 FROM players p WHERE p.account = k.account) \
        AND NOT EXISTS (SELECT 1 FROM envelopes e WHERE e.envelope <> '' \
        AND (e.conversation LIKE 'dm:0x' || ltrim(substr(k.account, 3), '0') || ':%' \
        OR e.conversation LIKE 'dm:%:0x' || ltrim(substr(k.account, 3), '0'))) LIMIT ?1)";
    // An epoch record 90 days after a later epoch of its guild: no message under it is kept by then (a message is sealed
    // under the latest epoch, and kept 90 days).
    let epochs = "DELETE FROM epochs WHERE (guild, number) IN (SELECT e.guild, e.number FROM epochs e WHERE EXISTS \
        (SELECT 1 FROM epochs l WHERE l.guild = e.guild AND l.number > e.number AND l.accepted_at <= ?1) LIMIT ?2)";
    let n = sql(now);
    Ok(Swept {
        world: batched(store, &world, &[before(CHAT_RETENTION_WORLD_S), handled])?
            + batched(store, &released("messages", "world"), &[handled])?,
        guild: class(&sealed("guild"), "envelopes", "guild:", CHAT_RETENTION_GUILD_S)?,
        private: class(&sealed("dm"), "envelopes", "dm:", CHAT_RETENTION_PRIVATE_S)?,
        revealed: batched(store, revealed, &[handled])?,
        requests: batched(store, &expired("guild_requests", "rowid", "expiry"), &[n])?,
        invitations: batched(store, &expired("guild_invitations", "rowid", "expiry"), &[n])?,
        sessions: batched(store, &expired("sessions", "token_hash", "expires_at"), &[n])?,
        challenges: batched(store, &expired("challenges", "nonce", "expires_at"), &[n])?,
        follow_requests: batched(store, &expired("follow_requests", "rowid", "at"), &[before(60)])?,
        sanctions: batched(
            store,
            "DELETE FROM sanctions WHERE (account, kind) IN (SELECT account, kind FROM sanctions WHERE until <= ?1 LIMIT ?2)",
            &[n],
        )?,
        keys: batched(store, keys, &[])?,
        epochs: batched(store, epochs, &[handled])?,
        orphaned: orphaned(store)?,
        log_sealed: sealed_log(store, now)?,
    })
}

/// Whether the private conversation `column` names an account the service no longer knows (its data deleted on
/// request: no player row): its id `dm:<a>:<b>` holds both addresses in their short form.
fn names_a_deleted_player(column: &str) -> String {
    let first = format!("substr({column}, 4, instr(substr({column}, 4), ':') - 1)");
    let second = format!("substr({column}, 4 + instr(substr({column}, 4), ':'))");
    let known = |short: &str| {
        format!(
            "EXISTS (SELECT 1 FROM players p WHERE p.account = '0x' || substr('{zeros}', 1, 66 - length({short})) \
             || substr({short}, 3))",
            zeros = "0".repeat(64)
        )
    };
    format!(
        "({column} LIKE 'dm:%' AND NOT ({} AND {}))",
        known(&first),
        known(&second)
    )
}

/// What a deleted player's private conversations keep once none of their messages is: the other player's side and read
/// mark, and the reports of messages no longer kept, with their revealed texts. How many rows.
fn orphaned(store: &Store) -> store::Result<u64> {
    let empty =
        |table: &str| format!("NOT EXISTS (SELECT 1 FROM envelopes e WHERE e.conversation = {table}.conversation)");
    let side = |table: &str| {
        format!(
            "DELETE FROM {table} WHERE (player, conversation) IN (SELECT player, conversation FROM {table} \
             WHERE {} AND {} LIMIT ?1)",
            names_a_deleted_player(&format!("{table}.conversation")),
            empty(table)
        )
    };
    let gone = format!(
        "SELECT id FROM reports WHERE {} AND NOT EXISTS (SELECT 1 FROM envelopes e WHERE e.conversation = \
         reports.conversation AND e.id = reports.message)",
        names_a_deleted_player("reports.conversation")
    );
    Ok(batched(store, &side("sides"), &[])?
        + batched(store, &side("reads"), &[])?
        + batched(
            store,
            &format!("DELETE FROM revealed WHERE report IN ({gone} LIMIT ?1)"),
            &[],
        )?
        + batched(
            store,
            &format!("DELETE FROM reports WHERE id IN ({gone} LIMIT ?1)"),
            &[],
        )?)
}

/// A deleted account's address in the moderation log, once the private messages kept for the other player are gone
/// and a year has passed since its latest deletion (and it has not signed in since): each entry about the account takes
/// the SHA-256 of the address instead, and each about a message of its private conversations (`dm:<a>:<b>#<id>`) the
/// SHA-256 of its target (`moderation::sealed_account`, as its sanctions in force did); the one edit the log allows. How
/// many entries.
fn sealed_log(store: &Store, now: u64) -> store::Result<u64> {
    let due = sql(now.saturating_sub(CHAT_RETENTION_PRIVATE_S as u64));
    let short = "'0x' || ltrim(substr(l.target, 3), '0')";
    let accounts = format!(
        "SELECT l.target FROM moderation_log l WHERE l.action = 'delete-account' \
         AND l.target NOT LIKE 'sha256:%' GROUP BY l.target HAVING max(l.at) <= ?1 \
         AND NOT EXISTS (SELECT 1 FROM players p WHERE p.account = l.target) \
         AND NOT EXISTS (SELECT 1 FROM envelopes e WHERE e.envelope <> '' \
         AND (e.conversation LIKE 'dm:' || {short} || ':%' OR e.conversation LIKE 'dm:%:' || {short})) LIMIT ?2"
    );
    let mut total = 0;
    loop {
        let due: Vec<String> = store.read(|db| {
            let mut query = db.prepare_cached(&accounts)?;
            let rows = query.query_map(params![due, BATCH], |r| r.get(0))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })?;
        if due.is_empty() {
            return Ok(total);
        }
        for account in due {
            loop {
                let sealed = seal_log_batch(store, &account)?;
                total += sealed;
                if sealed < BATCH as u64 {
                    break;
                }
            }
        }
    }
}

/// One transaction of `sealed_log` for `account` (its full form): at most `BATCH` of the moderation log's entries that
/// name it take the SHA-256 of their target; those about a message of its private conversations (`dm:<a>:<b>#<id>`)
/// and about the account first, its deletions' own last (they mark it due, so an interrupted run takes it up again).
/// How many entries.
pub fn seal_log_batch(store: &Store, account: &str) -> store::Result<u64> {
    let short = format!("0x{}", account.trim_start_matches("0x").trim_start_matches('0'));
    store.write(|db| {
        let tx = db.transaction()?;
        let mut query = tx.prepare_cached(
            "SELECT id, target FROM moderation_log WHERE target = ?1 \
             OR target LIKE 'dm:' || ?2 || ':%' OR target LIKE 'dm:%:' || ?2 || '#%' \
             ORDER BY action = 'delete-account', id LIMIT ?3",
        )?;
        let entries: Vec<(i64, String)> = query
            .query_map(params![account, short, BATCH], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        drop(query);
        let mut update = tx.prepare_cached("UPDATE moderation_log SET target = ?2 WHERE id = ?1")?;
        for (id, target) in &entries {
            update.execute(params![id, sealed_account(target)])?;
        }
        drop(update);
        tx.commit()?;
        Ok(entries.len() as u64)
    })
}

impl Social {
    /// Runs the retention job now, off the async workers.
    pub async fn sweep(&self) -> Result<Swept, crate::refusal::Refusal> {
        let now = self.now();
        self.db(move |store| sweep(store, now)).await
    }
}

/// Runs the retention job at once, then every `EVERY_S`, until the task is aborted; each run is logged.
pub fn spawn(social: Social) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut every = tokio::time::interval(std::time::Duration::from_secs(EVERY_S));
        every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            every.tick().await;
            match social.sweep().await {
                Ok(swept) => tracing::info!(?swept, "retention: swept"),
                Err(e) => tracing::warn!(error = %e.0.detail, "retention: the run failed, next in a day"),
            }
        }
    })
}
