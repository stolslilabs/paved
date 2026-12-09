//! The estate and the inventory (#1228, part 1): Account's Hall (`contracts/src/components/hall.cairo`) founds a village
//! (`Founded`: Town Hall level 1, the starter layout's 8 tiles in the inventory), raises its Town Hall (`TownHallUpgraded`)
//! and opens a layout slot (`LayoutSlotBought`), each after a `CobblesSpent` of its price in its transaction. Only this
//! indexer reads them (`RUST_ONLY`); their tables are `estate.sql`'s. The rules are `contracts/fixtures/estate.json`, never
//! copied. Rows: `estates` 1 per player ever; `estate_upgrades` at most 11 per player ever; `inventory_adds` at most 8 per
//! player at the founding (the chests and the shop add theirs: `chests.rs`, `shop.rs`).

use std::sync::OnceLock;

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::Value;

use crate::api::Failure;
use crate::fields::{Fields, padded};
use crate::json::{Obj, list};
use crate::store::{Error, Result};

/// A counter of the inventory stops at 4,095 copies (`COUNT_MAX` of `estate/inventory.cairo`).
pub const COUNT_MAX: i64 = 0xfff;

/// `estate.json`'s `[group][key][index]`, null when absent (or the fixture unreadable: every estate event is then refused).
pub fn rule(group: &str, key: &str, index: i64) -> &'static Value {
    static RULES: OnceLock<Value> = OnceLock::new();
    let rules = RULES.get_or_init(|| {
        serde_json::from_str(include_str!("../../../../contracts/fixtures/estate.json")).unwrap_or_default()
    });
    let at = usize::try_from(index).unwrap_or(usize::MAX);
    rules[group][key].get(at).unwrap_or(&Value::Null)
}

/// The decoder's rules (`decode::rules`): a starter of the fixture, a level from 2 with its slots, slot 1 or 2.
pub fn decode(event: Indexed, value: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let n = |at: usize| i64::try_from(value(at)).unwrap_or(i64::MAX);
    let (level, slots) = (n(0), n(1));
    match event {
        Indexed::Founded if !rule("starters", "plans", n(0)).is_array() => Err(format!("starter {}, none such", n(0))),
        Indexed::TownHallUpgraded => match rule("town_hall", "slots", n(0) - 1).as_i64() {
            _ if n(0) < 2 => Err(format!("level {}, an upgrade reaches 2 or more", n(0))),
            Some(expected) if expected == n(1) => Ok(()),
            expected => Err(format!("level {level} with slots {slots}, the rules give {expected:?}")),
        },
        Indexed::LayoutSlotBought if n(0) < 1 || rule("layout_slots", "prices", n(0)).is_null() => {
            Err(format!("slot {}, not a slot to buy", n(0)))
        }
        _ => Ok(()),
    }
}

/// `player`'s Town Hall level, slots bought (bit `i` slot `i`), starter, founding block and time at `head`; None unfounded.
pub(crate) fn state(db: &Connection, player: &str, head: i64) -> rusqlite::Result<Option<[i64; 5]>> {
    db.prepare_cached(
        "SELECT 1 + (SELECT count(*) FROM estate_upgrades u WHERE u.player_id = e.player_id AND u.block <= ?2
                     AND kind = 'town_hall'),
           1 | (SELECT coalesce(sum(1 << value), 0) FROM estate_upgrades u WHERE u.player_id = e.player_id
                AND u.block <= ?2 AND kind = 'layout_slot'),
           starter, founded_block, founded_time
         FROM estates e WHERE player_id = ?1 AND founded_block <= ?2",
    )?
    .query_row(params![player, head], |r| {
        Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?])
    })
    .optional()
}

/// Whether Account's `CobblesSpent` of `price` for `reason` (a short string) comes before the event at `pos` (block,
/// transaction, index) in its transaction, not taken yet: no other paid event of the player (an estate upgrade, a shop
/// purchase) lies between them, so one spend pays for one event. The spend's own check is the balance.
pub(crate) fn paid(tx: &Transaction<'_>, id: &str, pos: [i64; 3], reason: &str, price: i64) -> Result<bool> {
    let hex: String = reason.bytes().map(|b| format!("{b:02x}")).collect();
    let [at, t, i] = pos;
    let sql =
        "SELECT 1 FROM cobble_spends s WHERE player_id = ?1 AND block = ?2 AND tx = ?3 AND idx < ?4 AND reason = ?5
                 AND cobbles = ?6 AND NOT EXISTS (SELECT idx FROM estate_upgrades WHERE player_id = ?1 AND block = ?2
                   AND tx = ?3 AND idx > s.idx AND idx < ?4 UNION ALL SELECT idx FROM shop_purchases
                   WHERE player_id = ?1 AND block = ?2 AND tx = ?3 AND idx > s.idx AND idx < ?4)";
    let found = tx
        .prepare_cached(sql)?
        .query_row(params![id, at, t, i, padded(&format!("0x{hex}")), price], |_| Ok(()));
    Ok(found.optional()?.is_some())
}

/// Applies an estate event (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let id = f.padded("player_id");
    let what = format!("{} of {id} in block {at} (transaction {t}, event {i})", event.name());
    let halt = |why: String| Err(Error::Halt(format!("{what}: {why}")));
    let current = state(tx, &id, at)?;
    if event == Indexed::Founded {
        if current.is_some() {
            return halt("the village is already founded".into());
        }
        let starter = f.int("starter");
        tx.prepare_cached(
            "INSERT INTO estates (player_id, starter, founded_block, founded_tx, founded_idx, founded_time)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        )?
        .execute(params![id, starter, at, t, i, time])?;
        let layout = rule("starters", "plans", starter); // its 8 plans
        let mut plans: Vec<i64> = (0..8).filter_map(|k| layout[k].as_i64()).collect();
        plans.sort_unstable();
        for run in plans.chunk_by(|a, b| a == b) {
            tx.prepare_cached(
                "INSERT INTO inventory_adds (block, tx, idx, plan, player_id, copies, origin, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'founded', ?7)",
            )?
            .execute(params![at, t, i, run[0], id, run.len() as i64, time])?;
        }
        return Ok(());
    }
    let Some([level, bought, ..]) = current else {
        return halt("no village is founded".into());
    };
    let (kind, value, price, reason) = if event == Indexed::TownHallUpgraded {
        let next = f.int("level");
        if next != level + 1 {
            return halt(format!("level {next}, the Town Hall is at {level}"));
        }
        let last = "SELECT coalesce((SELECT level FROM xp_gains WHERE player_id = ?1
                     ORDER BY block DESC, tx DESC, idx DESC LIMIT 1), 1)";
        let player_level: i64 = tx.query_row(last, [&id], |r| r.get(0))?;
        let asked = rule("town_hall", "player_levels", level).as_i64().unwrap_or(i64::MAX);
        if player_level < asked {
            return halt(format!("level {player_level}, the upgrade asks {asked}"));
        }
        ("town_hall", next, rule("town_hall", "prices", level), "TOWN_HALL")
    } else {
        let slot = f.int("slot");
        if bought & (1 << slot) != 0 {
            return halt(format!("slot {slot} is already open"));
        }
        ("layout_slot", slot, rule("layout_slots", "prices", slot), "LAYOUT_SLOT")
    };
    let Some(price) = price.as_i64() else {
        return halt("no price in the rules".into());
    };
    if !paid(tx, &id, [at, t, i], reason, price)? {
        return halt(format!("no CobblesSpent '{reason}' of {price} before it"));
    }
    tx.prepare_cached(
        "INSERT INTO estate_upgrades (block, tx, idx, player_id, kind, value, cobbles, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    )?
    .execute(params![at, t, i, id, kind, value, price, time])?;
    Ok(())
}

/// `GET /v1/players/{id}/estate`: `Account.estate`'s answer at the served block (all 0 before the founding), the founding,
/// and the inventory's counters other than 0, by plan.
pub(crate) fn answer(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let found = state(db, player, head)?;
    let [level, bought] = found.map_or([0, 0], |[level, bought, ..]| [level, bought]);
    let founded = found.map(|[_, _, s, b, t]| format!(r#"{{"starter":{s},"block":{b},"time":{t}}}"#));
    let mut statement = db.prepare_cached(
        "SELECT plan, min(sum(copies), ?3) FROM inventory_adds WHERE player_id = ?1 AND block <= ?2
         GROUP BY plan ORDER BY plan",
    )?;
    let inventory = statement
        .query_map(params![player, head, COUNT_MAX], |r| {
            let (plan, count): (i64, i64) = (r.get(0)?, r.get(1)?);
            Ok(format!(r#"{{"plan":{plan},"count":{count}}}"#))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Obj::new()
        .str("player_id", player)
        .opt("founded", founded)
        .raw("level", level)
        .raw("slots", rule("town_hall", "slots", level - 1).as_i64().unwrap_or(0))
        .raw("bought", bought)
        .raw("inventory", list(inventory))
        .end())
}
