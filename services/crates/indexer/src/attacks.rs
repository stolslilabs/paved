//! The attack v2 (#1228, part 4; `docs/architecture/pvp-attacks.md`): `Arena`'s moves (`AttackPlayed`, the replay's
//! source, read by this indexer only) and the game of an attack's end, in `attacks.sql`'s tables beside `pvp_attacks`
//! (the opening and the end, `apply.rs`, as the TypeScript store keeps them). The routes: `/v1/players/{id}/attack`
//! (`Arena.attack` at the served block) and `/v1/players/{id}/attacks/{n}/moves` (the replay).

use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::Failure;
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::store::Result;

/// NPC villages are the addresses 1 to `MAX_NPC` (`systems/matchmaker.cairo`).
pub const MAX_NPC: u64 = 255;

/// Whether `address` (a padded felt) is an NPC village's.
pub(crate) fn npc(address: &str) -> bool {
    u64::from_str_radix(address.trim_start_matches("0x"), 16).is_ok_and(|a| (1..=MAX_NPC).contains(&a))
}

/// The moves of attack `id` of `attacker` stored up to `head`: their count and the last one's score (0 before any).
fn played(db: &Connection, attacker: &str, id: i64, head: i64) -> rusqlite::Result<(i64, i64)> {
    let sql =
        "SELECT count(*), coalesce((SELECT score FROM attack_moves WHERE attacker = ?1 AND id = ?2 AND block <= ?3
                 ORDER BY move DESC LIMIT 1), 0)
               FROM attack_moves WHERE attacker = ?1 AND id = ?2 AND block <= ?3";
    db.prepare_cached(sql)?
        .query_row(params![attacker, id, head], |r| Ok((r.get(0)?, r.get(1)?)))
}

/// Applies `AttackPlayed` (`apply::event`): one move per index of an attack (the table's unique index).
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let (attacker, id, index) = (f.padded("attacker"), f.int("id"), f.int("index"));
    let [plan, discard, orientation, x, y, score] =
        ["plan", "discard", "orientation", "x", "y", "score"].map(|n| f.int(n));
    tx.prepare_cached(
        "INSERT INTO attack_moves (block, tx, idx, attacker, id, move, plan, discard, orientation, x, y, score, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
    )?
    .execute(params![
        at,
        t,
        i,
        attacker,
        id,
        index,
        plan,
        discard,
        orientation,
        x,
        y,
        score,
        time
    ])?;
    Ok(())
}

/// The end of an attack (`AttackFinished`, after `apply.rs` ended its `pvp_attacks` row): keeps its game.
pub(crate) fn finished(tx: &Transaction<'_>, f: &Fields, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let (attacker, id) = (f.padded("attacker"), f.int("id"));
    tx.prepare_cached(
        "INSERT INTO attack_ends (block, tx, idx, attacker, id, game_id, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    )?
    .execute(params![at, t, i, attacker, id, f.int("game_id"), time])?;
    Ok(())
}

/// The game of attack `id` once ended at `head`.
fn game(db: &Connection, attacker: &str, id: i64, head: i64) -> rusqlite::Result<Option<i64>> {
    let sql = "SELECT game_id FROM attack_ends WHERE attacker = ?1 AND id = ?2 AND block <= ?3";
    db.prepare_cached(sql)?
        .query_row(params![attacker, id, head], |r| r.get(0))
        .optional()
}

/// `GET /v1/players/{id}/attack`: the player's last attack at the served block, as `Arena.attack` gives it (null before
/// any). Open: its moves so far and their running score, no stars, its game null (no event carries it before the end).
pub(crate) fn answer(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let sql = "SELECT defender, id, status, npc, target, tiles, opened_time, coalesce(score, 0), coalesce(stars, 0),
                 coalesce(finished_block <= ?2, 0)
               FROM pvp_attacks WHERE attacker = ?1 AND opened_block <= ?2 ORDER BY id DESC LIMIT 1";
    let row = db
        .prepare_cached(sql)?
        .query_row(params![player, head], |r| {
            let n = |at| r.get::<_, i64>(at);
            let numbers = [n(1)?, n(2)?, n(3)?, n(4)?, n(5)?, n(6)?, n(7)?, n(8)?, n(9)?];
            Ok((r.get::<_, String>(0)?, numbers))
        })
        .optional()?;
    let Some((defender, [id, status, npc, target, tiles, opened, score, stars, ended])) = row else {
        return Ok(Obj::new().str("player_id", player).raw("attack", "null").end());
    };
    let (count, last) = played(db, player, id, head)?;
    let skipped = status == 4;
    // A skipped attack's row says no NPC (`AttackSkipped` has no such field); `Arena` keeps the defender's kind.
    let npc = npc == 1 || (skipped && self::npc(&defender));
    let (status, score, stars, game) = if ended == 1 {
        (status, score, stars, game(db, player, id, head)?)
    } else if skipped {
        (4, 0, 0, Some(0))
    } else {
        (1, last, 0, None)
    };
    let attack = Obj::new()
        .raw("id", id)
        .raw("status", status)
        .str("defender", &defender)
        .raw("npc", npc)
        .raw("target", target)
        .opt("game", game)
        .raw("size", tiles)
        .raw("played", count)
        .raw("started_at", opened)
        .raw("score", score)
        .raw("stars", stars)
        .end();
    Ok(Obj::new().str("player_id", player).raw("attack", attack).end())
}

/// `GET /v1/players/{id}/attacks/{n}/moves`: the moves of the player's attack `n` at the served block, in order, with
/// its defender and its game (null while open); 404 for an attack unknown there or skipped.
pub(crate) fn moves(db: &Connection, head: i64, player: &str, id: u64) -> std::result::Result<String, Failure> {
    let id = id as i64;
    let sql = "SELECT defender FROM pvp_attacks WHERE attacker = ?1 AND id = ?2 AND opened_block <= ?3 AND status != 4";
    let defender: Option<String> = db
        .prepare_cached(sql)?
        .query_row(params![player, id, head], |r| r.get(0))
        .optional()?;
    let defender = defender.ok_or(Failure::NotFound("attack not found"))?;
    let sql = "SELECT move, plan, discard, orientation, x, y, score, block, time FROM attack_moves
               WHERE attacker = ?1 AND id = ?2 AND block <= ?3 ORDER BY move";
    let moves = db
        .prepare_cached(sql)?
        .query_map(params![player, id, head], |r| {
            let n = |at| r.get::<_, i64>(at);
            let ([index, plan, discard, orientation], [x, y, score, block, time]) =
                ([n(0)?, n(1)?, n(2)?, n(3)?], [n(4)?, n(5)?, n(6)?, n(7)?, n(8)?]);
            let discard = discard == 1;
            Ok(format!(
                r#"{{"index":{index},"plan":{plan},"discard":{discard},"orientation":{orientation},"x":{x},"y":{y},"score":{score},"block":{block},"time":{time}}}"#
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Obj::new()
        .str("attacker", player)
        .raw("id", id)
        .str("defender", &defender)
        .opt("game", game(db, player, id, head)?)
        .raw("moves", list(moves))
        .end())
}
