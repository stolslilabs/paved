//! The login by a signed challenge (`social.md` 5.3, #1231): `POST /v1/session/challenge` gives a random nonce bound to
//! the service's origin, for 5 minutes; the player's key signs it as SNIP-12 (`'Paved Social'`, the chain's id) and
//! `POST /v1/session` trades it, once, for a session. A deployed account judges the signature itself
//! (`is_valid_signature`, one RPC call) and tells its key; an account not deployed yet sends its key, which must make both
//! the signature and the account's counterfactual address.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;

use axum::extract::{ConnectInfo, FromRequestParts, State};
use axum::http::StatusCode;
use axum::http::request::Parts;
use axum::response::Response;
use paved_protocol::wire::social::{ErrorCode, LoginChallenge, LoginRequest, Session};
use paved_protocol::{Felt, Login, Signature, TypedMessage, account_address, verify};

use crate::Social;
use crate::accounts::Accounts;
use crate::limits::{Limit, Rule, Subject};
use crate::refusal::{Refusal, json};
use crate::rules::CHALLENGE_TTL_S;

/// The login's routes, both counted per client address: a challenge is a write, a session one RPC call or two.
pub const LOGIN_PER_ADDRESS: Limit = Limit {
    name: "login",
    rule: Rule::Window { max: 20, period_s: 60 },
};

/// What a login is checked against: the origin its challenge names (the service's own, as clients reach it), the chain
/// its signature is for, and the accounts on that chain; with the `Guild` contract's address the guilds' signed
/// messages must name (`None` on a deployment with no guilds: they are refused).
pub struct LoginSetup {
    pub origin: String,
    pub chain_id: Felt,
    pub accounts: Arc<dyn Accounts>,
    pub guild: Option<Felt>,
}

/// A random nonce, below 2^251 (a felt starknet.js signs as is).
fn new_nonce() -> Result<Felt, getrandom::Error> {
    let mut bytes = [0u8; 32];
    getrandom::getrandom(&mut bytes)?;
    bytes[0] &= 0x07;
    Ok(Felt::from_bytes_be(&bytes))
}

/// The client address a request is counted under: the socket's peer, or, from a proxy on this machine (a loopback
/// peer), the right-most `X-Forwarded-For` entry, the one that proxy appended (as the indexer's `client_address`).
pub struct Client(pub IpAddr);

impl<S: Send + Sync> FromRequestParts<S> for Client {
    type Rejection = Refusal;

    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Client, Refusal> {
        let peer = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED), |ConnectInfo(addr)| addr.ip());
        let forwarded = || {
            let last = parts.headers.get_all("x-forwarded-for").iter().next_back()?;
            last.to_str().ok()?.rsplit(',').next()?.trim().parse().ok()
        };
        Ok(Client(if peer.is_loopback() {
            forwarded().unwrap_or(peer)
        } else {
            peer
        }))
    }
}

impl Social {
    fn limit(&self, client: &Client) -> Result<(), Refusal> {
        let subject = Subject::Address(client.0);
        self.limits()
            .check(LOGIN_PER_ADDRESS, subject, self.now())
            .map_err(|exceeded| Refusal::limited(ErrorCode::RateLimited, exceeded))
    }

    /// A new challenge, kept until it is taken or expires.
    pub async fn challenge(&self) -> Result<LoginChallenge, Refusal> {
        let setup = &self.inner.login;
        let nonce = new_nonce().map_err(|e| Refusal::internal(&e))?;
        let now = self.now();
        let challenge = Login {
            origin: setup.origin.clone(),
            nonce,
            expiry: now + CHALLENGE_TTL_S,
        };
        let (origin, expiry) = (challenge.origin.clone(), challenge.expiry);
        self.db(move |store| store.create_challenge(nonce, &origin, now, expiry))
            .await?;
        Ok(LoginChallenge {
            chain_id: setup.chain_id,
            challenge,
        })
    }

    /// The session of a signed challenge: its chain, its origin and its expiry checked, then the challenge taken (once,
    /// whatever the signature), then the signature.
    pub async fn login(&self, request: LoginRequest) -> Result<Session, Refusal> {
        let setup = &self.inner.login;
        let LoginRequest {
            account,
            chain_id,
            challenge,
            signature,
            public_key,
        } = request;
        if chain_id != setup.chain_id {
            return Err(Refusal::new(ErrorCode::WrongChain, "signed for another chain"));
        }
        if challenge.origin != setup.origin {
            return Err(Refusal::new(ErrorCode::WrongOrigin, "a challenge of another origin"));
        }
        let now = self.now();
        if challenge.expiry <= now {
            return Err(Refusal::new(
                ErrorCode::ChallengeExpired,
                "the challenge expired: ask another",
            ));
        }
        let hash = challenge.message_hash(chain_id, account);
        let Login { origin, nonce, expiry } = challenge;
        if !self
            .db(move |store| store.take_challenge(nonce, &origin, expiry, now))
            .await?
        {
            return Err(Refusal::new(
                ErrorCode::ChallengeUnknown,
                "no such challenge, or it was used",
            ));
        }
        let key = self.signer_key(account, hash, signature, public_key).await?;
        self.start_session(account, key).await
    }

    /// The key of `account` once `signature` over `hash` is its own. A deployed account's key is read first and must
    /// make the signature itself, besides the contract's `is_valid_signature`: the key a session keeps is the one that
    /// signed, whatever rotation falls between the two calls (each on the latest block). An account that tells no key
    /// (0, another class than OpenZeppelin's) is judged by its contract alone.
    async fn signer_key(
        &self,
        account: Felt,
        hash: Felt,
        signature: Signature,
        public_key: Option<Felt>,
    ) -> Result<Felt, Refusal> {
        let accounts = &self.inner.login.accounts;
        let bad = || Refusal::new(ErrorCode::BadSignature, "the signature is not the account's");
        let Some(key) = accounts.public_key(account).await.map_err(unavailable)? else {
            // Not deployed: the key sent must make both the signature and the account's counterfactual address.
            return match public_key {
                Some(key) if account_address(key) == account && verify(key, hash, &signature) => Ok(key),
                _ => Err(bad()),
            };
        };
        if key != Felt::ZERO && !verify(key, hash, &signature) {
            return Err(bad());
        }
        match accounts
            .is_valid_signature(account, hash, signature)
            .await
            .map_err(unavailable)?
        {
            Some(true) => Ok(key),
            _ => Err(bad()),
        }
    }

    /// Whether `account`'s key is still `key` on the chain: `Some(false)` after a rotation, `None` when the node does
    /// not answer (the session is then not renewed: it keeps its expiry, and the next use asks again). An account still
    /// undeployed keeps the key it signed in with.
    pub(crate) async fn key_kept(&self, account: Felt, key: Felt) -> Option<bool> {
        match self.inner.login.accounts.public_key(account).await {
            Ok(Some(now)) => Some(now == key),
            Ok(None) => Some(true),
            Err(e) => {
                tracing::warn!(error = %e, "the key's check at renewal failed: the session is not renewed");
                None
            }
        }
    }
}

pub(crate) fn unavailable(e: paved_chain::Error) -> Refusal {
    tracing::warn!(error = %e, "a login's check failed on the node");
    Refusal::new(ErrorCode::ChainUnavailable, "the chain cannot be read: try again later")
}

/// `POST /v1/session/challenge`.
pub async fn challenge(State(social): State<Social>, client: Client) -> Result<Response, Refusal> {
    social.limit(&client)?;
    let body = serde_json::to_string(&social.challenge().await?).map_err(|e| Refusal::internal(&e))?;
    Ok(json(StatusCode::OK, body))
}

/// `POST /v1/session`: a `LoginRequest`, answered with a `Session`.
pub async fn session(State(social): State<Social>, client: Client, body: String) -> Result<Response, Refusal> {
    social.limit(&client)?;
    let request: LoginRequest =
        serde_json::from_str(&body).map_err(|_| Refusal::new(ErrorCode::Invalid, "not a login request"))?;
    let account = request.account;
    let body = serde_json::to_string(&social.login(request).await?).map_err(|e| Refusal::internal(&e))?;
    // The player's facts are read now, so that the search and the ranking know their name and level.
    let read = social.clone();
    tokio::spawn(async move { read.facts(account).await.ok() });
    Ok(json(StatusCode::OK, body))
}
