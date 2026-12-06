//! The accounts' key history (#1230, part 3; `messaging-encryption.md` 3.3): OpenZeppelin's `OwnerAdded` and
//! `OwnerRemoved` of every account (`Source::Accounts`, read with no address when the deployment file asks for it), kept
//! in `keys.sql`, and `GET /v1/accounts/{address}/keys`, each key the account had with the blocks it was added and
//! removed at. The social service ends an account's sessions at a rotation, and a client tells an old signature's key.

use paved_chain::events::Indexed;
use rusqlite::{Connection, Transaction, params};
use serde_json::{Value, json};

use crate::api::{BadRequest, Failure, Read, parameters};
use crate::fields::{Fields, padded};
use crate::players::player_id;
use crate::store::Result;

/// Keeps a key event of `account` at its position `[block, tx, idx]`.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, account: &str, at: [i64; 3]) -> Result<()> {
    let (key, added) = match event {
        Indexed::OwnerAdded => (f.padded("new_owner_guid"), 1),
        _ => (f.padded("removed_owner_guid"), 0),
    };
    tx.prepare_cached(
        "INSERT INTO account_keys (block, tx, idx, account, key, added) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    )?
    .execute(params![at[0], at[1], at[2], padded(account), key, added])?;
    Ok(())
}

/// The read of `/v1/accounts/{address}/keys` (`parts`: the path split at `/`); None for another path.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let ["", "v1", "accounts", account, "keys"] = parts else {
        return Ok(None);
    };
    let account = player_id(account).map_err(|_| BadRequest("address must be 0x and 64 hex digits, a felt".into()))?;
    parameters(query, &[], &[])?;
    Ok(Some(Box::new(move |db, served, _| {
        answer(db, i64::try_from(served.number).unwrap_or(i64::MAX), &account)
    })))
}

/// `AccountKeysAnswer`'s rows: the account's keys at `head` in the order added, each open until the `OwnerRemoved` of
/// that key after it (a rotation removes the old key, then adds the new one, in one transaction); `current` the last key
/// still open. An account with no key event has none: not a 404, it may not be deployed yet.
fn answer(db: &Connection, head: i64, account: &str) -> std::result::Result<String, Failure> {
    let mut keys: Vec<Value> = Vec::new();
    let mut statement = db.prepare_cached(
        "SELECT key, added, block FROM account_keys WHERE account = ?1 AND block <= ?2 ORDER BY block, tx, idx",
    )?;
    let mut rows = statement.query(params![account, head])?;
    while let Some(row) = rows.next()? {
        let (key, added, block): (String, i64, i64) = (row.get(0)?, row.get(1)?, row.get(2)?);
        if added == 1 {
            keys.push(json!({"key": key, "added_block": block, "removed_block": null}));
        } else if let Some(open) = keys
            .iter_mut()
            .rev()
            .find(|k| k["key"] == key.as_str() && k["removed_block"].is_null())
        {
            open["removed_block"] = block.into();
        }
    }
    let current = keys
        .iter()
        .rev()
        .find(|k| k["removed_block"].is_null())
        .map(|k| k["key"].clone());
    Ok(json!({"account": account, "current": current, "keys": keys}).to_string())
}
