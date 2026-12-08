//! Retention (S6, #1236 part 2; `social.md` 5.2): what the service keeps, and for how long. A job run once a day (and by
//! hand, `paved-services admin retention`) deletes, in small transactions of at most `BATCH` rows each so that the
//! service's writes go on between them:
//!
//! - the World's messages older than 7 days, a guild's older than 90 days, a private conversation's older than a year
//!   (`CHAT_RETENTION_*_S`), except a message under a report: kept until the report is handled, then 90 days
//!   (`HANDLED_KEPT_S`), whatever its conversation's retention;
//! - the texts a sealed report revealed, 90 days after the report is handled (the report itself stays, without them);
//! - the join requests and invitations past their expiry (each write deletes them too, and no read serves one);
//! - the sessions and the login's challenges past their expiry, the follows' rate window past its minute, and the
//!   moderators' sanctions past their end (the moderation log keeps each).
//!
//! The reads never serve a message past its retention meanwhile: the guilds' and the private conversations' filter by
//! time; the World's last 7 days are what a reader scrolls back, the job's delay at most a day.

use rusqlite::params_from_iter;
use serde_json::{Value, json};

use crate::Social;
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
        })
    }
}

/// A message `m` held by a report: open, or handled after `?2`.
const HELD: &str = "EXISTS (SELECT 1 FROM reports r WHERE r.conversation = m.conversation AND r.message = m.id \
    AND (r.handled_at IS NULL OR r.handled_at > ?2))";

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
    let world = format!(
        "DELETE FROM messages WHERE id IN (SELECT id FROM messages m WHERE conversation = 'world' AND at <= ?1 \
         AND NOT {HELD} ORDER BY id LIMIT ?3)"
    );
    let sealed = |kind: &str| {
        format!(
            "DELETE FROM envelopes WHERE id IN (SELECT id FROM envelopes m WHERE at <= ?1 AND conversation LIKE '{kind}:%' \
             AND NOT {HELD} ORDER BY at LIMIT ?3)"
        )
    };
    let revealed = "DELETE FROM revealed WHERE report IN (SELECT id FROM reports r WHERE handled_at <= ?1 \
        AND EXISTS (SELECT 1 FROM revealed v WHERE v.report = r.id) LIMIT ?2)";
    let expired = |table: &str, key: &str, column: &str| {
        format!("DELETE FROM {table} WHERE {key} IN (SELECT {key} FROM {table} WHERE {column} <= ?1 LIMIT ?2)")
    };
    let n = sql(now);
    Ok(Swept {
        world: batched(store, &world, &[before(CHAT_RETENTION_WORLD_S), handled])?,
        guild: batched(store, &sealed("guild"), &[before(CHAT_RETENTION_GUILD_S), handled])?,
        private: batched(store, &sealed("dm"), &[before(CHAT_RETENTION_PRIVATE_S), handled])?,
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
