//! Presence (`services.md` 8.1, #1232): a player's `last_seen` is written on their authenticated requests, at most once
//! a minute (a write skipped while the stored one is under `PRESENCE_WRITE_EVERY_S` old), and the setting that hides it.
//! A hidden player is served as never online, to everyone; presence is never served across a block, either way.

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::Felt;
use paved_protocol::wire::players::PresenceSetting;
use paved_protocol::wire::social::ErrorCode;
use rusqlite::{OptionalExtension, params};

use crate::refusal::{Refusal, json};
use crate::rules::PRESENCE_WRITE_EVERY_S;
use crate::store::{self, Store, hex, sql, time};
use crate::{Player, Social};

/// The players whose last write the service keeps in memory before it drops the old ones.
const SEEN_KEPT_MAX: usize = 100_000;

impl Store {
    /// `account` was active at `now`: written unless the stored time is under `PRESENCE_WRITE_EVERY_S` old.
    pub fn touch(&self, account: Felt, now: u64) -> store::Result<()> {
        let update = "UPDATE players SET last_seen = ?2 WHERE account = ?1 AND (last_seen IS NULL OR last_seen <= ?3)";
        let stale = sql(now.saturating_sub(PRESENCE_WRITE_EVERY_S));
        self.write(|db| Ok(db.execute(update, params![hex(account), sql(now), stale]).map(drop)?))
    }

    /// Whether `account` hides their presence.
    pub fn presence_hidden(&self, account: Felt) -> store::Result<bool> {
        let query = "SELECT presence_hidden FROM players WHERE account = ?1";
        let hidden = self.read(|db| Ok(db.query_row(query, [hex(account)], |r| r.get(0)).optional()?))?;
        Ok(hidden.unwrap_or(false))
    }

    pub fn hide_presence(&self, account: Felt, hidden: bool) -> store::Result<()> {
        let update = "UPDATE players SET presence_hidden = ?2 WHERE account = ?1";
        self.write(|db| Ok(db.execute(update, params![hex(account), hidden]).map(drop)?))
    }

    /// When `player` was last seen, as `viewer` (`None` a guest) is served it: `None` for a player never seen, hidden,
    /// or with a block between the two, either way (the same answer as a player the service does not know).
    pub fn last_seen(&self, viewer: Option<Felt>, player: Felt) -> store::Result<Option<u64>> {
        let query = "SELECT last_seen FROM players WHERE account = ?2 AND NOT presence_hidden AND NOT EXISTS \
            (SELECT 1 FROM blocks WHERE (blocker = ?1 AND blocked = ?2) OR (blocker = ?2 AND blocked = ?1))";
        let viewer = viewer.map(hex).unwrap_or_default();
        self.read(|db| {
            let seen: Option<Option<i64>> = db.query_row(query, [viewer, hex(player)], |r| r.get(0)).optional()?;
            Ok(seen.flatten().map(time))
        })
    }
}

impl Social {
    /// `account` was active now: one write a minute at most, the last kept in memory so that a request within the minute
    /// does not take the writer.
    pub(crate) async fn seen(&self, account: Felt) -> Result<(), Refusal> {
        let now = self.now();
        let seen = || self.inner.seen.lock().unwrap_or_else(|p| p.into_inner());
        if seen().get(&account).is_some_and(|at| now < at + PRESENCE_WRITE_EVERY_S) {
            return Ok(());
        }
        // Kept in memory once written only: a failed write is tried again on the next request.
        self.db(move |store| store.touch(account, now)).await?;
        let mut seen = seen();
        if seen.len() > SEEN_KEPT_MAX {
            seen.retain(|_, at| now < *at + PRESENCE_WRITE_EVERY_S);
        }
        seen.insert(account, now);
        Ok(())
    }
}

/// `GET /v1/me/presence`.
pub async fn setting(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    let hidden = social.db(move |store| store.presence_hidden(player.account)).await?;
    let body = serde_json::to_string(&PresenceSetting { hidden }).map_err(|e| Refusal::internal(&e))?;
    Ok(json(StatusCode::OK, body))
}

/// `PUT /v1/me/presence`: a `PresenceSetting`.
pub async fn set(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let PresenceSetting { hidden } =
        serde_json::from_str(&body).map_err(|_| Refusal::new(ErrorCode::Invalid, "not a presence setting"))?;
    social
        .db(move |store| store.hide_presence(player.account, hidden))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}
