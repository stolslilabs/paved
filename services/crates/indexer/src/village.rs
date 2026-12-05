//! The village (#1228, part 3): `Village`'s layout component (`contracts/src/components/layout.cairo`) saves a founded
//! player's layout into one of 3 slots (`LayoutSaved`) and makes a saved slot the active one, the one attackers face
//! (`LayoutActivated`). Only this indexer reads them (`Source::rust_only`); their tables are `village.sql`'s. The store's
//! checks of these events (the founding, the slot, the packing, the inventory) are part 3b's.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::Failure;
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::store::Result;

/// The active slot of `player` at `head` (0 until an activation).
fn active(db: &Connection, player: &str, head: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT slot FROM layout_activations WHERE player_id = ?1 AND block <= ?2
               ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    let slot = db.prepare_cached(sql)?.query_row(params![player, head], |r| r.get(0));
    slot.optional().map(Option::unwrap_or_default)
}

/// Applies a village event (`apply::event`); `pos` its block, transaction, index and time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, pos: [i64; 4]) -> Result<()> {
    let [at, t, i, time] = pos;
    let (id, slot) = (f.padded("player_id"), f.int("slot"));
    if event == Indexed::LayoutActivated {
        let sql =
            "INSERT INTO layout_activations (block, tx, idx, player_id, slot, time) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
        tx.prepare_cached(sql)?.execute(params![at, t, i, id, slot, time])?;
        return Ok(());
    }
    let packed = serde_json::to_string(&f.words("packed")).unwrap_or_default();
    let row = (f.int("tiles"), f.int("slots"), f.int("score"));
    tx.prepare_cached(
        "INSERT INTO layouts (block, tx, idx, player_id, slot, tiles, slots, score, packed, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
    )?
    .execute(params![at, t, i, id, slot, row.0, row.1, row.2, packed, time])?;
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
