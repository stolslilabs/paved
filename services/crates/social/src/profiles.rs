//! The profiles, the follow status, the lists and the suggestions (S2, #1232 parts 3 and 4): the service's facts (the
//! follows, presence) joined with the indexer's (name, level), read through its API and kept `FACTS_KEPT_S` while the
//! indexer serves the head they were read at (and stored, for the search and the ranking: `search`) (a newer head, a rewind or a replaced block makes them stale). A list's
//! row whose facts the indexer cannot tell is served without them (no name, level 0): the lists are the service's own
//! and stay served while the indexer is down.

use std::collections::HashMap;

use axum::extract::{Path, State};
use axum::response::Response;
use paved_protocol::Felt;
use paved_protocol::wire::players::{FollowLists, FollowRow, FollowStatus, PublicProfile};
use paved_protocol::wire::social::{ErrorCode, Page};
use rusqlite::{Connection, params};

use crate::levels::{FACTS_KEPT_S, Facts};
use crate::refusal::Refusal;
use crate::rules::ONLINE_WINDOW_S;
use crate::store::{self, Store, felt, hex, sql, time};
use crate::world::answer;
use crate::{Player, Social};

/// Past this many facts kept, the stale ones are dropped.
const FACTS_KEPT_MAX: usize = 10_000;

/// A player on a list, from the store: `since` as `FollowRow`'s, `last_seen` as `Store::last_seen` serves it to `?1`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    pub account: Felt,
    pub since: u64,
    pub is_new: bool,
    pub last_seen: Option<u64>,
}

/// The lists, each a query of `(a, since, new)` for the player `?1`.
const FRIENDS: &str = "SELECT f.followed AS a, max(f.at, b.at) AS since, 0 AS new FROM follows f JOIN follows b \
    ON b.follower = f.followed AND b.followed = ?1 WHERE f.follower = ?1";
const FOLLOWING: &str = "SELECT followed AS a, at AS since, 0 AS new FROM follows WHERE follower = ?1";
/// A follower is new when stored after the player last saw them, both by the service's clock (never the signed `at`).
const FOLLOWERS: &str = "SELECT follower AS a, at AS since, stored_at > coalesce((SELECT followers_seen_at FROM players \
    WHERE account = ?1), 0) AS new FROM follows WHERE followed = ?1";
const BLOCKED: &str = "SELECT blocked AS a, at AS since, 0 AS new FROM blocks WHERE blocker = ?1";
const MUTED: &str = "SELECT muted AS a, at AS since, 0 AS new FROM mutes WHERE muter = ?1";
/// #1232's rule (open point 1): the friends' follows first, friends of friends (the most followed by the friends first),
/// then, to fill the 10, the followers not followed back (oldest first, `follow.ts`'s `suggestFollows` source); never
/// the player, whom they follow, or a player a block stands between. `since` is the rank. The guild's members and the
/// recent opponents come after the friends of friends once the indexer serves them (#1230).
const SUGGESTED: &str = "SELECT a, row_number() OVER (ORDER BY min(rank), sum(rank = 0) DESC, min(k), a) AS since, \
    0 AS new FROM (SELECT g.followed AS a, 0 AS rank, NULL AS k FROM follows f JOIN follows b \
    ON b.follower = f.followed AND b.followed = ?1 JOIN follows g ON g.follower = f.followed WHERE f.follower = ?1 \
    UNION ALL SELECT follower, 1, at FROM follows WHERE followed = ?1) WHERE a <> ?1 \
    AND a NOT IN (SELECT followed FROM follows WHERE follower = ?1) AND NOT EXISTS (SELECT 1 FROM blocks \
    WHERE (blocker = ?1 AND blocked = a) OR (blocker = a AND blocked = ?1)) GROUP BY a ORDER BY since LIMIT 10";

/// By presence (`presence.ts`'s `byPresence`): online first (`w` the window's start), then the latest seen.
const BY_PRESENCE: &str = "coalesce(seen, 0) > w DESC, coalesce(seen, 0) DESC, x.since";

fn rows(db: &Connection, list: &str, order: &str, me: &str, now: u64) -> rusqlite::Result<Vec<Row>> {
    let query = format!(
        "SELECT x.a, x.since, x.new, CASE WHEN p.presence_hidden OR EXISTS (SELECT 1 FROM blocks WHERE \
         (blocker = ?1 AND blocked = x.a) OR (blocker = x.a AND blocked = ?1)) THEN NULL ELSE p.last_seen END AS seen, \
         ?2 AS w FROM ({list}) x LEFT JOIN players p ON p.account = x.a ORDER BY {order}"
    );
    let window = sql(now.saturating_sub(u64::from(ONLINE_WINDOW_S)));
    db.prepare(&query)?
        .query_map(params![me, window], |r| {
            let account = felt(r.get(0)?)?;
            let seen: Option<i64> = r.get(3)?;
            Ok(Row {
                account,
                since: time(r.get(1)?),
                is_new: r.get(2)?,
                last_seen: seen.map(time),
            })
        })?
        .collect()
}

impl Store {
    /// `player`'s lists, by presence but the blocks and the mutes (the latest first): friends, following, followers,
    /// blocked, muted.
    pub fn lists(&self, player: Felt, now: u64) -> store::Result<[Vec<Row>; 5]> {
        let me = hex(player);
        self.read(|db| {
            let list = |q, order| rows(db, q, order, &me, now);
            let latest = "x.since DESC";
            let lists = [
                (FRIENDS, BY_PRESENCE),
                (FOLLOWING, BY_PRESENCE),
                (FOLLOWERS, BY_PRESENCE),
            ];
            let [a, b, c] = lists.map(|(q, order)| list(q, order));
            Ok([a?, b?, c?, list(BLOCKED, latest)?, list(MUTED, latest)?])
        })
    }

    /// Whom `player` may follow, at most 10 (game-core's `SUGGESTION_LIMIT`), in order.
    pub fn suggestions(&self, player: Felt, now: u64) -> store::Result<Vec<Row>> {
        self.read(|db| Ok(rows(db, SUGGESTED, "x.since", &hex(player), now)?))
    }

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
        if facts.known {
            let (name, level) = (facts.name.clone(), facts.level);
            let keep = move |store: &Store| store.keep_facts(account, name.as_deref(), level, now);
            if let Err(e) = self.db(keep).await {
                tracing::warn!(error = %e.0.detail, "a player's facts could not be kept");
            }
        }
        let mut kept = lock();
        if kept.len() > FACTS_KEPT_MAX {
            kept.retain(|_, (_, at)| now < *at + FACTS_KEPT_S);
        }
        kept.insert(account, (facts.clone(), now));
        Ok(facts)
    }

    /// The profiles of `rows`, their facts read at once; those the indexer cannot tell left without them.
    pub(crate) async fn profiles(&self, rows: &[Row]) -> Vec<PublicProfile> {
        let mut reads = tokio::task::JoinSet::new();
        for row in rows {
            let (social, account) = (self.clone(), row.account);
            reads.spawn(async move { (account, social.facts(account).await.unwrap_or_default()) });
        }
        let facts: HashMap<Felt, Facts> = reads.join_all().await.into_iter().collect();
        let profile = |row: &Row| {
            public(
                row.account,
                facts.get(&row.account).cloned().unwrap_or_default(),
                row.last_seen,
            )
        };
        rows.iter().map(profile).collect()
    }

    async fn follow_rows(&self, rows: Vec<Row>) -> Vec<FollowRow> {
        let profiles = self.profiles(&rows).await;
        let row = |(r, profile): (Row, _)| FollowRow {
            profile,
            since: r.since,
            is_new: r.is_new,
        };
        rows.into_iter().zip(profiles).map(row).collect()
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

/// `GET /v1/me/follows`.
pub async fn lists(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    let now = social.now();
    let [friends, following, followers, blocked, _] = social.db(move |store| store.lists(player.account, now)).await?;
    let new_followers = followers.iter().filter(|r| r.is_new).count() as u64;
    answer(serde_json::to_string(&FollowLists {
        friends: social.follow_rows(friends).await,
        following: social.follow_rows(following).await,
        followers: social.follow_rows(followers).await,
        new_followers,
        blocked: social.follow_rows(blocked).await,
    }))
}

/// `GET /v1/me/mutes`: one page, the latest first.
pub async fn mutes(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    let now = social.now();
    let [.., muted] = social.db(move |store| store.lists(player.account, now)).await?;
    answer(serde_json::to_string(&Page {
        items: social.profiles(&muted).await,
        next: None,
    }))
}

/// `GET /v1/me/suggestions`: one page.
pub async fn suggestions(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    let now = social.now();
    let rows = social.db(move |store| store.suggestions(player.account, now)).await?;
    answer(serde_json::to_string(&Page {
        items: social.profiles(&rows).await,
        next: None,
    }))
}
