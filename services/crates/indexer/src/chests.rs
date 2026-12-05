//! The chests (#1228, part 2): Account's chest component (`contracts/src/components/chest.cairo`) grants a chest after a
//! game over (`ChestGranted`, or `ChestDropped` past the day's PvP cap or a full queue), opens the oldest pending one
//! (`ChestOpened`: its plans, and Cobbles credited with no ledger event) and takes one of its plans into the inventory
//! (`ChestClaimed`). Only this indexer reads them (`RUST_ONLY`); their tables are `chests.sql`'s. The constants are
//! `contracts/src/chests/rules.cairo`'s, checked against `contracts/fixtures/chests.json` by the tests.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, named_params, params};

use crate::api::Failure;
use crate::estate::COUNT_MAX;
use crate::fields::Fields;
use crate::store::{Error, Result};

/// The PvP chests granted in a chain day at most, the pending chests at most, a chest's Cobbles when they drop, the top
/// league and the base plans (1 to 19).
pub const PVP_PER_DAY: i64 = 3;
pub const MAX_PENDING: i64 = 8;
pub const COBBLES: u64 = 10;
pub const TOP_LEAGUE: u64 = 22;
pub const BASE_PLANS: u64 = 19;
const DAY: i64 = 86_400;

/// The plans of an opened chest of `rank`, a byte each from the low one.
fn plans_of(plans: i64, rank: i64) -> Vec<i64> {
    (0..rank).map(|k| (plans >> (8 * k)) & 0xff).collect()
}

/// The decoder's rules (`decode::rules`): a rank of 1 to 3, an origin of 0 (PvP) or 1 (Story), each event's fields (an
/// opened chest shows `rank` base plans and holds 0 or 10 Cobbles).
pub fn decode(event: Indexed, v: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let rank = v(0);
    let shown = |k: u64| (v(2) >> (8 * k)) & 0xff;
    let refused = match event {
        Indexed::ChestClaimed => !(1..=BASE_PLANS).contains(&v(0)) || !(1..=COUNT_MAX as u64).contains(&v(1)),
        _ if !(1..=3).contains(&rank) || v(1 + usize::from(event == Indexed::ChestGranted)) > 1 => true,
        Indexed::ChestGranted => v(1) > TOP_LEAGUE || v(3) >= MAX_PENDING as u64,
        Indexed::ChestDropped => !matches!((v(1), v(2)), (0, 1) | (_, 2)),
        _ => (v(3) != 0 && v(3) != COBBLES) || (0..4).any(|k| (k < rank) != (shown(k) != 0) || shown(k) > BASE_PLANS),
    };
    let fields: Vec<String> = (0..4).map(|k| v(k).to_string()).collect();
    (!refused)
        .then_some(())
        .ok_or_else(|| format!("fields {}, not the rules'", fields.join(" ")))
}

/// The player's Cobbles at `head`: the last balance of its ledger (claims, packs, skins, spends), 0 before any, and the
/// Cobbles of the chests opened after it.
pub(crate) fn balance(db: &Connection, player: &str, head: i64) -> rusqlite::Result<i64> {
    let sql = "WITH last AS (SELECT block, tx, idx, balance FROM (
         SELECT block, tx, idx, balance FROM cobble_claims WHERE player_id = :p AND block <= :h
         UNION ALL SELECT block, tx, idx, balance FROM pack_purchases WHERE player_id = :p AND block <= :h
         UNION ALL SELECT block, tx, idx, balance FROM skin_purchases WHERE player_id = :p AND block <= :h
         UNION ALL SELECT block, tx, idx, balance FROM cobble_spends WHERE player_id = :p AND block <= :h
       ) ORDER BY block DESC, tx DESC, idx DESC LIMIT 1)
       SELECT coalesce((SELECT balance FROM last), 0) + (SELECT coalesce(sum(cobbles), 0) FROM chests c
         WHERE player_id = :p AND cobbles > 0 AND opened_block <= :h AND NOT EXISTS (SELECT 1 FROM last
           WHERE (last.block, last.tx, last.idx) > (c.opened_block, c.opened_tx, c.opened_idx)))";
    db.prepare_cached(sql)?
        .query_row(named_params! {":p": player, ":h": head}, |r| r.get(0))
}

/// Applies a chest event (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let (id, day) = (f.padded("player_id"), time.div_euclid(DAY));
    let (rank, origin) = (f.int("rank"), f.int("origin"));
    let halt = |why: String| {
        let what = format!("{} of {id} in block {at} (transaction {t}, event {i})", event.name());
        Err(Error::Halt(format!("{what}: {why}")))
    };
    let run = |sql: &str, values: &[&dyn rusqlite::ToSql]| -> Result<()> {
        tx.prepare_cached(sql)?.execute(values)?;
        Ok(())
    };
    // The pending chests, the PvP chests of the day; a chest (position, rank, origin, plans), open or pending.
    let sql = "SELECT count(*) FILTER (WHERE opened_block IS NULL), count(*) FILTER (WHERE origin = 0 AND day = ?2)
               FROM chests WHERE player_id = ?1";
    let (pending, today): (i64, i64) = tx.query_row(sql, params![id, day], |r| Ok((r.get(0)?, r.get(1)?)))?;
    let chest = |state: &str| -> Result<Option<[i64; 6]>> {
        let sql = format!(
            "SELECT block, tx, idx, rank, origin, coalesce(plans, 0) FROM chests WHERE player_id = ?1 AND {state}
             ORDER BY block, tx, idx LIMIT 1"
        );
        let row = |r: &rusqlite::Row<'_>| Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?]);
        Ok(tx.prepare_cached(&sql)?.query_row([&id], row).optional()?)
    };
    let open = chest("opened_block IS NOT NULL AND claimed_block IS NULL")?;
    match event {
        Indexed::ChestGranted if f.int("index") != pending => halt(format!("{pending} chests are pending")),
        Indexed::ChestGranted if origin == 0 && today >= PVP_PER_DAY => halt(format!("{today} PvP chests today")),
        Indexed::ChestGranted => run(
            "INSERT INTO chests (block, tx, idx, player_id, rank, league, origin, day, time)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![at, t, i, id, rank, f.int("league"), origin, day, time],
        ),
        Indexed::ChestDropped => {
            let reason = f.int("reason");
            if (reason == 1) != (origin == 0 && today >= PVP_PER_DAY) || (reason == 2 && pending < MAX_PENDING) {
                return halt(format!("reason {reason}, {today} PvP today, {pending} pending"));
            }
            run(
                "INSERT INTO chest_drops (block, tx, idx, player_id, rank, origin, reason, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![at, t, i, id, rank, origin, reason, time],
            )
        }
        Indexed::ChestOpened if open.is_some() => halt("a chest is open already".into()),
        Indexed::ChestOpened => match chest("opened_block IS NULL")? {
            Some([b, ct, ci, r, o, _]) if (r, o) == (rank, origin) => run(
                "UPDATE chests SET opened_block = ?4, opened_tx = ?5, opened_idx = ?6, plans = ?7, cobbles = ?8,
                   opened_time = ?9 WHERE block = ?1 AND tx = ?2 AND idx = ?3",
                params![b, ct, ci, at, t, i, f.int("plans"), f.int("cobbles"), time],
            ),
            oldest => halt(format!("the oldest pending chest: {oldest:?}")),
        },
        _ => {
            let (plan, copies) = (f.int("plan"), f.int("copies"));
            let Some([b, ct, ci, ..]) = open.filter(|c| plans_of(c[5], c[3]).contains(&plan)) else {
                return halt(format!("plan {plan}, not one of an open chest"));
            };
            let sql =
                "SELECT min(coalesce(sum(copies), 0) + 1, ?3) FROM inventory_adds WHERE player_id = ?1 AND plan = ?2";
            let expected: i64 = tx.query_row(sql, params![id, plan, COUNT_MAX], |r| r.get(0))?;
            if copies != expected {
                return halt(format!("{copies} copies, the inventory gives {expected}"));
            }
            run(
                "UPDATE chests SET claimed_block = ?4, claimed_tx = ?5, claimed_idx = ?6, plan = ?7, claimed_time = ?8
                 WHERE block = ?1 AND tx = ?2 AND idx = ?3",
                params![b, ct, ci, at, t, i, plan, time],
            )?;
            run(
                "INSERT INTO inventory_adds (block, tx, idx, plan, player_id, copies, origin, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, 1, 'chest', ?6)",
                params![at, t, i, plan, id, time],
            )
        }
    }
}

/// `GET /v1/players/{id}/chests`: `Account.chests` at the served block (the PvP chests granted on its day, the chests
/// opened, the pending queue oldest first, the open chest or null) and the count of chests dropped.
pub(crate) fn answer(db: &Connection, head: i64, player: &str, now: i64) -> std::result::Result<String, Failure> {
    // Written by SQLite's JSON functions, whose objects keep their keys' order (the wire type's).
    let sql = "WITH c AS (SELECT *, opened_block <= ?2 AS open, claimed_block <= ?2 AS claimed FROM chests
                 WHERE player_id = ?1 AND block <= ?2)
      SELECT json_object('player_id', ?1, 'today', (SELECT count(*) FROM c WHERE origin = 0 AND day = ?3),
        'opened', (SELECT count(*) FROM c WHERE open),
        'pending', json((SELECT json_group_array(json_object('rank', rank, 'league', league, 'origin', origin,
          'block', block, 'time', time)) FROM (SELECT * FROM c WHERE open IS NOT 1 ORDER BY block, tx, idx))),
        'open', json((SELECT json_object('rank', rank, 'origin', origin, 'plans', json('[' || (plans & 255)
          || iif(rank > 1, ',' || (plans >> 8 & 255), '') || iif(rank > 2, ',' || (plans >> 16 & 255), '') || ']'),
          'cobbles', cobbles, 'block', opened_block, 'time', opened_time) FROM c WHERE open AND claimed IS NOT 1)),
        'dropped', (SELECT count(*) FROM chest_drops WHERE player_id = ?1 AND block <= ?2))";
    Ok(db
        .prepare_cached(sql)?
        .query_row(params![player, head, now.div_euclid(DAY)], |r| r.get(0))?)
}
