//! The authentication of a request (`social.md` 5.3, `services.md` 8): the session's token as a bearer header
//! (`Authorization: Bearer <token>`), not a cookie, so the web and the Swift clients send it the same way. A route that
//! takes a `Player` refuses a request with no open session (`unauthenticated`); a session used is renewed for a day, once
//! the account's key is read again on the chain: a rotated key ends every session of the account (`social.md` 5.3). An
//! authenticated request is the player's activity: their presence is written (`presence`).

use axum::extract::{FromRequestParts, OptionalFromRequestParts};
use axum::http::header;
use axum::http::request::Parts;
use paved_protocol::Felt;
use paved_protocol::wire::social::{ErrorCode, Session};

use crate::Social;
use crate::moderation::{self, BAN};
use crate::refusal::Refusal;
use crate::rules::{SESSION_RENEW_EVERY_S, SESSION_TTL_S};
use crate::store::hex;

/// The bytes of a token; it is sent as their lowercase hex (64 characters).
const TOKEN_BYTES: usize = 32;

/// A new random token.
pub fn new_token() -> Result<String, getrandom::Error> {
    let mut bytes = [0u8; TOKEN_BYTES];
    getrandom::getrandom(&mut bytes)?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// Whether `token` has a token's form (checked before the database is asked).
fn well_formed(token: &str) -> bool {
    token.len() == TOKEN_BYTES * 2 && token.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The token of an `Authorization: Bearer` header (the scheme in any case).
fn bearer(parts: &Parts) -> Option<&str> {
    let value = parts.headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let (scheme, token) = value.split_once(' ')?;
    scheme.eq_ignore_ascii_case("bearer").then(|| token.trim())
}

/// The player of an authenticated request: their account, the key their login checked, and the session's token.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Player {
    pub account: Felt,
    pub public_key: Felt,
    pub token: String,
}

impl Social {
    /// Opens a session for `account`, whose login checked `public_key`; `banned`, with the ban's end, for an account a
    /// moderator banned.
    pub async fn start_session(&self, account: Felt, public_key: Felt) -> Result<Session, Refusal> {
        let token = new_token().map_err(|e| Refusal::internal(&e))?;
        let now = self.now();
        let expires_at = now + SESSION_TTL_S;
        let stored = token.clone();
        let opened = self
            .db(move |store| {
                if store.create_session(&stored, account, public_key, now, expires_at)? {
                    return Ok(None);
                }
                let ban = |db: &rusqlite::Connection| Ok(moderation::sanction(db, &hex(account), BAN, now)?);
                Ok(Some(store.read(ban)?.flatten()))
            })
            .await?;
        if let Some(until) = opened {
            return Err(moderation::sanctioned(BAN, until));
        }
        Ok(Session { token, expires_at })
    }

    /// The player of `token`'s open session, renewing it when its last renewal is `SESSION_RENEW_EVERY_S` old or more,
    /// once the account's key is read on the chain: a changed key ends the account's sessions, a key that cannot be read
    /// leaves the session to its expiry.
    pub async fn player(&self, token: &str) -> Result<Player, Refusal> {
        let refused = || Refusal::new(ErrorCode::Unauthenticated, "no session, or it ended: sign in");
        if !well_formed(token) {
            return Err(refused());
        }
        let now = self.now();
        let owned = token.to_owned();
        let session = self
            .db(move |store| store.session(&owned, now))
            .await?
            .ok_or_else(refused)?;
        if session.expires_at + SESSION_RENEW_EVERY_S <= now + SESSION_TTL_S {
            let kept = self.key_kept(session.account, session.public_key).await;
            if kept == Some(false) {
                let account = session.account;
                let ended = self.db(move |store| store.end_sessions_of(account)).await?;
                tracing::info!(ended, "a rotated key ended its account's sessions");
                return Err(Refusal::new(
                    ErrorCode::Unauthenticated,
                    "the account's key changed: sign in again",
                ));
            }
            if kept == Some(true) {
                let owned = token.to_owned();
                self.db(move |store| store.renew_session(&owned, now, now + SESSION_TTL_S))
                    .await?;
            }
        }
        self.seen(session.account).await?;
        Ok(Player {
            account: session.account,
            public_key: session.public_key,
            token: token.to_owned(),
        })
    }
}

impl FromRequestParts<Social> for Player {
    type Rejection = Refusal;

    async fn from_request_parts(parts: &mut Parts, social: &Social) -> Result<Player, Refusal> {
        let token = bearer(parts)
            .ok_or_else(|| Refusal::new(ErrorCode::Unauthenticated, "no bearer token: sign in"))?
            .to_owned();
        social.player(&token).await
    }
}

/// A route open to guests (the World's pages): no bearer header is a guest, a header names an open session or is refused.
impl OptionalFromRequestParts<Social> for Player {
    type Rejection = Refusal;

    async fn from_request_parts(parts: &mut Parts, social: &Social) -> Result<Option<Player>, Refusal> {
        match bearer(parts).map(str::to_owned) {
            None => Ok(None),
            Some(token) => social.player(&token).await.map(Some),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_is_64_random_hex_digits() {
        let (a, b) = (new_token().unwrap(), new_token().unwrap());
        assert!(well_formed(&a) && well_formed(&b));
        assert_ne!(a, b);
        assert!(!well_formed(&a.to_uppercase()) && !well_formed(&a[1..]));
    }
}
