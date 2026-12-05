//! The village (#1228, part 3): `Village`'s layout component (`contracts/src/components/layout.cairo`) saves a founded
//! player's layout round the Town Hall into one of 3 slots (`LayoutSaved`: its tiles, the Town Hall's slots, the
//! engine's score, the tiles packed as sent) and makes a saved slot the active one, the one attackers face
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
/// A tile is 25 bits; a felt holds 5 in its low half and 4 in its high one; a layout is at most 3 felts.
const TILE_BITS: u32 = 25;
const PER_LOW: usize = 5;
const PER_HIGH: usize = 4;
const MAX_FELTS: usize = 3;
/// A tile's cell is biased: the Town Hall's south-west cell is (64, 64).
const ORIGIN: i64 = 64;

/// A tile of a layout, the Town Hall left out: plan, orientation (1 North to 4 West), its cell relative to the Town
/// Hall's south-west cell (x east, y north).
pub type Tile = [i64; 4];

/// The tiles of `felts` (canonical felts), as `packing::decode` reads them; None for a packing that is not `encode`'s (a
/// tile after a zero field, a felt not full before the last, a last felt with no tile, a bit above the tiles, a fourth
/// felt).
pub fn tiles(felts: &[String]) -> Option<Vec<Tile>> {
    if felts.len() > MAX_FELTS {
        return None;
    }
    let mut out = Vec::new();
    for (at, word) in felts.iter().enumerate() {
        let digits = format!("{:0>64}", felt(word)?.trim_start_matches("0x"));
        let half = |range: std::ops::Range<usize>| u128::from_str_radix(&digits[range], 16).ok();
        let (low, high) = (half(32..64)?, half(0..32)?);
        let (in_low, in_high) = (take(&mut out, low, PER_LOW)?, take(&mut out, high, PER_HIGH)?);
        let last = at + 1 == felts.len();
        if in_low + in_high == 0 || (in_high != 0 && in_low != PER_LOW) || (!last && in_low + in_high != 9) {
            return None;
        }
    }
    Some(out)
}

/// Appends the tiles of a half up to its first zero field and `most` tiles; None if any bit is left above them.
fn take(out: &mut Vec<Tile>, mut half: u128, most: usize) -> Option<usize> {
    let mut count = 0;
    while half != 0 && count != most {
        let bits = (half & ((1 << TILE_BITS) - 1)) as i64;
        if bits == 0 {
            return None;
        }
        out.push([
            bits & 0xff,
            (bits >> 8) & 7,
            ((bits >> 11) & 0x7f) - ORIGIN,
            ((bits >> 18) & 0x7f) - ORIGIN,
        ]);
        half >>= TILE_BITS;
        count += 1;
    }
    (half == 0).then_some(count)
}

/// The decoder's rules (`decode::rules`, `data` the event's data): a slot of the 3; for a save, slots a Town Hall level
/// gives, at most `slots - 1` tiles (the Town Hall counts as one), each with an orientation, packed as `encode` does.
pub fn decode(event: Indexed, data: &[String], datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let slot = datum(0);
    if slot >= LAYOUT_SLOTS {
        return Err(format!("slot {slot}, expected 0 to {}", LAYOUT_SLOTS - 1));
    }
    if event != Indexed::LayoutSaved {
        return Ok(());
    }
    let (count, slots) = (datum(1), datum(2));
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
    match laid.iter().find(|[_, orientation, ..]| !(1..=4).contains(orientation)) {
        Some(tile) => Err(format!("orientation {}, expected 1 to 4", tile[1])),
        None => Ok(()),
    }
}

/// The active slot of `player` at `head` (0 until an activation).
fn active(db: &Connection, player: &str, head: i64) -> rusqlite::Result<i64> {
    db.prepare_cached(
        "SELECT slot FROM layout_activations WHERE player_id = ?1 AND block <= ?2 ORDER BY block DESC, tx DESC, idx DESC
         LIMIT 1",
    )?
    .query_row(params![player, head], |r| r.get(0))
    .optional()
    .map(Option::unwrap_or_default)
}

/// Applies a village event (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let (id, slot) = (f.padded("player_id"), f.int("slot"));
    let what = format!("{} of {id} in block {at} (transaction {t}, event {i})", event.name());
    let halt = |why: String| Err(Error::Halt(format!("{what}: {why}")));
    if event == Indexed::LayoutActivated {
        let saved = tx
            .prepare_cached("SELECT 1 FROM layouts WHERE player_id = ?1 AND slot = ?2")?
            .query_row(params![id, slot], |_| Ok(()))
            .optional()?;
        if saved.is_none() {
            return halt(format!("slot {slot} has no layout saved"));
        }
        tx.prepare_cached(
            "INSERT INTO layout_activations (block, tx, idx, player_id, slot, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        )?
        .execute(params![at, t, i, id, slot, time])?;
        return Ok(());
    }
    // The estate of the moment: founded, the slot bought, the Town Hall's slots.
    let Some([level, bought, ..]) = crate::estate::state(tx, &id, at)? else {
        return halt("the village is not founded".into());
    };
    let slots = rule("town_hall", "slots", level - 1).as_i64().unwrap_or(0);
    if bought & 1 << slot == 0 {
        return halt(format!("slot {slot} is not bought"));
    }
    if f.int("slots") != slots {
        return halt(format!(
            "slots {}, the Town Hall at level {level} has {slots}",
            f.int("slots")
        ));
    }
    let current = active(tx, &id, at)?;
    if f.u64("active") != u64::from(current == slot) {
        return halt(format!("active {}, the active slot is {current}", f.u64("active")));
    }
    // Every tile held: the copies of each plan at most the inventory's.
    let packed = f.words("packed");
    let laid = tiles(&packed).unwrap_or_default();
    let mut held = tx.prepare_cached(
        "SELECT min(coalesce(sum(copies), 0), ?3) FROM inventory_adds WHERE player_id = ?1 AND plan = ?2",
    )?;
    for plan in laid.iter().map(|tile| tile[0]) {
        let used = laid.iter().filter(|tile| tile[0] == plan).count() as i64;
        let count: i64 = held.query_row(params![id, plan, COUNT_MAX], |r| r.get(0))?;
        if used > count {
            return halt(format!("{used} tiles of plan {plan}, {count} held"));
        }
    }
    let text = serde_json::to_string(&packed).unwrap_or_default();
    tx.prepare_cached(
        "INSERT INTO layouts (block, tx, idx, player_id, slot, tiles, slots, score, active, packed, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
    )?
    .execute(params![
        at,
        t,
        i,
        id,
        slot,
        f.int("tiles"),
        slots,
        f.int("score"),
        f.int("active"),
        text,
        time
    ])?;
    Ok(())
}

/// `GET /v1/players/{id}/village`: the active slot and the layout saved last in each slot (`Village.layout`'s, with its
/// tiles read from the packing), at the served block.
pub(crate) fn answer(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let rows = db
        .prepare_cached(
            "SELECT slot, tiles, slots, score, packed, block, time FROM layouts l WHERE player_id = ?1 AND block <= ?2
               AND NOT EXISTS (SELECT 1 FROM layouts n WHERE n.player_id = l.player_id AND n.slot = l.slot
                 AND n.block <= ?2 AND (n.block, n.tx, n.idx) > (l.block, l.tx, l.idx))
             ORDER BY slot",
        )?
        .query_map(params![player, head], |r| {
            let [slot, count, slots, score]: [i64; 4] = [r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?];
            let (packed, block, time): (String, i64, i64) = (r.get(4)?, r.get(5)?, r.get(6)?);
            let felts: Vec<String> = serde_json::from_str(&packed).unwrap_or_default();
            let placed = tiles(&felts)
                .unwrap_or_default()
                .into_iter()
                .map(|[plan, orientation, x, y]| {
                    format!(r#"{{"plan":{plan},"orientation":{orientation},"x":{x},"y":{y}}}"#)
                });
            Ok(Obj::new()
                .raw("slot", slot)
                .raw("tiles", count)
                .raw("slots", slots)
                .raw("score", score)
                .raw("packed", packed)
                .raw("placed", list(placed))
                .raw("block", block)
                .raw("time", time)
                .end())
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Obj::new()
        .str("player_id", player)
        .raw("active", active(db, player, head)?)
        .raw("layouts", list(rows))
        .end())
}
