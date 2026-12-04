//! The social service's frame over HTTP (#1231): `GET /v1/config` equals the fixture generated from game-core, the bearer
//! authentication, a session's end at its expiry, its renewal, and a restart that keeps it; the login by a signed
//! challenge (part 2), replayed from `services/fixtures/typed-data.json`'s signed `Login`, and a key's rotation.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{ORIGIN, START, Server, TempFile, chain_id, refused};
use paved_protocol::Felt;
use paved_protocol::wire::social::{ErrorCode, LoginChallenge, Session, SocialConfig};
use paved_social::rules::{CHALLENGE_TTL_S, SESSION_RENEW_EVERY_S, SESSION_TTL_S};
use serde_json::{Value, json};

#[test]
fn config_equals_the_fixture_generated_from_game_core() {
    let file = TempFile::new("config");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (status, body) = server.request("GET", "/v1/config", None);
    assert_eq!(status, 200);
    let served: SocialConfig = serde_json::from_str(&body).unwrap();
    assert_eq!(served.word_list_version, 0, "no list served");

    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/social-rules.json")).unwrap();
    let mut served: Value = serde_json::from_str(&body).unwrap();
    served.as_object_mut().unwrap().remove("word_list_version");
    assert_eq!(
        served, fixture["config"],
        "regenerate the fixture or change rules.rs: they differ"
    );
}

/// Each case is a figure as game-core's refusal function draws it, with the refusal's code: the bound is the figure the
/// service serves, and the code one of `protocol`'s (the codes the service answers).
#[test]
fn each_refusal_case_of_the_fixture_is_a_served_figure_and_a_shared_code() {
    let file = TempFile::new("cases");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let served: Value = serde_json::from_str(&server.request("GET", "/v1/config", None).1).unwrap();
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/social-rules.json")).unwrap();
    let cases = fixture["cases"].as_array().unwrap();
    assert_eq!(cases.len(), 21);
    for case in cases {
        let figure = case["figure"].as_str().unwrap();
        let value = figure.split('.').fold(&served, |v, key| &v[key]);
        assert_eq!(
            value, &case["bound"],
            "{figure}: {} draws it otherwise",
            case["function"]
        );
        let code: Result<ErrorCode, _> = serde_json::from_value(case["code"].clone());
        assert!(code.is_ok(), "{figure}: {} is not a code of protocol's", case["code"]);
    }
}

#[test]
fn a_route_needing_a_session_refuses_without_one() {
    let file = TempFile::new("auth");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let unauthenticated = (401, ErrorCode::Unauthenticated);
    assert_eq!(refused(server.request("POST", "/v1/logout", None)), unauthenticated);
    let unknown = "ab".repeat(32);
    assert_eq!(
        refused(server.request("POST", "/v1/logout", Some(&unknown))),
        unauthenticated
    );
    assert_eq!(
        refused(server.request("POST", "/v1/logout", Some("not-a-token"))),
        unauthenticated
    );
    assert_eq!(
        refused(server.request("GET", "/v1/nothing", None)),
        (404, ErrorCode::NotFound)
    );
    // A method a route does not take: a refusal too, with its 405.
    assert_eq!(
        refused(server.request("GET", "/v1/logout", None)),
        (405, ErrorCode::Invalid)
    );
    assert_eq!(
        refused(server.request("POST", "/v1/config", None)),
        (405, ErrorCode::Invalid)
    );
}

#[test]
fn a_session_authenticates_until_its_expiry_and_is_renewed_while_used() {
    let file = TempFile::new("expiry");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (account, key) = (Felt::from(0xa11ceu32), Felt::from(0x4e7u32));
    let token = server.session(account, key);
    let player = |s: &Server| s.runtime.block_on(s.social.player(&token));
    assert_eq!(player(&server).unwrap().account, account);
    let expires = |s: &Server| {
        s.runtime
            .block_on(s.social.db({
                let token = token.clone();
                move |store| store.session(&token, 0)
            }))
            .unwrap()
            .map(|s| s.expires_at)
    };
    assert_eq!(expires(&server), Some(START + SESSION_TTL_S));

    // Used within the renewal's interval: not rewritten; used after: renewed for a day from then.
    server.at(START + 30);
    player(&server).unwrap();
    assert_eq!(expires(&server), Some(START + SESSION_TTL_S));
    server.at(START + 3_600);
    player(&server).unwrap();
    assert_eq!(expires(&server), Some(START + 3_600 + SESSION_TTL_S));

    // Unused for a day: ended.
    server.at(START + 3_600 + SESSION_TTL_S);
    assert_eq!(
        refused(server.request("POST", "/v1/logout", Some(&token))),
        (401, ErrorCode::Unauthenticated)
    );
}

#[test]
fn a_restart_keeps_the_sessions_and_logout_ends_one() {
    let file = TempFile::new("restart");
    let clock = Arc::new(AtomicU64::new(START));
    let server = Server::start(&file, Arc::clone(&clock));
    let token = server.session(Felt::ONE, Felt::TWO);
    let other = server.session(Felt::ONE, Felt::TWO);
    drop(server);

    let server = Server::start(&file, clock);
    server.at(START + 10);
    assert_eq!(server.request("POST", "/v1/logout", Some(&token)), (204, String::new()));
    assert_eq!(
        refused(server.request("POST", "/v1/logout", Some(&token))),
        (401, ErrorCode::Unauthenticated)
    );
    // The player's other session is untouched.
    assert_eq!(server.request("POST", "/v1/logout", Some(&other)).0, 204);
}

/// The fixture's signed `Login` (key 0, `SN_SEPOLIA`) as a `POST /v1/session` body, the key sent or not; and the time
/// its challenge is given at, `CHALLENGE_TTL_S` before its expiry.
fn signed(with_key: bool) -> (Value, u64) {
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/typed-data.json")).unwrap();
    let (vector, key) = (&fixture["vectors"][0], &fixture["keys"][0]);
    assert_eq!(vector["typedData"]["primaryType"], "Login");
    let message = &vector["typedData"]["message"];
    let mut body = json!({
        "account": key["address"],
        "chain_id": chain_id().to_hex_string(),
        "challenge": message,
        "signature": vector["signature"],
    });
    if with_key {
        body["public_key"] = key["publicKey"].clone();
    }
    let expiry: u64 = message["expiry"].as_str().unwrap().parse().unwrap();
    (body, expiry - CHALLENGE_TTL_S)
}

fn felt(value: &Value) -> Felt {
    Felt::from_hex(value.as_str().unwrap()).unwrap()
}

impl Server {
    /// Gives the challenge of `body` (as `POST /v1/session/challenge` would have, with its nonce), again if it is still
    /// there.
    fn give(&self, body: &Value, at: u64) {
        let nonce = felt(&body["challenge"]["nonce"]);
        let expiry = at + CHALLENGE_TTL_S;
        self.runtime
            .block_on(self.social.db(move |store| {
                store.take_challenge(nonce, ORIGIN, expiry, at)?;
                store.create_challenge(nonce, ORIGIN, at, expiry)
            }))
            .unwrap();
    }

    fn login(&self, body: &Value) -> (u16, String) {
        self.send("POST", "/v1/session", None, &body.to_string())
    }
}

#[test]
fn a_challenge_is_random_names_the_origin_and_the_chain_and_expires_in_5_minutes() {
    let file = TempFile::new("challenge");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let ask = || {
        let (status, body) = server.request("POST", "/v1/session/challenge", None);
        assert_eq!(status, 200, "{body}");
        serde_json::from_str::<LoginChallenge>(&body).unwrap()
    };
    let (a, b) = (ask(), ask());
    assert_eq!((a.chain_id, a.challenge.origin.as_str()), (chain_id(), ORIGIN));
    assert_eq!(a.challenge.expiry, START + CHALLENGE_TTL_S);
    assert_ne!(a.challenge.nonce, b.challenge.nonce);
    assert!(a.challenge.nonce < Felt::from(2u8).pow(251u32));
    // The login's routes are counted per client address: 20 a minute.
    for _ in 2..20 {
        ask();
    }
    assert_eq!(
        refused(server.request("POST", "/v1/session/challenge", None)),
        (429, ErrorCode::RateLimited)
    );
}

#[test]
fn an_undeployed_accounts_signed_challenge_gives_a_session_once() {
    let file = TempFile::new("login");
    let (body, at) = signed(true);
    let server = Server::start(&file, Arc::new(AtomicU64::new(at)));
    server.give(&body, at);
    let (status, answer) = server.login(&body);
    assert_eq!(status, 200, "{answer}");
    let session: Session = serde_json::from_str(&answer).unwrap();
    assert_eq!(session.expires_at, at + SESSION_TTL_S);
    let player = server.runtime.block_on(server.social.player(&session.token)).unwrap();
    assert_eq!(
        (player.account, player.public_key),
        (felt(&body["account"]), felt(&body["public_key"]))
    );
    // Replayed: the challenge was taken.
    assert_eq!(refused(server.login(&body)), (401, ErrorCode::ChallengeUnknown));
}

#[test]
fn a_challenge_expired_replayed_of_another_origin_or_chain_or_badly_signed_is_refused_with_its_code() {
    let file = TempFile::new("refusals");
    let (body, at) = signed(true);
    let server = Server::start(&file, Arc::new(AtomicU64::new(at)));
    let with = |change: &dyn Fn(&mut Value)| {
        let mut changed = body.clone();
        change(&mut changed);
        server.give(&body, at);
        refused(server.login(&changed))
    };
    let other_chain = Felt::from(0x50415645445f4c33u64).to_hex_string();
    assert_eq!(
        with(&|b| b["chain_id"] = json!(other_chain)),
        (400, ErrorCode::WrongChain)
    );
    assert_eq!(
        with(&|b| b["challenge"]["origin"] = json!("https://elsewhere.example")),
        (400, ErrorCode::WrongOrigin)
    );
    // An undeployed account's key that does not give its address, or no key at all.
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/typed-data.json")).unwrap();
    let other_key = fixture["keys"][1]["publicKey"].clone();
    assert_eq!(
        with(&|b| b["public_key"] = other_key.clone()),
        (401, ErrorCode::BadSignature)
    );
    assert_eq!(
        with(&|b| {
            b.as_object_mut().unwrap().remove("public_key");
        }),
        (401, ErrorCode::BadSignature)
    );
    // A signature over another nonce: never given.
    assert_eq!(
        with(&|b| b["challenge"]["nonce"] = json!("0x1")),
        (401, ErrorCode::ChallengeUnknown)
    );
    assert_eq!(
        refused(server.send("POST", "/v1/session", None, "{}")),
        (400, ErrorCode::Invalid)
    );
    // At its expiry.
    server.give(&body, at);
    server.at(at + CHALLENGE_TTL_S);
    assert_eq!(refused(server.login(&body)), (401, ErrorCode::ChallengeExpired));
}

#[test]
fn a_deployed_account_signs_in_through_its_contract_and_a_key_rotation_ends_its_sessions() {
    let file = TempFile::new("deployed");
    let (body, at) = signed(false);
    let server = Server::start(&file, Arc::new(AtomicU64::new(at)));
    let account = felt(&body["account"]);
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/typed-data.json")).unwrap();
    let (key, other) = (
        felt(&fixture["keys"][0]["publicKey"]),
        felt(&fixture["keys"][1]["publicKey"]),
    );

    // Deployed with another key: the contract refuses the signature.
    server.chain.0.lock().unwrap().insert(account, other);
    server.give(&body, at);
    assert_eq!(refused(server.login(&body)), (401, ErrorCode::BadSignature));

    server.chain.0.lock().unwrap().insert(account, key);
    let mut tokens = Vec::new();
    for _ in 0..2 {
        server.give(&body, at);
        let (status, answer) = server.login(&body);
        assert_eq!(status, 200, "{answer}");
        tokens.push(serde_json::from_str::<Session>(&answer).unwrap().token);
    }
    let player = server.runtime.block_on(server.social.player(&tokens[0])).unwrap();
    assert_eq!(player.public_key, key);

    // The key rotates: the next renewal reads it and ends every session of the account.
    server.chain.0.lock().unwrap().insert(account, other);
    server.at(at + SESSION_RENEW_EVERY_S - 1);
    assert!(
        server.runtime.block_on(server.social.player(&tokens[0])).is_ok(),
        "not renewed yet"
    );
    server.at(at + SESSION_RENEW_EVERY_S);
    for token in &tokens {
        assert_eq!(
            refused(server.request("POST", "/v1/logout", Some(token))),
            (401, ErrorCode::Unauthenticated)
        );
    }
}

#[test]
fn a_rotation_between_the_logins_two_calls_or_a_node_down_at_renewal_keeps_no_session_alive() {
    let file = TempFile::new("races");
    let (body, at) = signed(false);
    let server = Server::start(&file, Arc::new(AtomicU64::new(at)));
    let account = felt(&body["account"]);
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/typed-data.json")).unwrap();
    let (key, other) = (
        felt(&fixture["keys"][0]["publicKey"]),
        felt(&fixture["keys"][1]["publicKey"]),
    );

    // The key is read, then rotates before the contract judges the signature: refused, no session on either key.
    server.chain.0.lock().unwrap().insert(account, key);
    *server.chain.1.lock().unwrap() = Some((account, other));
    server.give(&body, at);
    assert_eq!(refused(server.login(&body)), (401, ErrorCode::BadSignature));
    // Already rotated when the key is read: the new key did not sign.
    server.give(&body, at);
    assert_eq!(refused(server.login(&body)), (401, ErrorCode::BadSignature));

    // A session, then the node fails every key read: never renewed, it ends at its first expiry.
    server.chain.0.lock().unwrap().insert(account, key);
    server.give(&body, at);
    let (status, answer) = server.login(&body);
    assert_eq!(status, 200, "{answer}");
    let token = serde_json::from_str::<Session>(&answer).unwrap().token;
    server.chain.2.store(true, Ordering::SeqCst);
    for step in 1..SESSION_TTL_S / SESSION_RENEW_EVERY_S {
        server.at(at + step * SESSION_RENEW_EVERY_S);
        assert!(server.runtime.block_on(server.social.player(&token)).is_ok());
    }
    server.at(at + SESSION_TTL_S);
    assert_eq!(
        refused(server.request("POST", "/v1/logout", Some(&token))),
        (401, ErrorCode::Unauthenticated)
    );
}
