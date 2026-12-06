//! The village (#1228, part 3): `Village`'s layout component (`contracts/src/components/layout.cairo`) saves a founded
//! player's layout into one of 3 slots (`LayoutSaved`) and makes a saved slot the active one, the one attackers face
//! (`LayoutActivated`). Only this indexer reads them (`Source::rust_only`); their tables are `village.sql`'s. The packing
//! is `contracts/src/village/packing.cairo`'s, the slots by level `contracts/fixtures/estate.json`'s.

use paved_chain::events::{Indexed, felt};
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::Failure;
use crate::estate::{COUNT_MAX, rule};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::store::{Error, Result};

/// A player's layout slots (`LAYOUT_SLOTS` of `estate/rules.cairo`).
pub const LAYOUT_SLOTS: u64 = 3;

/// A tile of a layout: plan, orientation (1 North to 4 West), its cell relative to the Town Hall's south-west cell.
pub type Tile = [i64; 4];

/// The tiles of `felts` as `packing::decode` reads them (25 bits a tile, 5 in a felt's low half then 4 in its high one,
/// cells biased by 64, at most 3 felts); None for a packing that is not `encode`'s.
pub fn tiles(felts: &[String]) -> Option<Vec<Tile>> {
    let mut out = Vec::new();
    for (at, word) in felts.iter().enumerate().take_while(|_| felts.len() <= 3) {
        let digits = format!("{:0>64}", felt(word)?.trim_start_matches("0x"));
        let half = |from: usize| u128::from_str_radix(&digits[from..from + 32], 16).ok();
        let (low, high) = (take(&mut out, half(32)?, 5)?, take(&mut out, half(0)?, 4)?);
        if low + high == 0 || (high != 0 && low != 5) || (at + 1 != felts.len() && low + high != 9) {
            return None;
        }
    }
    (felts.len() <= 3).then_some(out)
}

/// Appends the tiles of a half up to its first zero field and `most` tiles; None if any bit is left above them.
fn take(out: &mut Vec<Tile>, mut half: u128, most: usize) -> Option<usize> {
    let mut count = 0;
    while half != 0 && count != most {
        let bits = (half & 0x1ff_ffff) as i64;
        let cell = |at: i64| ((bits >> at) & 0x7f) - 64;
        (bits != 0).then(|| out.push([bits & 0xff, (bits >> 8) & 7, cell(11), cell(18)]))?;
        (half, count) = (half >> 25, count + 1);
    }
    (half == 0).then_some(count)
}

/// The decoder's rules (`decode::rules`): a slot of the 3; for a save, slots a Town Hall level gives, at most
/// `slots - 1` tiles (the Town Hall counts as one), packed as `encode` does, each with an orientation, on a cell of
/// its own off the Town Hall's (`village/rules.cairo`'s `refusal`).
pub fn decode(event: Indexed, data: &[String], datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let (slot, count, slots) = (datum(0), datum(1), datum(2));
    if slot >= LAYOUT_SLOTS {
        return Err(format!("slot {slot}, expected 0 to {}", LAYOUT_SLOTS - 1));
    }
    if event != Indexed::LayoutSaved {
        return Ok(());
    }
    if !(0..64).any(|level| rule("town_hall", "slots", level).as_u64() == Some(slots)) {
        return Err(format!("slots {slots}, no Town Hall level has them"));
    }
    if count + 1 > slots {
        return Err(format!("{count} tiles, more than {slots} slots with the Town Hall"));
    }
    let laid = tiles(data.get(6..).unwrap_or_default()).ok_or("tiles not packed as Village packs them")?;
    if laid.len() as u64 != count {
        return Err(format!("{} tiles packed, the event says {count}", laid.len()));
    }
    let mut cells = std::collections::HashSet::new();
    for &[_, orientation, x, y] in &laid {
        if !(1..=4).contains(&orientation) {
            return Err(format!("orientation {orientation}, expected 1 to 4"));
        }
        if (0..=1).contains(&x) && (0..=1).contains(&y) {
            return Err(format!("a tile on the Town Hall's cell ({x}, {y})"));
        }
        if !cells.insert((x, y)) {
            return Err(format!("two tiles on the cell ({x}, {y})"));
        }
    }
    Ok(())
}

/// The active slot of `player` at `head` (0 until an activation).
fn active(db: &Connection, player: &str, head: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT slot FROM layout_activations WHERE player_id = ?1 AND block <= ?2
               ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    let slot = db.prepare_cached(sql)?.query_row(params![player, head], |r| r.get(0));
    slot.optional().map(Option::unwrap_or_default)
}

/// Applies a village event (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let (id, slot) = (f.padded("player_id"), f.int("slot"));
    let what = format!("{} of {id} in block {at} (transaction {t}, event {i})", event.name());
    let halt = |why: String| Err(Error::Halt(format!("{what}: {why}")));
    if event == Indexed::LayoutActivated {
        let sql = "SELECT 1 FROM layouts WHERE player_id = ?1 AND slot = ?2";
        if tx
            .prepare_cached(sql)?
            .query_row(params![id, slot], |_| Ok(()))
            .optional()?
            .is_none()
        {
            return halt(format!("slot {slot} has no layout saved"));
        }
        let sql =
            "INSERT INTO layout_activations (block, tx, idx, player_id, slot, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
        tx.prepare_cached(sql)?.execute(params![at, t, i, id, slot, time])?;
        return Ok(());
    }
    // The estate of the moment: founded, the slot bought, the Town Hall's slots; the active slot.
    let Some([level, bought, ..]) = crate::estate::state(tx, &id, at)? else {
        return halt("the village is not founded".into());
    };
    let (slots, active_now) = (
        rule("town_hall", "slots", level - 1).as_i64().unwrap_or(0),
        active(tx, &id, at)?,
    );
    if bought & 1 << slot == 0 {
        return halt(format!("slot {slot} is not bought"));
    }
    if f.int("slots") != slots {
        return halt(format!(
            "slots {}, the Town Hall at level {level} has {slots}",
            f.int("slots")
        ));
    }
    if f.int("active") != i64::from(active_now == slot) {
        return halt(format!("active {}, the active slot is {active_now}", f.int("active")));
    }
    // Every tile held: the copies of each plan at most the inventory's.
    let packed = f.words("packed");
    let sql = "SELECT min(coalesce(sum(copies), 0), ?3) FROM inventory_adds WHERE player_id = ?1 AND plan = ?2";
    let laid = tiles(&packed).unwrap_or_default();
    for plan in laid.iter().map(|tile| tile[0]) {
        let used = laid.iter().filter(|tile| tile[0] == plan).count() as i64;
        let held: i64 = tx
            .prepare_cached(sql)?
            .query_row(params![id, plan, COUNT_MAX], |r| r.get(0))?;
        if used > held {
            return halt(format!("{used} tiles of plan {plan}, {held} held"));
        }
    }
    let row = (
        f.int("tiles"),
        f.int("score"),
        serde_json::to_string(&packed).unwrap_or_default(),
    );
    tx.prepare_cached(
        "INSERT INTO layouts (block, tx, idx, player_id, slot, tiles, slots, score, packed, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
    )?
    .execute(params![at, t, i, id, slot, row.0, slots, row.1, row.2, time])?;
    Ok(())
}

/// `GET /v1/players/{id}/village`: the active slot and the layout saved last in each slot, as `Village.layout` gives
/// it, at the served block.
pub(crate) fn answer(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let sql =
        "SELECT slot, tiles, slots, score, packed, block, time FROM layouts l WHERE player_id = ?1 AND block <= ?2
                 AND NOT EXISTS (SELECT 1 FROM layouts n WHERE n.player_id = l.player_id AND n.slot = l.slot
                   AND n.block <= ?2 AND (n.block, n.tx, n.idx) > (l.block, l.tx, l.idx))
               ORDER BY slot";
    let rows = db
        .prepare_cached(sql)?
        .query_map(params![player, head], |r| {
            let [slot, tiles, slots, score]: [i64; 4] = [r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?];
            let (packed, block, time): (String, i64, i64) = (r.get(4)?, r.get(5)?, r.get(6)?);
            Ok(format!(
                r#"{{"slot":{slot},"tiles":{tiles},"slots":{slots},"score":{score},"packed":{packed},"block":{block},"time":{time}}}"#
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let active = active(db, player, head)?;
    Ok(Obj::new()
        .str("player_id", player)
        .raw("active", active)
        .raw("layouts", list(rows))
        .end())
}
