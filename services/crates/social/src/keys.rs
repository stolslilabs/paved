//! The key directory (#1234 part 1, `messaging-encryption.md` 3): a player publishes the binding of their messaging key,
//! signed by their account's key (the session's, checked as a follow's) within 5 minutes of the service's clock. It is
//! taken when its version rises, or for the same version and public key signed again (a login added, 4.2: the account's
//! key changed, the messaging key did not), which replaces that version's signature. Anyone reads an account's bindings,
//! every version, so that a reader opens old messages.

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::TypedMessage;
use paved_protocol::wire::chat::{KeyBinding, KeyBindings};
use paved_protocol::wire::social::ErrorCode;
use rusqlite::types::Type;
use rusqlite::{Connection, OptionalExtension, params};

use crate::profiles::address;
use crate::refusal::Refusal;
use crate::store::{hex, sql, time};
use crate::world::{SKEW_S, answer};
use crate::{Player, Social};

fn invalid(detail: &str) -> Refusal {
    Refusal::new(ErrorCode::Invalid, detail)
}

/// A binding as the database keeps it.
fn parse(json: &str) -> rusqlite::Result<KeyBinding> {
    serde_json::from_str(json).map_err(|e| rusqlite::Error::FromSqlConversionFailure(0, Type::Text, e.into()))
}

/// `account`'s bindings (an address as the database keeps it), the oldest version first.
pub(crate) fn bindings(db: &Connection, account: &str) -> rusqlite::Result<Vec<KeyBinding>> {
    let sql = "SELECT binding, accepted_at FROM keys WHERE account = ?1 ORDER BY version";
    let mut query = db.prepare_cached(sql)?;
    let rows = query.query_map([account], |r| {
        let binding = parse(&r.get::<_, String>(0)?)?;
        let accepted_at = Some(time(r.get(1)?));
        Ok(KeyBinding { accepted_at, ..binding })
    })?;
    rows.collect()
}

impl Social {
    /// Takes `player`'s binding, or refuses it.
    pub async fn publish_key(&self, player: Player, posted: KeyBinding) -> Result<(), Refusal> {
        let now = self.now();
        let binding = &posted.binding;
        let version = i64::try_from(binding.key_version).ok().filter(|v| *v >= 1);
        let Some(version) = version.filter(|_| binding.account == player.account) else {
            return Err(invalid("a binding of the session's account, its version from 1"));
        };
        if binding.time.abs_diff(now) > SKEW_S {
            return Err(invalid("the binding's time is not within 5 minutes of the service's"));
        }
        let hash = binding.message_hash(self.inner.login.chain_id, player.account);
        self.signed_by(&player, hash, posted.signature).await?;
        let key = binding.public_key;
        let kept = KeyBinding {
            accepted_at: None,
            ..posted
        };
        let json = serde_json::to_string(&kept).map_err(|e| Refusal::internal(&e))?;
        let account = hex(player.account);
        self.db(move |store| {
            store.write(|db| {
                let tx = db.transaction()?;
                let last = "SELECT version, binding FROM keys WHERE account = ?1 ORDER BY version DESC LIMIT 1";
                let last: Option<(i64, String)> = tx
                    .query_row(last, [&account], |r| Ok((r.get(0)?, r.get(1)?)))
                    .optional()?;
                if let Some((last, json)) = last {
                    let same_key = last == version && parse(&json)?.binding.public_key == key;
                    if last > version || (last == version && !same_key) {
                        return Ok(Err(invalid("the version must rise, or sign the same key again")));
                    }
                }
                tx.execute(
                    "INSERT INTO keys (account, version, binding, accepted_at) VALUES (?1, ?2, ?3, ?4) \
                     ON CONFLICT (account, version) DO UPDATE SET binding = excluded.binding, accepted_at = excluded.accepted_at",
                    params![account, version, json, sql(now)],
                )?;
                crate::guild_chat::binding_taken(&tx, &account, now)?;
                tx.commit()?;
                Ok(Ok(()))
            })
        })
        .await?
    }
}

/// `POST /v1/keys`: a `KeyBinding` (its `accepted_at` ignored).
pub async fn publish(State(social): State<Social>, player: Player, body: String) -> Result<StatusCode, Refusal> {
    let posted: KeyBinding = serde_json::from_str(&body).map_err(|_| invalid("not a key binding"))?;
    social.publish_key(player, posted).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/keys/{address}`, to anyone: the account's bindings, none for an account that published none.
pub async fn read(State(social): State<Social>, Path(text): Path<String>) -> Result<Response, Refusal> {
    let address = hex(address(&text)?);
    let account = address.clone();
    let bindings = social
        .db(move |store| store.read(|db| Ok(bindings(db, &account)?)))
        .await?;
    answer(serde_json::to_string(&KeyBindings { address, bindings }))
}
