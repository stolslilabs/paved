//! The chests (#1228, part 2): Account's chest component (`contracts/src/components/chest.cairo`) grants a chest after a
//! game over (`ChestGranted`, or `ChestDropped` past the day's PvP cap or a full queue), opens the oldest pending one
//! (`ChestOpened`: its plans and the Cobbles it credits with no ledger event of its own) and takes one of its plans into
//! the inventory (`ChestClaimed`). Only this indexer reads them (`RUST_ONLY`); their table is `chests.sql`'s. The rules are
//! `contracts/src/chests/rules.cairo`'s constants, checked against `contracts/fixtures/chests.json` by the tests.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::Failure;
use crate::estate::COUNT_MAX;
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::store::{Error, Result};

/// The PvP chests a player can be granted in a chain day, the pending chests it can hold, the Cobbles a chest holds when
/// they drop, the top league and the base plans (1 to 19).
pub const PVP_PER_DAY: i64 = 3;
pub const MAX_PENDING: i64 = 8;
pub const COBBLES: u64 = 10;
pub const TOP_LEAGUE: u64 = 22;
pub const BASE_PLANS: u64 = 19;
const DAY: i64 = 86_400;
/// Where a chest came from: an attack (under the daily cap) or a Story level.
const PVP: i64 = 0;

/// The plans of an opened chest of `rank`, a byte each from the low one.
fn plans_of(plans: i64, rank: i64) -> Vec<i64> {
    (0..rank).map(|k| (plans >> (8 * k)) & 0xff).collect()
}

/// The decoder's rules (`decode::rules`): a rank of 1 to 3, an origin of 0 or 1, and per event its own fields.
pub fn decode(event: Indexed, value: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let rank = value(0);
    if event != Indexed::ChestClaimed && !(1..=3).contains(&rank) {
        return Err(format!("rank {rank}, expected 1 to 3"));
    }
    let bad = |what: &str, v: u64| Err(format!("{what} {v}, not one"));
    match event {
        Indexed::ChestGranted if value(1) > TOP_LEAGUE => bad("league", value(1)),
        Indexed::ChestGranted if value(2) > 1 => bad("origin", value(2)),
        Indexed::ChestGranted if value(3) >= MAX_PENDING as u64 => bad("index", value(3)),
        Indexed::ChestDropped if value(1) > 1 => bad("origin", value(1)),
        Indexed::ChestDropped if !matches!((value(1), value(2)), (0, 1) | (_, 2)) => {
            Err(format!("reason {} for origin {}", value(2), value(1)))
        }
        Indexed::ChestOpened if value(1) > 1 => bad("origin", value(1)),
        Indexed::ChestOpened if value(3) != 0 && value(3) != COBBLES => bad("cobbles", value(3)),
        Indexed::ChestOpened => {
            let plans = value(2);
            let shown = |k: u64| (plans >> (8 * k)) & 0xff;
            match (0..4).all(|k| {
                if k < rank {
                    (1..=BASE_PLANS).contains(&shown(k))
                } else {
                    shown(k) == 0
                }
            }) {
                true => Ok(()),
                false => Err(format!("plans {plans:#x}, not {rank} base plans")),
            }
        }
        Indexed::ChestClaimed if !(1..=BASE_PLANS).contains(&value(0)) => bad("plan", value(0)),
        Indexed::ChestClaimed if !(1..=COUNT_MAX as u64).contains(&value(1)) => bad("copies", value(1)),
        _ => Ok(()),
    }
}

/// The copies of `plan` the player holds, as the inventory's counter (stopped at `COUNT_MAX`).
fn held(db: &Connection, player: &str, plan: i64, head: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT min(coalesce(sum(copies), 0), ?4) FROM inventory_adds WHERE player_id = ?1 AND plan = ?2
                 AND block <= ?3";
    db.prepare_cached(sql)?
        .query_row(params![player, plan, head, COUNT_MAX], |r| r.get(0))
}

/// The player's Cobbles at `head`: the last row of its ledger (claims, packs, skins, spends), 0 before any, and the
/// Cobbles of the chests opened after it (credited by Account with no balance of their own).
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
        .query_row(rusqlite::named_params! {":p": player, ":h": head}, |r| r.get(0))
}

/// Applies a chest event (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let id = f.padded("player_id");
    let what = format!("{} of {id} in block {at} (transaction {t}, event {i})", event.name());
    let halt = |why: String| Err(Error::Halt(format!("{what}: {why}")));
    let day = time.div_euclid(DAY);
    let (pending, today): (i64, i64) = tx
        .prepare_cached(
            "SELECT count(*) FILTER (WHERE opened_block IS NULL), count(*) FILTER (WHERE origin = 0 AND day = ?2)
             FROM chests WHERE player_id = ?1",
        )?
        .query_row(params![id, day], |r| Ok((r.get(0)?, r.get(1)?)))?;
    // The open chest (opened, not claimed), else the oldest pending one: its position, rank, origin and plans.
    let chest = |open: bool| -> Result<Option<[i64; 6]>> {
        let state = if open {
            "opened_block IS NOT NULL AND claimed_block IS NULL"
        } else {
            "opened_block IS NULL"
        };
        let sql = format!(
            "SELECT block, tx, idx, rank, origin, coalesce(plans, 0) FROM chests WHERE player_id = ?1 AND {state}
             ORDER BY block, tx, idx LIMIT 1"
        );
        let row = tx.prepare_cached(&sql)?.query_row([&id], |r| {
            Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?])
        });
        Ok(row.optional()?)
    };
    let (rank, origin) = (f.int("rank"), f.int("origin"));
    match event {
        Indexed::ChestGranted => {
            let index = f.int("index");
            if index != pending {
                return halt(format!("index {index}, {pending} chests are pending"));
            }
            if origin == PVP && today >= PVP_PER_DAY {
                return halt(format!("{today} PvP chests are granted already that day"));
            }
            tx.prepare_cached(
                "INSERT INTO chests (block, tx, idx, player_id, rank, league, origin, day, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )?
            .execute(params![at, t, i, id, rank, f.int("league"), origin, day, time])?;
        }
        Indexed::ChestDropped => {
            let reason = f.int("reason");
            let capped = origin == PVP && today >= PVP_PER_DAY;
            if (reason == 1) != capped || (reason == 2 && pending < MAX_PENDING) {
                return halt(format!(
                    "reason {reason}, with {today} PvP chests that day and {pending} pending"
                ));
            }
            tx.prepare_cached(
                "INSERT INTO chest_drops (block, tx, idx, player_id, rank, origin, reason, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            )?
            .execute(params![at, t, i, id, rank, origin, reason, time])?;
        }
        Indexed::ChestOpened => {
            if chest(true)?.is_some() {
                return halt("a chest is open already".into());
            }
            let Some([b, ct, ci, oldest, from, _]) = chest(false)? else {
                return halt("no chest is pending".into());
            };
            if (oldest, from) != (rank, origin) {
                return halt(format!(
                    "rank {rank} of origin {origin}, the oldest chest is {oldest} of {from}"
                ));
            }
            tx.prepare_cached(
                "UPDATE chests SET opened_block = ?4, opened_tx = ?5, opened_idx = ?6, plans = ?7, cobbles = ?8,
                   opened_time = ?9 WHERE block = ?1 AND tx = ?2 AND idx = ?3",
            )?
            .execute(params![b, ct, ci, at, t, i, f.int("plans"), f.int("cobbles"), time])?;
        }
        _ => {
            let Some([b, ct, ci, shown, _, plans]) = chest(true)? else {
                return halt("no chest is open".into());
            };
            let (plan, copies) = (f.int("plan"), f.int("copies"));
            if !plans_of(plans, shown).contains(&plan) {
                return halt(format!(
                    "plan {plan}, the open chest shows {:?}",
                    plans_of(plans, shown)
                ));
            }
            let expected = (held(tx, &id, plan, at)? + 1).min(COUNT_MAX);
            if copies != expected {
                return halt(format!("{copies} copies, the inventory gives {expected}"));
            }
            tx.prepare_cached(
                "UPDATE chests SET claimed_block = ?4, claimed_tx = ?5, claimed_idx = ?6, plan = ?7, claimed_time = ?8
                 WHERE block = ?1 AND tx = ?2 AND idx = ?3",
            )?
            .execute(params![b, ct, ci, at, t, i, plan, time])?;
            tx.prepare_cached(
                "INSERT INTO inventory_adds (block, tx, idx, plan, player_id, copies, origin, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, 1, 'chest', ?6)",
            )?
            .execute(params![at, t, i, plan, id, time])?;
        }
    }
    Ok(())
}

/// `GET /v1/players/{id}/chests?limit`: `Account.chests` at the served block (the PvP chests granted on its day, the
/// chests opened, the pending queue oldest first, the open chest), then the chests claimed, newest first, at most
/// `limit`, and the count of chests dropped.
pub(crate) fn answer(
    db: &Connection,
    head: i64,
    player: &str,
    now: i64,
    limit: u64,
) -> std::result::Result<String, Failure> {
    let (today, opened, dropped): (i64, i64, i64) = db
        .prepare_cached(
            "SELECT count(*) FILTER (WHERE origin = 0 AND day = ?3), count(*) FILTER (WHERE opened_block <= ?2),
               (SELECT count(*) FROM chest_drops WHERE player_id = ?1 AND block <= ?2)
             FROM chests WHERE player_id = ?1 AND block <= ?2",
        )?
        .query_row(params![player, head, now.div_euclid(DAY)], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })?;
    // Each row an object of its integer columns, named `keys` (`plans` a list of the rank's plans).
    let rows = |sql: &str, limit: i64, keys: &[&str]| -> rusqlite::Result<Vec<String>> {
        let mut statement = db.prepare_cached(sql)?;
        let mut rows = statement.query(params![player, head, limit])?;
        let mut out = Vec::new();
        while let Some(r) = rows.next()? {
            let mut object = Obj::new();
            for (k, key) in keys.iter().enumerate() {
                let value: i64 = r.get(k)?;
                object = match *key {
                    "plans" => object.raw(key, list(plans_of(value, r.get(0)?).iter().map(i64::to_string))),
                    _ => object.raw(key, value),
                };
            }
            out.push(object.end());
        }
        Ok(out)
    };
    let pending = rows(
        "SELECT rank, league, origin, block, time FROM chests WHERE player_id = ?1 AND block <= ?2
           AND (opened_block IS NULL OR opened_block > ?2) ORDER BY block, tx, idx LIMIT ?3",
        MAX_PENDING,
        &["rank", "league", "origin", "block", "time"],
    )?;
    let open = rows(
        "SELECT rank, origin, plans, cobbles, opened_block, opened_time FROM chests WHERE player_id = ?1
           AND opened_block <= ?2 AND (claimed_block IS NULL OR claimed_block > ?2) LIMIT ?3",
        1,
        &["rank", "origin", "plans", "cobbles", "block", "time"],
    )?;
    let claimed = rows(
        "SELECT rank, origin, plan, cobbles, claimed_block, claimed_time FROM chests WHERE player_id = ?1
           AND claimed_block <= ?2 ORDER BY claimed_block DESC, claimed_tx DESC, claimed_idx DESC LIMIT ?3",
        i64::try_from(limit).unwrap_or(i64::MAX),
        &["rank", "origin", "plan", "cobbles", "block", "time"],
    )?;
    Ok(Obj::new()
        .str("player_id", player)
        .raw("today", today)
        .raw("opened", opened)
        .raw("pending", list(pending))
        .opt("open", open.into_iter().next())
        .raw("claimed", list(claimed))
        .raw("dropped", dropped)
        .end())
}
