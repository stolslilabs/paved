//! The profiles and the follow status (S2, #1232 part 3): the service's facts (the follows, presence) joined with the
//! indexer's (name, level), read through its API and kept `FACTS_KEPT_S` while the indexer serves
//! the head they were read at (a newer head, a rewind or a replaced block makes them stale).

use axum::extract::{Path, State};
use axum::response::Response;
use paved_protocol::Felt;
use paved_protocol::wire::players::{FollowStatus, PublicProfile};
use paved_protocol::wire::social::ErrorCode;

use crate::levels::{FACTS_KEPT_S, Facts};
use crate::refusal::Refusal;
use crate::store::{self, Store, hex, time};
use crate::world::answer;
use crate::{Player, Social};

/// Past this many facts kept, the stale ones are dropped.
const FACTS_KEPT_MAX: usize = 10_000;

impl Store {
    /// `other` as `player` sees them; never whether `other` blocks `player`.
    pub fn status(&self, player: Felt, other: Felt) -> store::Result<FollowStatus> {
        let query = "SELECT EXISTS (SELECT 1 FROM follows WHERE follower = ?1 AND followed = ?2), \
            EXISTS (SELECT 1 FROM follows WHERE follower = ?2 AND followed = ?1), \
            EXISTS (SELECT 1 FROM blocks WHERE blocker = ?1 AND blocked = ?2), \
            (SELECT count(*) FROM follows WHERE followed = ?2), (SELECT count(*) FROM follows WHERE follower = ?2)";
        self.read(|db| {
            Ok(db.query_row(query, [hex(player), hex(other)], |r| {
                let (following, follows_you) = (r.get(0)?, r.get(1)?);
                let (blocking, followers, followed): (_, i64, i64) = (r.get(2)?, r.get(3)?, r.get(4)?);
                let (followers, followed) = (time(followers), time(followed));
                let friend = following && follows_you;
                Ok(FollowStatus {
                    following,
                    follows_you,
                    friend,
                    blocking,
                    followers,
                    followed,
                })
            })?)
        })
    }
}

impl Social {
    /// `account`'s facts: kept, or read from the indexer (`chain-unavailable` when it cannot tell them).
    pub async fn facts(&self, account: Felt) -> Result<Facts, Refusal> {
        let now = self.now();
        let head = self.inner.head.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let lock = || self.inner.facts.lock().unwrap_or_else(|p| p.into_inner());
        let fresh = |(facts, at): &(Facts, u64)| facts.head == head && now < at + FACTS_KEPT_S;
        if let Some((facts, _)) = lock().get(&account).filter(|kept| fresh(kept)) {
            return Ok(facts.clone());
        }
        let facts = self.inner.world.levels.facts(account).await.map_err(|e| {
            tracing::warn!(error = %e, "a profile could not be read from the indexer");
            Refusal::new(ErrorCode::ChainUnavailable, "the chain cannot be read: try again later")
        })?;
        *self.inner.head.lock().unwrap_or_else(|p| p.into_inner()) = facts.head.clone();
        let mut kept = lock();
        if kept.len() > FACTS_KEPT_MAX {
            kept.retain(|_, (_, at)| now < *at + FACTS_KEPT_S);
        }
        kept.insert(account, (facts.clone(), now));
        Ok(facts)
    }
}

/// A profile: the indexer's facts beside the service's presence. The crowns, the league, the score and the look wait
/// for the indexer (#1228).
fn public(account: Felt, facts: Facts, last_seen: Option<u64>) -> PublicProfile {
    let Facts { name, level, .. } = facts;
    let address = hex(account);
    PublicProfile {
        address,
        name,
        look: None,
        level,
        crowns: 0,
        league: 0,
        score: 0,
        last_seen,
    }
}

/// An address of a path: `0x` and hexadecimal digits.
fn address(text: &str) -> Result<Felt, Refusal> {
    let invalid = || Refusal::new(ErrorCode::Invalid, "not an address");
    text.strip_prefix("0x")
        .and_then(|_| Felt::from_hex(text).ok())
        .ok_or_else(invalid)
}

/// `GET /v1/players/{address}`, to anyone: `unknown-player` for an address the indexer does not know. Its presence
/// as `Store::last_seen` serves it, so a block reads as a hidden presence.
pub async fn profile(
    State(social): State<Social>,
    me: Option<Player>,
    Path(text): Path<String>,
) -> Result<Response, Refusal> {
    let account = address(&text)?;
    let facts = social.facts(account).await?;
    if !facts.known {
        return Err(Refusal::new(ErrorCode::UnknownPlayer, "no such player"));
    }
    let viewer = me.map(|p| p.account);
    let last_seen = social.db(move |store| store.last_seen(viewer, account)).await?;
    answer(serde_json::to_string(&public(account, facts, last_seen)))
}

/// `GET /v1/players/{address}/follow`.
pub async fn status(
    State(social): State<Social>,
    player: Player,
    Path(text): Path<String>,
) -> Result<Response, Refusal> {
    let other = address(&text)?;
    answer(serde_json::to_string(
        &social.db(move |store| store.status(player.account, other)).await?,
    ))
}
