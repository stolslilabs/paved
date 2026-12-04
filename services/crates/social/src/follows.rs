//! The follows and the blocks (S2, #1232): game-core's `follow.ts`, with the service as the rules' authority. A follow is
//! signed by its follower (SNIP-12 `Follow`) and kept with its signature; its refusals are `follow.ts`'s (`self`,
//! `blocking`, `limit`), the cap checked and the follow written in one transaction. A block ends both follows between
//! its players; it is private, not signed, and never shown to the blocked player: a follow they ask of their blocker is
//! answered as one of an address no player has (`unknown-player`), and their status of the blocker says nothing of it.

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::wire::players::{FollowRequest, FollowStatus, TargetRequest};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, Signature, TypedMessage, verify};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

use crate::limits::{Limit, Rule, Subject};
use crate::login::unavailable;
use crate::refusal::{Refusal, json};
use crate::rules::{FOLLOW_LIMIT, FOLLOW_SKEW_S, FOLLOWS_PER_MINUTE};
use crate::store::{self, Store, hex, sql, time};
use crate::{Player, Social};

/// The follows a player asks, counted whatever their answer.
pub const FOLLOWS_PER_PLAYER: Limit = Limit {
    name: "follow",
    rule: Rule::Window {
        max: FOLLOWS_PER_MINUTE,
        period_s: 60,
    },
};

/// A write's answer: whether it changed anything (false: a no-op), or game-core's refusal.
pub type Written = std::result::Result<bool, ErrorCode>;

/// The block between `a` and `b`, either way: `blocking` when `a` blocks `b` (looked at first), `blocked` when `b` blocks `a`.
fn block_between(db: &Connection, a: &str, b: &str) -> rusqlite::Result<Option<ErrorCode>> {
    let blocker: Option<String> = db
        .query_row(
            "SELECT blocker FROM blocks WHERE (blocker = ?1 AND blocked = ?2) OR (blocker = ?2 AND blocked = ?1) \
             ORDER BY blocker = ?1 DESC LIMIT 1",
            params![a, b],
            |row| row.get(0),
        )
        .optional()?;
    Ok(blocker.map(|by| {
        if by == a {
            ErrorCode::Blocking
        } else {
            ErrorCode::Blocked
        }
    }))
}

impl Store {
    /// `follower` follows `followed` from `at`, with the follower's `signature`; a follow already there keeps its own.
    pub fn follow(&self, follower: Felt, followed: Felt, at: u64, signature: Signature) -> store::Result<Written> {
        if follower == followed {
            return Ok(Err(ErrorCode::SelfTarget));
        }
        let (a, b) = (hex(follower), hex(followed));
        self.write(|db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if let Some(code) = block_between(&tx, &a, &b)? {
                return Ok(Err(code));
            }
            let present = "SELECT 1 FROM follows WHERE follower = ?1 AND followed = ?2";
            if tx.query_row(present, params![a, b], |_| Ok(())).optional()?.is_some() {
                return Ok(Ok(false));
            }
            let count: u32 = tx.query_row("SELECT count(*) FROM follows WHERE follower = ?1", [&a], |row| {
                row.get(0)
            })?;
            if count >= FOLLOW_LIMIT {
                return Ok(Err(ErrorCode::Limit));
            }
            tx.execute(
                "INSERT INTO follows (follower, followed, at, signature_r, signature_s) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![a, b, sql(at), hex(signature.r), hex(signature.s)],
            )?;
            tx.commit()?;
            Ok(Ok(true))
        })
    }

    /// `follower` stops following `followed` (also a follower removed by the one they follow, who is not told).
    pub fn unfollow(&self, follower: Felt, followed: Felt) -> store::Result<bool> {
        let query = "DELETE FROM follows WHERE follower = ?1 AND followed = ?2";
        self.write(|db| Ok(db.execute(query, params![hex(follower), hex(followed)])? > 0))
    }

    /// `blocker` blocks `blocked` from `at`: each one's follow of the other ends; a block already there keeps its time.
    pub fn block(&self, blocker: Felt, blocked: Felt, at: u64) -> store::Result<Written> {
        if blocker == blocked {
            return Ok(Err(ErrorCode::SelfTarget));
        }
        let (a, b) = (hex(blocker), hex(blocked));
        self.write(|db| {
            let tx = db.transaction()?;
            let ended = tx.execute(
                "DELETE FROM follows WHERE (follower = ?1 AND followed = ?2) OR (follower = ?2 AND followed = ?1)",
                params![a, b],
            )?;
            let added = tx.execute(
                "INSERT OR IGNORE INTO blocks (blocker, blocked, at) VALUES (?1, ?2, ?3)",
                params![a, b, sql(at)],
            )?;
            tx.commit()?;
            Ok(Ok(ended + added > 0))
        })
    }

    /// `blocker` unblocks `blocked`; the follows the block ended stay ended.
    pub fn unblock(&self, blocker: Felt, blocked: Felt) -> store::Result<bool> {
        let query = "DELETE FROM blocks WHERE blocker = ?1 AND blocked = ?2";
        self.write(|db| Ok(db.execute(query, params![hex(blocker), hex(blocked)])? > 0))
    }

    /// `target` as `me` sees them: never whether `target` blocks `me`.
    pub fn follow_status(&self, me: Felt, target: Felt) -> store::Result<FollowStatus> {
        self.read(|db| {
            Ok(db.query_row(
                "SELECT EXISTS (SELECT 1 FROM follows WHERE follower = ?1 AND followed = ?2), \
                        EXISTS (SELECT 1 FROM follows WHERE follower = ?2 AND followed = ?1), \
                        EXISTS (SELECT 1 FROM blocks WHERE blocker = ?1 AND blocked = ?2), \
                        (SELECT count(*) FROM follows WHERE followed = ?2), \
                        (SELECT count(*) FROM follows WHERE follower = ?2)",
                params![hex(me), hex(target)],
                |row| {
                    let (following, follows_you) = (row.get(0)?, row.get(1)?);
                    Ok(FollowStatus {
                        following,
                        follows_you,
                        friend: following && follows_you,
                        blocking: row.get(2)?,
                        followers: time(row.get(3)?),
                        followed: time(row.get(4)?),
                    })
                },
            )?)
        })
    }
}

impl Social {
    /// Whether `signature` over `hash` is the player's: checked with the key their session keeps, or, for an account
    /// that tells no key (0), by its contract.
    async fn signed_by(&self, player: &Player, hash: Felt, signature: Signature) -> Result<(), Refusal> {
        let valid = if player.public_key == Felt::ZERO {
            let accounts = &self.inner.login.accounts;
            let answer = accounts.is_valid_signature(player.account, hash, signature).await;
            answer.map_err(unavailable)? == Some(true)
        } else {
            verify(player.public_key, hash, &signature)
        };
        valid.then_some(()).ok_or_else(|| {
            Refusal::new(
                ErrorCode::BadSignature,
                "the follow is not signed by the session's account",
            )
        })
    }
}

/// An address as a request names it: `0x` and hexadecimal digits.
fn address(text: &str) -> Result<Felt, Refusal> {
    text.strip_prefix("0x")
        .and_then(|_| Felt::from_hex(text).ok())
        .ok_or_else(|| Refusal::new(ErrorCode::Invalid, "not an address"))
}

fn target(body: &str) -> Result<Felt, Refusal> {
    let request: TargetRequest =
        serde_json::from_str(body).map_err(|_| Refusal::new(ErrorCode::Invalid, "not a target request"))?;
    address(&request.target)
}

/// A write's answer: 204, or its refusal; `blocked` as an address no player has.
fn answer(written: Written) -> Result<StatusCode, Refusal> {
    match written {
        Ok(_) => Ok(StatusCode::NO_CONTENT),
        Err(ErrorCode::Blocked) => Err(Refusal::new(ErrorCode::UnknownPlayer, "no such player")),
        Err(code) => Err(Refusal::new(code, "the rules refuse it")),
    }
}

/// `POST /v1/me/follow`: a `FollowRequest`. Its follower is the session's player, its time now (within
/// `FOLLOW_SKEW_S`), its signature theirs; then the rate, then the rules.
pub async fn follow(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let FollowRequest { follow, signature } =
        serde_json::from_str(&body).map_err(|_| Refusal::new(ErrorCode::Invalid, "not a follow request"))?;
    if follow.follower != player.account {
        return Err(Refusal::new(
            ErrorCode::BadSignature,
            "a follow is signed by its follower",
        ));
    }
    let now = social.now();
    if follow.at.abs_diff(now) > FOLLOW_SKEW_S {
        return Err(Refusal::new(
            ErrorCode::Invalid,
            "the follow's time is not now: sign it again",
        ));
    }
    let hash = follow.message_hash(social.inner.login.chain_id, player.account);
    social.signed_by(&player, hash, signature).await?;
    social
        .limits()
        .check(FOLLOWS_PER_PLAYER, Subject::Player(player.account), now)
        .map_err(|exceeded| Refusal::limited(ErrorCode::RateLimited, exceeded))?;
    answer(
        social
            .db(move |store| store.follow(follow.follower, follow.followed, follow.at, signature))
            .await?,
    )
}

/// `POST /v1/me/unfollow`: never refused.
pub async fn unfollow(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let target = target(&body)?;
    answer(Ok(social
        .db(move |store| store.unfollow(player.account, target))
        .await?))
}

/// `POST /v1/me/remove-follower`: the target's follow of the player ends; never refused.
pub async fn remove_follower(
    State(social): State<Social>,
    player: Player,
    body: String,
) -> Result<StatusCode, Refusal> {
    let target = target(&body)?;
    answer(Ok(social
        .db(move |store| store.unfollow(target, player.account))
        .await?))
}

/// `POST /v1/me/block`: refused `self` only.
pub async fn block(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let (target, now) = (target(&body)?, social.now());
    answer(social.db(move |store| store.block(player.account, target, now)).await?)
}

/// `POST /v1/me/unblock`: never refused.
pub async fn unblock(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let target = target(&body)?;
    answer(Ok(social
        .db(move |store| store.unblock(player.account, target))
        .await?))
}

/// `GET /v1/players/{address}/follow`: a `FollowStatus`.
pub async fn status(
    State(social): State<Social>,
    player: Player,
    Path(text): Path<String>,
) -> Result<Response, Refusal> {
    let target = address(&text)?;
    let status = social
        .db(move |store| store.follow_status(player.account, target))
        .await?;
    let body = serde_json::to_string(&status).map_err(|e| Refusal::internal(&e))?;
    Ok(json(StatusCode::OK, body))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::tests::TempFile;
    use serde_json::Value;

    /// Each scenario of `social-rules.json`'s `follows`, generated from game-core's `follow.ts`, gets its answers.
    #[test]
    fn every_follow_scenario_of_the_fixture_gets_game_cores_answers() {
        let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/social-rules.json")).unwrap();
        let scenarios = fixture["follows"].as_array().unwrap();
        assert_eq!(scenarios.len(), 5);
        let signature = Signature {
            r: Felt::ONE,
            s: Felt::TWO,
        };
        for scenario in scenarios {
            let file = TempFile::new("follow-cases");
            let store = Store::open(&file.0).unwrap();
            for (at, step) in scenario["steps"].as_array().unwrap().iter().enumerate() {
                let felt = |key: &str| address(step[key].as_str().unwrap()).unwrap();
                let (player, target, at) = (felt("player"), felt("target"), at as u64);
                let written = match step["op"].as_str().unwrap() {
                    "follow" => store.follow(player, target, at, signature).unwrap(),
                    "unfollow" => Ok(store.unfollow(player, target).unwrap()),
                    "removeFollower" => Ok(store.unfollow(target, player).unwrap()),
                    "block" => store.block(player, target, at).unwrap(),
                    "unblock" => Ok(store.unblock(player, target).unwrap()),
                    op => panic!("unknown op {op}"),
                };
                let got = match written {
                    Ok(changed) => Value::from(if changed { "changed" } else { "no-op" }),
                    Err(code) => serde_json::to_value(code).unwrap(),
                };
                assert_eq!(got, step["answer"], "{}, step {at}", scenario["about"]);
            }
        }
    }

    #[test]
    fn the_cap_refuses_the_follow_past_it_but_not_one_already_there() {
        let file = TempFile::new("follow-cap");
        let store = Store::open(&file.0).unwrap();
        let (me, sig) = (
            Felt::ONE,
            Signature {
                r: Felt::ONE,
                s: Felt::TWO,
            },
        );
        for n in 0..FOLLOW_LIMIT {
            assert_eq!(store.follow(me, Felt::from(n + 100), 0, sig).unwrap(), Ok(true));
        }
        assert_eq!(
            store.follow(me, Felt::from(99u32), 0, sig).unwrap(),
            Err(ErrorCode::Limit)
        );
        assert_eq!(store.follow(me, Felt::from(100u32), 0, sig).unwrap(), Ok(false));
        assert_eq!(
            store.follow_status(Felt::TWO, me).unwrap().followed,
            u64::from(FOLLOW_LIMIT)
        );
    }
}
