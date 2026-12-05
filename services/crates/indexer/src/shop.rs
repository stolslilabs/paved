//! The daily tile shop (#1228, part 2): Account's shop component (`contracts/src/components/shop.cairo`) sells each day
//! 3 base plans, the same for everyone, each at most once per player (`TileBought`), after Account's `CobblesSpent` of
//! its price (reason `SHOP_TILE`) in its transaction. Only this indexer reads it (`RUST_ONLY`); its table is
//! `chests.sql`'s. The prices are `contracts/fixtures/shop.json`'s, never copied.

use std::sync::OnceLock;

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::Value;

use crate::api::Failure;
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::store::{Error, Result};

/// The offers of a day.
pub const OFFERS: u64 = 3;
const DAY: i64 = 86_400;

/// The price of base plan `plan` (1 to 19) by its rarity, from `shop.json`; None for a code that is not one.
pub fn price(plan: u64) -> Option<u64> {
    static RULES: OnceLock<Value> = OnceLock::new();
    let rules = RULES.get_or_init(|| {
        serde_json::from_str(include_str!("../../../../contracts/fixtures/shop.json")).unwrap_or_default()
    });
    let rarity = rules["rarities"]
        .get(usize::try_from(plan).ok()?.checked_sub(1)?)?
        .as_u64()?;
    rules["prices"]
        .get(usize::try_from(rarity).ok()?.checked_sub(1)?)?
        .as_u64()
}

/// The decoder's rules (`decode::rules`): a slot of the day's offers, a base plan at its rarity's price.
pub fn decode(value: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let (slot, plan, paid) = (value(1), value(2), value(3));
    if slot >= OFFERS {
        return Err(format!("slot {slot}, expected 0 to {}", OFFERS - 1));
    }
    match price(plan) {
        Some(price) if price == paid => Ok(()),
        expected => Err(format!("plan {plan} at {paid}, the rules give {expected:?}")),
    }
}

/// Adds one copy of `plan` to the inventory's history, for `origin` (`pos` the event's block, transaction, index, time).
pub(crate) fn add(tx: &Transaction<'_>, id: &str, pos: [i64; 4], plan: i64, origin: &str) -> Result<()> {
    let [at, t, i, time] = pos;
    tx.prepare_cached(
        "INSERT INTO inventory_adds (block, tx, idx, plan, player_id, copies, origin, time)
         VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6, ?7)",
    )?
    .execute(params![at, t, i, plan, id, origin, time])?;
    Ok(())
}

/// Applies a `TileBought` (`apply::event`) after its checks; `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let id = f.padded("player_id");
    let (day, slot, plan, price) = (f.int("day"), f.int("slot"), f.int("plan"), f.int("price"));
    let what = format!("TileBought of {id} in block {at} (transaction {t}, event {i})");
    let halt = |why: String| Err(Error::Halt(format!("{what}: {why}")));
    if day != time.div_euclid(DAY) {
        return halt(format!("day {day}, the block's is {}", time.div_euclid(DAY)));
    }
    let sold: Option<(String, i64)> = tx
        .prepare_cached(
            "SELECT player_id, plan FROM shop_purchases WHERE day = ?1 AND slot = ?2 ORDER BY player_id = ?3 DESC",
        )?
        .query_row(params![day, slot, id], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?;
    match sold {
        Some((buyer, _)) if buyer == id => return halt(format!("slot {slot} of day {day} is bought already")),
        Some((_, offered)) if offered != plan => {
            return halt(format!("plan {plan}, slot {slot} offers {offered} that day"));
        }
        _ => {}
    }
    if !crate::estate::paid(tx, &id, [at, t, i], "SHOP_TILE", price)? {
        return halt(format!("no CobblesSpent 'SHOP_TILE' of {price} before it"));
    }
    tx.prepare_cached(
        "INSERT INTO shop_purchases (block, tx, idx, player_id, day, slot, plan, price, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
    )?
    .execute(params![at, t, i, id, day, slot, plan, price, time])?;
    add(tx, &id, pos, plan, "shop")
}

/// `GET /v1/players/{id}/shop?day`: the player's purchases of `day` (by slot) and their bitmap (bit `i` slot `i`), as the
/// purse's shop field gives it for that day, at the served block.
pub(crate) fn answer(db: &Connection, head: i64, player: &str, day: i64) -> std::result::Result<String, Failure> {
    let rows = db
        .prepare_cached(
            "SELECT slot, plan, price, block, time FROM shop_purchases WHERE player_id = ?1 AND day = ?2 AND block <= ?3
             ORDER BY slot",
        )?
        .query_map(params![player, day, head], |r| {
            let [slot, plan, price, block, time]: [i64; 5] = [r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?];
            Ok((slot, format!(r#"{{"slot":{slot},"plan":{plan},"price":{price},"block":{block},"time":{time}}}"#)))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let bought = rows.iter().fold(0, |bits, (slot, _)| bits | 1 << slot);
    let purchases = rows.into_iter().map(|(_, text)| text);
    Ok(Obj::new()
        .str("player_id", player)
        .raw("day", day)
        .raw("bought", bought)
        .raw("purchases", list(purchases))
        .end())
}
