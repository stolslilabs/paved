//! Trial and the Puzzle (#1229, part 1; `docs/architecture/puzzle-mode.md`, section 8): `Trial`'s seeded games
//! (`TrialStarted`, `TrialOver`) and the Puzzle's results and claims (`PuzzleRecorded`, `PuzzlePrizeClaimed`), read by
//! this indexer only (`Source::rust_only`), in `puzzle.sql`. A day's ranking is each player's best by score, then the
//! earlier time, then the completion order (`comparePuzzle`). Every result is checked as it is applied: its order follows
//! the chain's, and its `best` and `leader` are those this ranking gives; every claim is by the ranking's first of its
//! day, over. So the ranking's winners are those the contract's claims accept, or the indexer halts.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, named_params, params};

use crate::api::{BadRequest, Failure, LIMIT_MAX, Read, integer, parameters};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{U32_MAX, display_name, player_id};
use crate::store::{Error, Result};

/// The Puzzle's context kind (`trial/context.cairo`); its context of day `d` is `1 + d * 256`.
pub const KIND_PUZZLE: i64 = 1;
/// A Puzzle day, a UTC day (`PUZZLE_DAY_S`).
pub const DAY: i64 = 86_400;
/// The prize of a day's first place (`PUZZLE_PRIZE_COBBLES`).
pub const PRIZE_COBBLES: u64 = 250;
/// The players a standing lists by default (`PUZZLE_STANDING_LIMIT`).
pub const STANDING_LIMIT: u64 = 50;

/// Every player's best of `:day` at block `:head`: their last `best` record.
const BESTS: &str = "WITH b AS (SELECT player, score, time, ord FROM puzzle_records r
    WHERE day = :day AND best = 1 AND block <= :head AND NOT EXISTS (
      SELECT 1 FROM puzzle_records n WHERE n.day = :day AND n.player = r.player AND n.best = 1 AND n.block <= :head
        AND n.ord > r.ord)) ";

type Answer = std::result::Result<String, Failure>;

/// A ranking's bound: the day and the last block counted.
type Bound = (i64, i64);

/// The day's bests in their order (`comparePuzzle`), from `offset`: the player and the score.
fn ranked(db: &Connection, (day, head): Bound, limit: i64, offset: i64) -> rusqlite::Result<Vec<(String, i64)>> {
    let sql = format!("{BESTS} SELECT player, score FROM b ORDER BY score DESC, time, ord LIMIT :limit OFFSET :offset");
    db.prepare_cached(&sql)?
        .query_map(
            named_params! {":day": day, ":head": head, ":limit": limit, ":offset": offset},
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?
        .collect()
}

/// How many players have a result in the bound.
fn players(db: &Connection, (day, head): Bound) -> rusqlite::Result<i64> {
    let sql = format!("{BESTS} SELECT count(*) FROM b");
    db.prepare_cached(&sql)?
        .query_row(named_params! {":day": day, ":head": head}, |r| r.get(0))
}

/// `player`'s best score and place in the bound (`puzzlePlaceAmong`: one more than the bests ranked above it).
fn place(db: &Connection, (day, head): Bound, player: &str) -> rusqlite::Result<Option<(i64, i64)>> {
    let sql = format!(
        "{BESTS} SELECT m.score, 1 + (SELECT count(*) FROM b o WHERE o.score > m.score
           OR (o.score = m.score AND (o.time, o.ord) < (m.time, m.ord))) FROM b m WHERE m.player = :player"
    );
    db.prepare_cached(&sql)?
        .query_row(named_params! {":day": day, ":head": head, ":player": player}, |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()
}

/// The decoder's rules (`decode::rules`): a context of a kind `Trial` serves (1 to 3) in 48 bits, a result with an
/// order, a prize of 250 Cobbles.
pub fn decode(event: Indexed, datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    match event {
        Indexed::TrialStarted | Indexed::TrialOver if !(1..=3).contains(&(datum(0) & 0xff)) || datum(0) >> 48 != 0 => {
            Err(format!("context {}, not a kind of 1 to 3 in 48 bits", datum(0)))
        }
        Indexed::PuzzleRecorded if datum(3) == 0 => Err("order 0".into()),
        Indexed::PuzzlePrizeClaimed if datum(1) != PRIZE_COBBLES => {
            Err(format!("{} cobbles, not {PRIZE_COBBLES}", datum(1)))
        }
        _ => Ok(()),
    }
}

/// Applies a Trial event (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let player = f.padded("player");
    let what = format!(
        "{} of {player} in block {at} (transaction {t}, event {i})",
        event.name()
    );
    let halt = |why: String| Err(Error::Halt(format!("{what}: {why}")));
    let started = |game: i64| -> rusqlite::Result<Option<(String, i64)>> {
        let sql = "SELECT player, context FROM trial_games WHERE game_id = ?1";
        tx.prepare_cached(sql)?
            .query_row([game], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()
    };
    let game = f.int("game_id");
    match event {
        Indexed::TrialStarted => {
            let sql = "INSERT INTO trial_games (block, tx, idx, game_id, player, context, deck_seed, time)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)";
            let row = params![at, t, i, game, player, f.int("context"), f.padded("deck_seed"), time];
            tx.prepare_cached(sql)?.execute(row)?;
        }
        Indexed::TrialOver => {
            let context = f.int("context");
            if started(game)? != Some((player.clone(), context)) {
                return halt(format!(
                    "game {game} was not started by this player in context {context}"
                ));
            }
            let (score, recorded) = (f.int("score"), f.int("recorded"));
            let sql = "SELECT score FROM puzzle_records WHERE game_id = ?1";
            let ranked: Option<i64> = tx.prepare_cached(sql)?.query_row([game], |r| r.get(0)).optional()?;
            if context & 0xff == KIND_PUZZLE && ranked != (recorded == 1).then_some(score) {
                return halt(format!(
                    "recorded {recorded} with score {score}, the Puzzle recorded {ranked:?}"
                ));
            }
            let sql = "INSERT INTO trial_ends (block, tx, idx, game_id, score, recorded, time)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
            tx.prepare_cached(sql)?
                .execute(params![at, t, i, game, score, recorded, time])?;
        }
        Indexed::PuzzleRecorded => {
            let (day, score, ord) = (f.int("day"), f.int("score"), f.int("order"));
            if started(game)? != Some((player.clone(), KIND_PUZZLE + day * 256)) {
                return halt(format!("game {game} is not this player's Puzzle game of day {day}"));
            }
            let last: i64 = tx.query_row("SELECT coalesce(max(ord), 0) FROM puzzle_records", [], |r| r.get(0))?;
            if ord <= last {
                return halt(format!("order {ord} after order {last}: not the chain's order"));
            }
            let bound = (day, at);
            let best = place(tx, bound, &player)?.is_none_or(|(mine, _)| score > mine);
            let leader = ranked(tx, bound, 1, 0)?.first().is_none_or(|(_, first)| score > *first);
            let flags = (f.int("best") == 1, f.int("leader") == 1);
            if flags != (best, leader) {
                return halt(format!(
                    "best and leader {flags:?}, the ranking gives {:?}",
                    (best, leader)
                ));
            }
            let sql =
                "INSERT INTO puzzle_records (block, tx, idx, day, player, game_id, score, time, ord, best, leader)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)";
            let row = params![at, t, i, day, player, game, score, f.int("time"), ord, best, leader];
            tx.prepare_cached(sql)?.execute(row)?;
        }
        _ => {
            let day = f.int("day");
            let first = ranked(tx, (day, at), 1, 0)?.into_iter().next().map(|(p, _)| p);
            if first.as_deref() != Some(player.as_str()) || time < (day + 1) * DAY {
                return halt(format!(
                    "day {day} at {time}: its first is {first:?}, the day ends at {}",
                    (day + 1) * DAY
                ));
            }
            let sql = "INSERT INTO puzzle_claims (block, tx, idx, player, day, cobbles, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
            if tx
                .prepare_cached(sql)?
                .execute(params![at, t, i, player, day, f.int("cobbles"), time])
                .is_err()
            {
                return halt(format!("day {day} is claimed already"));
            }
        }
    }
    Ok(())
}

/// The read of a Puzzle route (`parts`: the path split at `/`): `/v1/puzzle/standing`; None for another path.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let read: Read = match parts {
        ["", "v1", "puzzle", "standing"] => {
            let p = parameters(query, &[], &["day", "viewer", "limit", "offset"])?;
            let get = |name: &str| p.get(name).map(String::as_str);
            let day = get("day").map(|d| integer(Some(d), "day", 0, U32_MAX)).transpose()?;
            let viewer = get("viewer").map(player_id).transpose()?;
            let limit = get("limit").map_or(Ok(STANDING_LIMIT), |l| integer(Some(l), "limit", 1, LIMIT_MAX))?;
            let offset = get("offset").map_or(Ok(0), |o| integer(Some(o), "offset", 0, 1 << 31))?;
            Box::new(move |db, served, names| {
                let day = day.map_or(at(served.timestamp) / DAY, |d| d as i64);
                standing(
                    db,
                    at(served.number),
                    day,
                    viewer.as_deref(),
                    [limit as i64, offset as i64],
                    names,
                )
            })
        }
        _ => return Ok(None),
    };
    Ok(Some(read))
}

fn at(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

/// The entries of a ranking from `offset`, with their places and names.
fn entries(
    db: &Connection,
    head: i64,
    rows: Vec<(String, i64)>,
    offset: i64,
    names: Option<&Resolver>,
) -> std::result::Result<Vec<String>, Failure> {
    let mut out = Vec::with_capacity(rows.len());
    for (at, (player, score)) in rows.into_iter().enumerate() {
        out.push(
            Obj::new()
                .raw("place", offset + at as i64 + 1)
                .str("player_id", &player)
                .raw("name", display_name(db, head, &player, names)?)
                .raw("score", score)
                .end(),
        );
    }
    Ok(out)
}

/// `GET /v1/puzzle/standing`: the day's ranking at `head`, its deck seed (its context's first start), the viewer's place.
fn standing(
    db: &Connection,
    head: i64,
    day: i64,
    viewer: Option<&str>,
    [limit, offset]: [i64; 2],
    names: Option<&Resolver>,
) -> Answer {
    let bound = (day, head);
    let sql = "SELECT deck_seed FROM trial_games WHERE context = ?1 AND block <= ?2 ORDER BY block, tx, idx LIMIT 1";
    let seed: Option<String> = db
        .prepare_cached(sql)?
        .query_row(params![KIND_PUZZLE + day * 256, head], |r| r.get(0))
        .optional()?;
    let rows = entries(db, head, ranked(db, bound, limit, offset)?, offset, names)?;
    let (count, next) = (players(db, bound)?, offset + rows.len() as i64);
    let me = viewer.map(|v| place(db, bound, v)).transpose()?.flatten();
    Ok(Obj::new()
        .raw("day", day)
        .raw("ends_at", (day + 1) * DAY)
        .opt_str("seed", seed.as_deref())
        .raw("entries", list(&rows))
        .raw("players", count)
        .opt(
            "me",
            me.map(|(score, place)| Obj::new().raw("place", place).raw("score", score).end()),
        )
        .opt(
            "next_offset",
            (rows.len() as i64 == limit && next < count).then_some(next),
        )
        .end())
}
