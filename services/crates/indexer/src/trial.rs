//! Trial (#1229, part 1a; `puzzle-mode.md`, section 8): its seeded games (`TrialStarted`, `TrialOver`) and the prizes
//! claimed (`PuzzlePrizeClaimed`), read by this indexer only, in `trial.sql`. Routes: a game's result
//! (`/v1/trial/games/{id}`) and a player's prizes (`/v1/players/{id}/trial/prizes`). The Puzzle's ranking, its checks
//! against the contract's flags and its bounded past days are `puzzle.rs`'s (part 1b), applied before these.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::{BadRequest, Failure, Read, integer, parameters};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::players::{U32_MAX, player_id};
use crate::store::{Error, Result};

/// The Puzzle's kind of context (`trial/context.cairo`: kind in bits 0 to 8, period 8 to 40, round 40 to 48), its prize.
pub const PUZZLE: i64 = 1;
const PRIZE: u64 = 250;

/// The decoder's rules: a context of a kind `Trial` serves (1 to 3) in 48 bits, a prize of 250 Cobbles.
pub fn decode(event: Indexed, datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    match event {
        Indexed::TrialStarted | Indexed::TrialOver if !(1..=3).contains(&(datum(0) & 0xff)) || datum(0) >> 48 != 0 => {
            Err(format!("context {}, not a kind of 1 to 3 in 48 bits", datum(0)))
        }
        Indexed::PuzzlePrizeClaimed if datum(1) != PRIZE => Err(format!("{} cobbles, not {PRIZE}", datum(1))),
        _ => Ok(()),
    }
}

/// Applies a Trial event (`apply::event`) at block `at` and time `time`: a game's end is its start's player's in its
/// context, once; a period's prize is claimed once.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, at: i64, time: i64) -> Result<()> {
    let (player, game) = (f.padded("player"), f.int("game_id"));
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} of {player} in block {at}: {why}",
            event.name()
        )))
    };
    match event {
        Indexed::TrialStarted => {
            let sql = "INSERT INTO trial_games (block, game_id, player, context, deck_seed, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
            tx.execute(
                sql,
                params![at, game, player, f.int("context"), f.padded("deck_seed"), time],
            )?;
        }
        Indexed::TrialOver => {
            let sql = "SELECT player, context FROM trial_games WHERE game_id = ?1";
            let started = tx
                .query_row(sql, [game], |r| Ok((r.get::<_, String>(0)?, r.get(1)?)))
                .optional()?;
            let sql = "INSERT INTO trial_ends (block, game_id, score, recorded, time) VALUES (?1, ?2, ?3, ?4, ?5)";
            let row = params![at, game, f.int("score"), f.int("recorded"), time];
            if started != Some((player.clone(), f.int("context"))) || tx.execute(sql, row).is_err() {
                return halt(format!(
                    "game {game}: not started by this player in this context, or over already"
                ));
            }
        }
        _ => {
            let sql =
                "INSERT INTO trial_prizes (block, kind, period, player, cobbles, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
            if tx
                .execute(sql, params![at, PUZZLE, f.int("day"), player, f.int("cobbles"), time])
                .is_err()
            {
                return halt(format!("the prize of day {} is claimed already", f.int("day")));
            }
        }
    }
    Ok(())
}

/// The read of `/v1/trial/games/{id}` or `/v1/players/{id}/trial/prizes`; None for another path.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    parameters(query, &[], &[])?;
    Ok(Some(match parts {
        ["", "v1", "trial", "games", id] => {
            let id = integer(Some(id), "game_id", 1, U32_MAX)? as i64;
            Box::new(move |db, served, _| result(db, at(served.number), id))
        }
        ["", "v1", "players", player, "trial", "prizes"] => {
            let player = player_id(player)?;
            Box::new(move |db, served, _| prizes(db, at(served.number), &player))
        }
        _ => return Ok(None),
    }))
}

/// A game at `head`: its player, context, deck seed and start, and its end (null while open); 404 for none.
fn result(db: &Connection, head: i64, game: i64) -> std::result::Result<String, Failure> {
    let sql = "SELECT g.player, g.context, g.deck_seed, g.time, e.score, e.recorded, e.time FROM trial_games g
               LEFT JOIN trial_ends e ON e.game_id = g.game_id AND e.block <= ?2 WHERE g.game_id = ?1 AND g.block <= ?2";
    let row = |r: &rusqlite::Row| {
        let end: Option<i64> = r.get(6)?;
        let end = end.map(|t| -> rusqlite::Result<String> {
            let obj = Obj::new()
                .raw("score", r.get::<_, i64>(4)?)
                .raw("recorded", r.get::<_, i64>(5)? == 1);
            Ok(obj.raw("ended_at", t).end())
        });
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, String>(2)?,
            r.get::<_, i64>(3)?,
            end.transpose()?,
        ))
    };
    let found = db.prepare_cached(sql)?.query_row(params![game, head], row).optional()?;
    let (player, context, seed, start, end) = found.ok_or(Failure::NotFound("game not found"))?;
    let obj = Obj::new()
        .raw("game_id", game)
        .str("player_id", &player)
        .raw("kind", context & 0xff);
    let obj = obj
        .raw("period", (context >> 8) & 0xffff_ffff)
        .raw("round", context >> 40)
        .str("deck_seed", &seed);
    Ok(obj.raw("started_at", start).opt("end", end).end())
}

/// The prizes the player claimed at `head`, the newest first.
fn prizes(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let sql = "SELECT kind, period, cobbles, block, time FROM trial_prizes WHERE player = ?1 AND block <= ?2
               ORDER BY block DESC, period DESC";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map(params![player, head], |r| {
        let [kind, period, cobbles, block, time]: [i64; 5] = [r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?];
        let obj = Obj::new()
            .raw("kind", kind)
            .raw("period", period)
            .raw("cobbles", cobbles);
        Ok(obj.raw("block", block).raw("time", time).end())
    })?;
    let rows = rows.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Obj::new().str("player_id", player).raw("prizes", list(rows)).end())
}
