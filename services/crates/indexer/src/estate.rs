//! The estate and the inventory (#1228, part 1): Account's Hall component (`contracts/src/components/hall.cairo`) founds a
//! village (`Founded`: the Town Hall at level 1, the starter layout's 8 tiles added to the inventory), raises its Town Hall
//! (`TownHallUpgraded`) and opens a layout slot (`LayoutSlotBought`), each after a `CobblesSpent` of its price in its
//! transaction. Only this indexer reads them (`paved_chain::events::RUST_ONLY`); their tables are `estate.sql`'s.
//!
//! The rules (prices, player levels, slots, starter layouts) are read from `contracts/fixtures/estate.json`, the file the
//! contracts' and game-core's tests read, never copied. The store's checks: one founding per player, a Town Hall raised one
//! level at a time at its price by a player of the level it asks, a slot bought once at its price.
//!
//! Rows (the store's cost): `estates` one per founded player, ever; `estate_upgrades` at most 11 per player, ever (9
//! levels, 2 slots); `inventory_adds` at most 8 per player for the founding (the chests and the shop add theirs in part 2).

use std::sync::OnceLock;

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::Value;

use crate::api::Failure;
use crate::fields::{Fields, padded};
use crate::json::{Obj, list};
use crate::store::{Error, Result};

const FIXTURE: &str = include_str!("../../../../contracts/fixtures/estate.json");

/// A counter of the inventory stops at 4,095 copies (`COUNT_MAX` of `estate/inventory.cairo`).
pub const COUNT_MAX: i64 = 0xfff;

/// The fixture; null if it cannot be read, and then every estate event is refused (`tests/estate.rs` reads it).
pub fn rules() -> &'static Value {
    static RULES: OnceLock<Value> = OnceLock::new();
    RULES.get_or_init(|| serde_json::from_str(FIXTURE).unwrap_or_default())
}

/// `rules()[group][key][index]`: a level's price, player level or slots (index the level, from 0 for prices and player
/// levels, from 1 for slots), a layout slot's price, a starter's plans.
pub fn rule(group: &str, key: &str, index: i64) -> &'static Value {
    let index = usize::try_from(index).unwrap_or(usize::MAX);
    rules()[group][key].get(index).unwrap_or(&Value::Null)
}

/// The decoder's rules of the estate's events (`decode::rules`): a starter of the fixture, a level from 2 with its slots, a
/// slot to buy (1 or 2).
pub fn decode(event: Indexed, value: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let n = |at: usize| i64::try_from(value(at)).unwrap_or(i64::MAX);
    match event {
        Indexed::Founded if !rule("starters", "plans", n(0)).is_array() => Err(format!("starter {}, none such", n(0))),
        Indexed::TownHallUpgraded => {
            let (level, slots) = (n(0), n(1));
            match rule("town_hall", "slots", level - 1).as_i64() {
                _ if level < 2 => Err(format!("level {level}, an upgrade reaches 2 or more")),
                Some(expected) if expected == slots => Ok(()),
                expected => Err(format!("level {level} with slots {slots}, the rules give {expected:?}")),
            }
        }
        Indexed::LayoutSlotBought if n(0) < 1 || rule("layout_slots", "prices", n(0)).is_null() => {
            Err(format!("slot {}, not a slot to buy", n(0)))
        }
        _ => Ok(()),
    }
}

/// The estate of `player` as of block `head`: the Town Hall's level, the slots bought (bit `i` slot `i`), the starter, the
/// founding's block and time; None before its founding.
fn state(db: &Connection, player: &str, head: i64) -> rusqlite::Result<Option<[i64; 5]>> {
    db.prepare_cached(
        "SELECT 1 + (SELECT count(*) FROM estate_upgrades u WHERE u.player_id = e.player_id AND u.block <= ?2
                     AND kind = 'town_hall'),
           1 | (SELECT coalesce(sum(1 << value), 0) FROM estate_upgrades u WHERE u.player_id = e.player_id
                AND u.block <= ?2 AND kind = 'layout_slot'),
           starter, founded_block, founded_time
         FROM estates e WHERE player_id = ?1 AND founded_block <= ?2",
    )?
    .query_row(params![player, head], |row| {
        Ok([row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?])
    })
    .optional()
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
        let mut plans: Vec<i64> = rule("starters", "plans", starter)
            .as_array()
            .map_or(vec![], |a| a.iter().filter_map(Value::as_i64).collect());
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
        let player_level: i64 = tx
            .prepare_cached(
                "SELECT level FROM xp_gains WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
            )?
            .query_row([&id], |row| row.get(0))
            .optional()?
            .unwrap_or(1);
        let asked = rule("town_hall", "player_levels", level).as_i64().unwrap_or(i64::MAX);
        if player_level < asked {
            return halt(format!(
                "the player is at level {player_level}, the upgrade asks {asked}"
            ));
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
    // Account's `CobblesSpent` of the price comes before it in its transaction; its own check is the balance.
    let hex: String = reason.bytes().map(|b| format!("{b:02x}")).collect();
    let paid = tx
        .prepare_cached(
            "SELECT 1 FROM cobble_spends WHERE player_id = ?1 AND block = ?2 AND tx = ?3 AND idx < ?4 AND reason = ?5
               AND cobbles = ?6",
        )?
        .query_row(params![id, at, t, i, padded(&format!("0x{hex}")), price], |_| Ok(()))
        .optional()?;
    if paid.is_none() {
        return halt(format!(
            "no CobblesSpent '{reason}' of its price ({price}) before it in its transaction"
        ));
    }
    tx.prepare_cached(
        "INSERT INTO estate_upgrades (block, tx, idx, player_id, kind, value, cobbles, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    )?
    .execute(params![at, t, i, id, kind, value, price, time])?;
    Ok(())
}

/// `GET /v1/players/{id}/estate`: `Account.estate`'s answer as of the served block (level 0, no slot, nothing bought before
/// the founding), the founding, and the inventory's counters other than 0, by plan.
pub(crate) fn answer(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let found = state(db, player, head)?;
    let [level, bought] = found.map_or([0, 0], |[level, bought, ..]| [level, bought]);
    let founded = found.map(|[_, _, starter, block, time]| {
        Obj::new()
            .raw("starter", starter)
            .raw("block", block)
            .raw("time", time)
            .end()
    });
    let mut statement = db.prepare_cached(
        "SELECT plan, min(sum(copies), ?3) FROM inventory_adds WHERE player_id = ?1 AND block <= ?2
         GROUP BY plan ORDER BY plan",
    )?;
    let inventory = statement
        .query_map(params![player, head, COUNT_MAX], |row| {
            Ok(Obj::new()
                .raw("plan", row.get::<_, i64>(0)?)
                .raw("count", row.get::<_, i64>(1)?)
                .end())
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
