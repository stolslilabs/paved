//! Trial and the Puzzle (#1229, part 1; `puzzle-mode.md`, section 8): `Trial`'s events, read by this indexer only, in
//! `puzzle.sql`. A day's ranking is each player's last best record, by score, then the earlier time, then the completion
//! order (`comparePuzzle`). Each record is checked as it is applied (its order after the last, its `best` and `leader`
//! those of the ranking) and each claim is by the ranking's first of an ended day: the indexer's winners are those the
//! contract's claims accept, or it halts. Routes: the standing, a game's result, a player's prizes.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Params, Transaction, named_params, params, types::FromSql};

use crate::api::{BadRequest, Failure, LIMIT_MAX, Read, integer, parameters};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{U32_MAX, display_name, player_id};
use crate::store::{Error, Result};

/// A Puzzle day (`PUZZLE_DAY_S`), its prize, the places a standing (`PUZZLE_STANDING_LIMIT`) and a prize list.
pub const DAY: i64 = 86_400;
const PRIZE: u64 = 250;
const STANDING: u64 = 50;
const PRIZE_TOP: i64 = 10;

/// Every player's last best record of `:day` up to block `:head` and order `:ord`.
const BESTS: &str = "WITH b AS (SELECT player, score, time, ord FROM puzzle_records r WHERE day = :day AND best = 1
    AND block <= :head AND ord <= :ord AND NOT EXISTS (SELECT 1 FROM puzzle_records n WHERE n.day = :day
    AND n.player = r.player AND n.best = 1 AND n.block <= :head AND n.ord <= :ord AND n.ord > r.ord)) ";

type Answer = std::result::Result<String, Failure>;
/// A ranking's bound: the day, the last block and the last completion order counted.
type Bound = (i64, i64, i64);

fn one<T: FromSql>(db: &Connection, sql: &str, p: impl Params) -> rusqlite::Result<Option<T>> {
    db.prepare_cached(sql)?.query_row(p, |r| r.get(0)).optional()
}

/// The day's bests in their order from `offset`: the player and the score.
fn ranked(db: &Connection, (day, head, ord): Bound, limit: i64, offset: i64) -> rusqlite::Result<Vec<(String, i64)>> {
    let sql = format!("{BESTS} SELECT player, score FROM b ORDER BY score DESC, time, ord LIMIT :l OFFSET :o");
    let p = named_params! {":day": day, ":head": head, ":ord": ord, ":l": limit, ":o": offset};
    db.prepare_cached(&sql)?
        .query_map(p, |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect()
}

fn players(db: &Connection, (day, head, ord): Bound) -> rusqlite::Result<i64> {
    let p = named_params! {":day": day, ":head": head, ":ord": ord};
    Ok(one(db, &format!("{BESTS} SELECT count(*) FROM b"), p)?.unwrap_or(0))
}

/// `player`'s best and place (`puzzlePlaceAmong`: one more than the bests ranked above it).
fn place(db: &Connection, (day, head, ord): Bound, player: &str) -> rusqlite::Result<Option<(i64, i64)>> {
    let sql = format!(
        "{BESTS} SELECT m.score, 1 + (SELECT count(*) FROM b o WHERE o.score > m.score OR (o.score = m.score
        AND (o.time, o.ord) < (m.time, m.ord))) FROM b m WHERE m.player = :p"
    );
    let p = named_params! {":day": day, ":head": head, ":ord": ord, ":p": player};
    db.prepare_cached(&sql)?
        .query_row(p, |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()
}

/// The decoder's rules: a context of a kind 1 to 3 in 48 bits, a record's order, a prize of 250 Cobbles.
pub fn decode(event: Indexed, datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    match event {
        Indexed::TrialStarted | Indexed::TrialOver if !(1..=3).contains(&(datum(0) & 0xff)) || datum(0) >> 48 != 0 => {
            Err(format!("context {}, not a kind of 1 to 3 in 48 bits", datum(0)))
        }
        Indexed::PuzzleRecorded if datum(3) == 0 => Err("order 0".into()),
        Indexed::PuzzlePrizeClaimed if datum(1) != PRIZE => Err(format!("{} cobbles, not {PRIZE}", datum(1))),
        _ => Ok(()),
    }
}

/// Applies a Trial event (`apply::event`) at block `at` and time `time`. A Joust's or a Tournament's end is a later part's.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, at: i64, time: i64) -> Result<()> {
    let (player, game, score) = (f.padded("player"), f.int("game_id"), f.int("score"));
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} of {player} in block {at}: {why}",
            event.name()
        )))
    };
    let (end, insert) = ((f.int("day") + 1) * DAY, |sql: &str, p: &[&dyn rusqlite::ToSql]| {
        tx.execute(sql, p)
    });
    match event {
        Indexed::TrialStarted => {
            let sql = "INSERT OR IGNORE INTO trial_seeds (block, context, deck_seed) VALUES (?1, ?2, ?3)";
            insert(sql, params![at, f.int("context"), f.padded("deck_seed")])?;
        }
        Indexed::TrialOver if f.int("context") & 0xff == 1 => {
            let recorded = f.int("recorded");
            let ranked: Option<i64> = one(tx, "SELECT score FROM puzzle_records WHERE game_id = ?1", [game])?;
            if ranked != (recorded == 1).then_some(score) {
                return halt(format!(
                    "recorded {recorded}, score {score}; the Puzzle recorded {ranked:?}"
                ));
            }
            let sql = "INSERT INTO trial_ends (block, game_id, player, context, score, recorded) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
            insert(sql, params![at, game, player, f.int("context"), score, recorded])?;
        }
        Indexed::PuzzleRecorded => {
            let (day, ord) = (f.int("day"), f.int("order"));
            let last = one(tx, "SELECT coalesce(max(ord), 0) FROM puzzle_records", [])?.unwrap_or(0);
            let bound = (day, at, i64::MAX);
            let best = place(tx, bound, &player)?.is_none_or(|(mine, _)| score > mine);
            let leader = ranked(tx, bound, 1, 0)?.first().is_none_or(|(_, first)| score > *first);
            let flags = (f.int("best") == 1, f.int("leader") == 1);
            if ord <= last || flags != (best, leader) {
                return halt(format!(
                    "order {ord} after {last}, flags {flags:?}; the ranking gives {:?}",
                    (best, leader)
                ));
            }
            let sql = "INSERT INTO puzzle_records (block, ord, day, player, game_id, score, time, best, leader)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)";
            insert(
                sql,
                params![at, ord, day, player, game, score, f.int("time"), best, leader],
            )?;
        }
        Indexed::PuzzlePrizeClaimed => {
            let first = ranked(tx, (f.int("day"), at, i64::MAX), 1, 0)?
                .into_iter()
                .next()
                .map(|(p, _)| p);
            let sql = "INSERT INTO puzzle_claims (block, day, player) VALUES (?1, ?2, ?3)";
            if first.as_ref() != Some(&player) || time < end || insert(sql, params![at, f.int("day"), player]).is_err()
            {
                return halt(format!(
                    "at {time}, the day's first {first:?}, its end {end}, or claimed already"
                ));
            }
        }
        _ => {}
    }
    Ok(())
}

/// Keeps the final ranking only of the days before `day` (all their records are final): each player's best record, the
/// seed and the claim; the games' ends and the other records go, and with them those games' results.
pub fn prune(db: &Connection, day: i64) -> rusqlite::Result<()> {
    db.execute("DELETE FROM trial_ends WHERE context >> 8 < ?1", [day])?;
    let sql = "DELETE FROM puzzle_records AS r WHERE day < ?1 AND (best = 0 OR EXISTS (SELECT 1 FROM puzzle_records n
               WHERE n.day = r.day AND n.player = r.player AND n.best = 1 AND n.ord > r.ord))";
    db.execute(sql, [day]).map(drop)
}

/// The read of `/v1/puzzle/standing`, `/v1/puzzle/games/{id}` or `/v1/players/{id}/puzzle/prizes`; None for another.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    Ok(Some(match parts {
        ["", "v1", "puzzle", "standing"] => {
            let p = parameters(query, &[], &["day", "viewer", "limit", "offset"])?;
            let get = |name: &str| p.get(name).map(String::as_str);
            let day = get("day").map(|d| integer(Some(d), "day", 0, U32_MAX)).transpose()?;
            let viewer = get("viewer").map(player_id).transpose()?;
            let limit = get("limit").map_or(Ok(STANDING), |l| integer(Some(l), "limit", 1, LIMIT_MAX))? as i64;
            let offset = get("offset").map_or(Ok(0), |o| integer(Some(o), "offset", 0, 1 << 31))? as i64;
            Box::new(move |db, served, names| {
                let day = day.map_or(at(served.timestamp) / DAY, |d| d as i64);
                standing(
                    db,
                    (day, at(served.number), i64::MAX),
                    viewer.as_deref(),
                    [limit, offset],
                    names,
                )
            })
        }
        ["", "v1", "puzzle", "games", id] => {
            let id = integer(Some(id), "game_id", 1, U32_MAX)? as i64;
            parameters(query, &[], &[])?;
            Box::new(move |db, served, _| result(db, at(served.number), id))
        }
        ["", "v1", "players", player, "puzzle", "prizes"] => {
            let player = player_id(player)?;
            parameters(query, &[], &[])?;
            Box::new(move |db, served, names| prizes(db, [at(served.number), at(served.timestamp)], &player, names))
        }
        _ => return Ok(None),
    }))
}

/// A ranking's entries from `offset`, with their places and names.
fn entries(db: &Connection, head: i64, rows: Vec<(String, i64)>, offset: i64, names: Option<&Resolver>) -> Answer {
    let mut out = Vec::new();
    for (at, (player, score)) in rows.into_iter().enumerate() {
        let name = display_name(db, head, &player, names)?;
        let place = offset + at as i64 + 1;
        out.push(
            Obj::new()
                .raw("place", place)
                .str("player_id", &player)
                .raw("name", name)
                .raw("score", score)
                .end(),
        );
    }
    Ok(list(out))
}

/// The day's ranking, its deck seed (its context's first start) and the viewer's place.
fn standing(
    db: &Connection,
    bound: Bound,
    viewer: Option<&str>,
    [limit, offset]: [i64; 2],
    names: Option<&Resolver>,
) -> Answer {
    let (day, head, _) = bound;
    let sql = "SELECT deck_seed FROM trial_seeds WHERE context = ?1 AND block <= ?2";
    let seed: Option<String> = one(db, sql, params![1 + day * 256, head])?;
    let rows = ranked(db, bound, limit, offset)?;
    let (count, next, full) = (
        players(db, bound)?,
        offset + rows.len() as i64,
        rows.len() as i64 == limit,
    );
    let me = viewer.map(|v| place(db, bound, v)).transpose()?.flatten();
    let me = me.map(|(score, place)| Obj::new().raw("place", place).raw("score", score).end());
    let obj = Obj::new()
        .raw("day", day)
        .raw("ends_at", (day + 1) * DAY)
        .opt_str("seed", seed.as_deref());
    let obj = obj
        .raw("entries", entries(db, head, rows, offset, names)?)
        .raw("players", count)
        .opt("me", me);
    Ok(obj.opt("next_offset", (full && next < count).then_some(next)).end())
}

/// A finished Puzzle game's effect on its player's day: before and after it (a late game: its day's ranking); 404 for
/// any other game, or one of a day ended below the final block (`prune`).
fn result(db: &Connection, head: i64, game: i64) -> Answer {
    let sql =
        "SELECT e.player, e.context >> 8, e.score, r.ord FROM trial_ends e LEFT JOIN puzzle_records r USING (game_id)
               WHERE e.game_id = ?1 AND e.block <= ?2";
    let row = |r: &rusqlite::Row| {
        Ok((
            r.get::<_, String>(0)?,
            r.get(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, Option<i64>>(3)?,
        ))
    };
    let found = db.prepare_cached(sql)?.query_row(params![game, head], row).optional()?;
    let (player, day, score, ord) = found.ok_or(Failure::NotFound("game not found"))?;
    let (before, after) = (
        (day, head, ord.map_or(i64::MAX, |o| o - 1)),
        (day, head, ord.unwrap_or(i64::MAX)),
    );
    let (was, is) = (place(db, before, &player)?, place(db, after, &player)?);
    let obj = Obj::new()
        .raw("game_id", game)
        .str("player_id", &player)
        .raw("day", day)
        .raw("score", score);
    let obj = obj
        .opt("best_before", was.map(|p| p.0))
        .opt("best_after", is.map(|p| p.0));
    let obj = obj
        .opt("place_before", was.map(|p| p.1))
        .opt("place_after", is.map(|p| p.1));
    Ok(obj.raw("players", players(db, after)?).raw("late", ord.is_none()).end())
}

/// The days ended at the served time that the player led at some point and leads at their end, the newest first.
fn prizes(db: &Connection, [head, now]: [i64; 2], player: &str, names: Option<&Resolver>) -> Answer {
    let sql = "SELECT DISTINCT day FROM puzzle_records WHERE player = ?1 AND leader = 1 AND block <= ?2 AND day < ?3
               ORDER BY day DESC";
    let mut statement = db.prepare_cached(sql)?;
    let days = statement.query_map(params![player, head, now / DAY], |r| r.get::<_, i64>(0))?;
    let mut out = Vec::new();
    for day in days {
        let bound = (day?, head, i64::MAX);
        let top = ranked(db, bound, PRIZE_TOP, 0)?;
        let Some((_, score)) = top.first().filter(|(first, _)| first == player).cloned() else {
            continue;
        };
        let claimed = one::<i64>(
            db,
            "SELECT 1 FROM puzzle_claims WHERE day = ?1 AND block <= ?2",
            [bound.0, head],
        )?;
        let obj = Obj::new()
            .raw("day", bound.0)
            .raw("score", score)
            .raw("players", players(db, bound)?);
        out.push(
            obj.raw("top", entries(db, head, top, 0, names)?)
                .raw("claimed", claimed.is_some())
                .end(),
        );
    }
    Ok(Obj::new().str("player_id", player).raw("prizes", list(out)).end())
}
