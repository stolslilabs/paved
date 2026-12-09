//! The follows and the blocks (S2, #1232), game-core's `follow.ts` with the service as the authority. A follow is signed
//! (SNIP-12 `Follow`) and kept with its signature; its rate, its refusals and the cap are checked and the follow written
//! in one transaction. A block ends both follows; it is private, not signed, and never shown to the blocked player. The
//! other writes (unfollow, remove a follower, unblock, mute, unmute, see the followers) are never refused but a mute of
//! oneself; a no-op is answered as a change.

use std::sync::atomic::Ordering;

use axum::extract::State;
use axum::http::StatusCode;
use paved_protocol::wire::players::{FollowRequest, TargetRequest};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, Signature, TypedMessage, verify};
use rusqlite::{Transaction, TransactionBehavior, params};

use crate::limits::Exceeded;
use crate::login::unavailable;
use crate::refusal::Refusal;
use crate::rules::{FOLLOW_LIMIT, FOLLOW_SKEW_S, FOLLOWS_PER_MINUTE};
use crate::store::{self, Store, hex, sql, time};
use crate::{Player, Social};

/// A write's answer: whether it changed anything (false: a no-op), or its refusal (game-core's code, or the rate's).
pub type Written = Result<bool, Refusal>;

fn refused(code: ErrorCode) -> Refusal {
    let hidden = matches!(code, ErrorCode::UnknownPlayer | ErrorCode::Blocked);
    Refusal::new(
        code,
        if hidden {
            "no such player"
        } else {
            "the rules refuse it"
        },
    )
}

/// `follow.ts`'s `checkFollow`, then the write; one query reads whether `b` is a player and any block between the two.
fn follow_in(
    tx: &Transaction,
    a: &str,
    b: &str,
    (at, now): (u64, u64),
    signature: Signature,
) -> rusqlite::Result<Written> {
    if a == b {
        return Ok(Err(refused(ErrorCode::SelfTarget)));
    }
    let (player, block): (bool, Option<bool>) = tx.query_row(
        "SELECT EXISTS (SELECT 1 FROM players WHERE account = ?2), (SELECT blocker = ?1 FROM blocks \
         WHERE (blocker = ?1 AND blocked = ?2) OR (blocker = ?2 AND blocked = ?1) ORDER BY blocker = ?1 DESC LIMIT 1)",
        params![a, b],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    let refusal = match block {
        Some(true) => Some(ErrorCode::Blocking),
        Some(false) => Some(ErrorCode::Blocked),
        None => (!player).then_some(ErrorCode::UnknownPlayer),
    };
    if let Some(code) = refusal {
        return Ok(Err(refused(code)));
    }
    let present = "SELECT EXISTS (SELECT 1 FROM follows WHERE follower = ?1 AND followed = ?2)";
    if tx.query_row(present, params![a, b], |row| row.get(0))? {
        return Ok(Ok(false));
    }
    let count: u32 = tx.query_row("SELECT count(*) FROM follows WHERE follower = ?1", [a], |row| {
        row.get(0)
    })?;
    if count >= FOLLOW_LIMIT {
        return Ok(Err(refused(ErrorCode::Limit)));
    }
    tx.execute(
        "INSERT INTO follows (follower, followed, at, signature_r, signature_s, stored_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![a, b, sql(at), hex(signature.r), hex(signature.s), sql(now)],
    )?;
    Ok(Ok(true))
}

impl Store {
    /// `follower` asks to follow `followed` at `now`, signed at `at`: counted against the rate (each request the rate
    /// lets through counts, whatever its answer), then `follow_in`. A follow already there keeps its own signature.
    pub fn follow(
        &self,
        follower: Felt,
        followed: Felt,
        at: u64,
        signature: Signature,
        now: u64,
    ) -> store::Result<Written> {
        let (a, b) = (hex(follower), hex(followed));
        self.write(|db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let window = sql(now.saturating_sub(60));
            let prune = "DELETE FROM follow_requests WHERE follower = ?1 AND at <= ?2";
            tx.execute(prune, params![a, window])?;
            let (count, oldest): (u32, Option<i64>) = tx.query_row(
                "SELECT count(*), min(at) FROM follow_requests WHERE follower = ?1",
                [&a],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            let written = if count >= FOLLOWS_PER_MINUTE {
                let retry_at = oldest.map_or(now, time) + 60;
                Err(Refusal::limited(ErrorCode::RateLimited, Exceeded { retry_at }))
            } else {
                let request = "INSERT INTO follow_requests (follower, at) VALUES (?1, ?2)";
                tx.execute(request, params![a, sql(now)])?;
                follow_in(&tx, &a, &b, (at, now), signature)?
            };
            tx.commit()?;
            Ok(written)
        })
    }

    /// `blocker` blocks `blocked` (any address) from `at`: both follows end; a block already there keeps its time.
    pub fn block(&self, blocker: Felt, blocked: Felt, at: u64) -> store::Result<Written> {
        if blocker == blocked {
            return Ok(Err(refused(ErrorCode::SelfTarget)));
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
            self.blocks_changed.fetch_add(1, Ordering::SeqCst);
            Ok(Ok(ended + added > 0))
        })
    }

    /// Runs `delete` on `a` and `b`: whether it removed a row.
    fn undo(&self, delete: &str, a: Felt, b: Felt) -> store::Result<Written> {
        let (a, b) = (hex(a), hex(b));
        self.write(|db| Ok(Ok(db.execute(delete, params![a, b])? > 0)))
    }

    /// `follower` stops following `followed`.
    pub fn unfollow(&self, follower: Felt, followed: Felt) -> store::Result<Written> {
        let delete = "DELETE FROM follows WHERE follower = ?1 AND followed = ?2";
        self.undo(delete, follower, followed)
    }

    /// `blocker` unblocks `blocked`; the follows the block ended stay ended. The count moves under the writer, as a
    /// block's, so that no message the writer commits after it is filtered by the old block.
    pub fn unblock(&self, blocker: Felt, blocked: Felt) -> store::Result<Written> {
        let (a, b) = (hex(blocker), hex(blocked));
        self.write(|db| {
            let removed = db.execute("DELETE FROM blocks WHERE blocker = ?1 AND blocked = ?2", params![a, b])? > 0;
            self.blocks_changed.fetch_add(1, Ordering::SeqCst);
            Ok(Ok(removed))
        })
    }

    /// `muter` mutes `muted` (any address) from `at` (`chat.ts`'s `muteRefusal`: not oneself); a mute already there
    /// keeps its time. The one mute store of the World and, with S4 (#1234), a guild's conversation (`hiddenFrom`):
    /// the pages, the overview's counts and the muter's sockets leave the author out.
    pub fn mute(&self, muter: Felt, muted: Felt, at: u64) -> store::Result<Written> {
        if muter == muted {
            return Ok(Err(refused(ErrorCode::SelfTarget)));
        }
        let insert = "INSERT OR IGNORE INTO mutes (muter, muted, at) VALUES (?1, ?2, ?3)";
        self.muting(insert, muter, muted, Some(at))
    }

    pub fn unmute(&self, muter: Felt, muted: Felt) -> store::Result<Written> {
        self.muting("DELETE FROM mutes WHERE muter = ?1 AND muted = ?2", muter, muted, None)
    }

    /// Runs a mute's `write`, its mark counted under the writer, as a block's, so that the muter's sockets read it.
    fn muting(&self, write: &str, muter: Felt, muted: Felt, at: Option<u64>) -> store::Result<Written> {
        let (a, b) = (hex(muter), hex(muted));
        self.write(|db| {
            let changed = match at {
                Some(at) => db.execute(write, params![a, b, sql(at)])?,
                None => db.execute(write, params![a, b])?,
            };
            self.marked(&a);
            Ok(Ok(changed > 0))
        })
    }

    /// `player` saw their followers at `at` (the service's clock): those stored by then are no longer new.
    pub fn see_followers(&self, player: Felt, at: u64) -> store::Result<()> {
        let update = "UPDATE players SET followers_seen_at = max(followers_seen_at, ?2) WHERE account = ?1";
        self.write(|db| Ok(db.execute(update, params![hex(player), sql(at)]).map(drop)?))
    }
}

impl Social {
    /// Whether `signature` over `hash` is the player's: checked with the key their session keeps, or, for an account
    /// that tells no key (0), by its contract.
    pub(crate) async fn signed_by(&self, player: &Player, hash: Felt, signature: Signature) -> Result<(), Refusal> {
        let valid = if player.public_key == Felt::ZERO {
            let accounts = &self.inner.login.accounts;
            let answer = accounts.is_valid_signature(player.account, hash, signature).await;
            answer.map_err(unavailable)? == Some(true)
        } else {
            verify(player.public_key, hash, &signature)
        };
        let bad = || Refusal::new(ErrorCode::BadSignature, "not the account's signature");
        valid.then_some(()).ok_or_else(bad)
    }
}

/// An address as a request names it: `0x` and hexadecimal digits.
fn target(body: &str) -> Result<Felt, Refusal> {
    let invalid = || Refusal::new(ErrorCode::Invalid, "not a target request");
    let TargetRequest { target } = serde_json::from_str(body).map_err(|_| invalid())?;
    target
        .strip_prefix("0x")
        .and_then(|_| Felt::from_hex(&target).ok())
        .ok_or_else(invalid)
}

/// A write's answer: 204, or its refusal; `blocked` as an address no player has, word for word.
fn answer(written: Written) -> Result<StatusCode, Refusal> {
    match written {
        Ok(_) => Ok(StatusCode::NO_CONTENT),
        Err(refusal) if refusal.0.code == ErrorCode::Blocked => Err(refused(ErrorCode::UnknownPlayer)),
        Err(refusal) => Err(refusal),
    }
}

/// `POST /v1/me/follow`: a `FollowRequest`. Its follower is the session's player, its time now (within
/// `FOLLOW_SKEW_S`), its signature theirs; then the rate and the rules, in one transaction.
pub async fn follow(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let FollowRequest { follow, signature } =
        serde_json::from_str(&body).map_err(|_| Refusal::new(ErrorCode::Invalid, "not a follow request"))?;
    if follow.follower != player.account {
        return Err(Refusal::new(ErrorCode::BadSignature, "a follow is its follower's"));
    }
    let now = social.now();
    if follow.at.abs_diff(now) > FOLLOW_SKEW_S {
        return Err(Refusal::new(ErrorCode::Invalid, "signed too long ago: sign again"));
    }
    let hash = follow.message_hash(social.inner.login.chain_id, player.account);
    social.signed_by(&player, hash, signature).await?;
    let (a, b, at) = (follow.follower, follow.followed, follow.at);
    answer(social.db(move |store| store.follow(a, b, at, signature, now)).await?)
}

/// A write about the request's target: the store's, with the session's player, the target and now.
type Write = fn(&Store, Felt, Felt, u64) -> store::Result<Written>;

async fn write(social: Social, player: Player, body: String, op: Write) -> Result<StatusCode, Refusal> {
    let (target, now) = (target(&body)?, social.now());
    answer(social.db(move |store| op(store, player.account, target, now)).await?)
}

/// `POST /v1/me/block`: refused `self` only; any address may be blocked, so the answer tells nothing of it.
pub async fn block(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    write(social, player, body, Store::block).await
}

/// `POST /v1/me/unfollow`.
pub async fn unfollow(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    write(social, player, body, |store, me, target, _| store.unfollow(me, target)).await
}

/// `POST /v1/me/remove-follower`: the target's follow of the player ends; they are not told.
pub async fn remove_follower(State(s): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    write(s, player, body, |store, me, target, _| store.unfollow(target, me)).await
}

/// `POST /v1/me/unblock`.
pub async fn unblock(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    write(social, player, body, |store, me, target, _| store.unblock(me, target)).await
}

/// `POST /v1/me/mute`: refused `self` only, as a block.
pub async fn mute(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    write(social, player, body, Store::mute).await
}

/// `POST /v1/me/unmute`.
pub async fn unmute(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    write(social, player, body, |store, me, target, _| store.unmute(me, target)).await
}

/// `POST /v1/me/followers/seen`: the followers so far are no longer new.
pub async fn see_followers(State(social): State<Social>, player: Player) -> Result<StatusCode, Refusal> {
    let now = social.now();
    social.db(move |store| store.see_followers(player.account, now)).await?;
    Ok(StatusCode::NO_CONTENT)
}
