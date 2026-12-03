//! The social service's frame over HTTP (#1231): `GET /v1/config` equals the fixture generated from game-core, the bearer
//! authentication, a session's end at its expiry, its renewal, and a restart that keeps it.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use paved_protocol::Felt;
use paved_protocol::wire::social::{ErrorCode, SocialConfig, SocialError};
use paved_social::rules::{SESSION_TTL_S, WORD_LIST_VERSION};
use paved_social::store::Store;
use paved_social::{Social, routes};
use serde_json::Value;

const START: u64 = 1_800_000_000;

/// A fresh database file in the system's temporary folder, removed with its WAL files when dropped.
struct TempFile(PathBuf);

impl TempFile {
    fn new(name: &str) -> TempFile {
        let file =
            TempFile(std::env::temp_dir().join(format!("paved-social-frame-{}-{name}.sqlite", std::process::id())));
        file.remove();
        file
    }

    fn remove(&self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0.display()));
        }
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        self.remove();
    }
}

/// The service on `file`, served on a free port, its clock the test's.
struct Server {
    runtime: tokio::runtime::Runtime,
    addr: SocketAddr,
    social: Social,
    clock: Arc<AtomicU64>,
}

impl Server {
    fn start(file: &TempFile, clock: Arc<AtomicU64>) -> Server {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let read = Arc::clone(&clock);
        let social = Social::new(Store::open(&file.0).unwrap(), move || read.load(Ordering::SeqCst));
        let router = axum::Router::new().nest("/v1", routes(social.clone()));
        let listener = runtime.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
        let addr = listener.local_addr().unwrap();
        runtime.spawn(async move { axum::serve(listener, router).await });
        Server {
            runtime,
            addr,
            social,
            clock,
        }
    }

    /// The status and the body of a request, with `token` as its bearer header.
    fn request(&self, method: &str, path: &str, token: Option<&str>) -> (u16, String) {
        let mut stream = TcpStream::connect(self.addr).unwrap();
        let auth = token
            .map(|t| format!("Authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        write!(
            stream,
            "{method} {path} HTTP/1.1\r\nHost: test\r\n{auth}Content-Length: 0\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut answer = String::new();
        stream.read_to_string(&mut answer).unwrap();
        let status = answer[9..12].parse().unwrap();
        let (head, body) = answer.split_once("\r\n\r\n").unwrap();
        if !body.is_empty() {
            assert!(head.to_lowercase().contains("content-type: application/json"), "{head}");
        }
        let body = body.to_owned();
        (status, body)
    }

    fn session(&self, account: Felt, key: Felt) -> String {
        self.runtime
            .block_on(self.social.start_session(account, key))
            .unwrap()
            .token
    }

    fn at(&self, now: u64) {
        self.clock.store(now, Ordering::SeqCst);
    }
}

fn refused(answer: (u16, String)) -> (u16, ErrorCode) {
    let error: SocialError = serde_json::from_str(&answer.1).unwrap_or_else(|_| panic!("a SocialError: {}", answer.1));
    (answer.0, error.code)
}

#[test]
fn config_equals_the_fixture_generated_from_game_core() {
    let file = TempFile::new("config");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (status, body) = server.request("GET", "/v1/config", None);
    assert_eq!(status, 200);
    let served: SocialConfig = serde_json::from_str(&body).unwrap();
    assert_eq!(served.word_list_version, WORD_LIST_VERSION);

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

    // Used within the minute: not rewritten; used after: renewed for a day from then.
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
