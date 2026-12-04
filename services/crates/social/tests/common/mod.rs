//! The social service's tests' harness: a database file, the chain's accounts and the indexer's levels as the tests
//! set them, and the service served on a free port with the test's clock.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used, dead_code)]

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use paved_protocol::wire::social::{ErrorCode, SocialError};
use paved_protocol::{Felt, Signature, short_string, verify};
use paved_social::accounts::{Accounts, Answer};
use paved_social::levels::{Facts, FactsAnswer, LevelAnswer, Levels};
use paved_social::store::Store;
use paved_social::{LoginSetup, Social, WorldSetup, routes};

pub const START: u64 = 1_800_000_000;

/// A fresh database file in the system's temporary folder, removed with its WAL files when dropped.
pub struct TempFile(pub PathBuf);

impl TempFile {
    pub fn new(name: &str) -> TempFile {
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

/// The deployed accounts and their keys, as the tests set them; each judges a signature as OpenZeppelin's account does.
/// `rotation` is a key set right after the next key is read (a rotation between a login's two calls); `down` makes the
/// node fail every key read. An account of key 0 tells no key, and its contract takes any signature.
#[derive(Default)]
pub struct Chain(
    pub Mutex<HashMap<Felt, Felt>>,
    pub Mutex<Option<(Felt, Felt)>>,
    pub AtomicBool,
);

impl Chain {
    pub fn key(&self, account: Felt) -> Option<Felt> {
        self.0.lock().unwrap().get(&account).copied()
    }
}

impl Accounts for Chain {
    fn is_valid_signature(&self, account: Felt, hash: Felt, signature: Signature) -> Answer<'_, bool> {
        let key = self.key(account);
        Box::pin(async move { Ok(key.map(|key| key == Felt::ZERO || verify(key, hash, &signature))) })
    }

    fn public_key(&self, account: Felt) -> Answer<'_, Felt> {
        let key = self.key(account);
        if let Some((account, key)) = self.1.lock().unwrap().take() {
            self.0.lock().unwrap().insert(account, key);
        }
        let down = self.2.load(Ordering::SeqCst);
        Box::pin(async move {
            if down {
                return Err(paved_chain::Error::Transport {
                    method: "starknet_call",
                    kind: "connect",
                });
            }
            Ok(key)
        })
    }
}

/// The login's origin and chain: those of the fixture's signed `Login`.
pub const ORIGIN: &str = "https://social.paved.gg";

pub fn chain_id() -> Felt {
    short_string("SN_SEPOLIA").unwrap()
}

/// The indexer's levels, as the tests set them (1 for a player with none, as the indexer's); `down` fails every read and
/// `reads` counts them; then the names (a player the indexer knows has a name or a level) and its head.
#[derive(Default)]
pub struct Indexer(
    pub Mutex<HashMap<Felt, u64>>,
    pub AtomicBool,
    pub AtomicU64,
    pub Mutex<HashMap<Felt, String>>,
    pub AtomicU64,
);

impl Levels for Indexer {
    fn level(&self, account: Felt) -> LevelAnswer<'_> {
        self.2.fetch_add(1, Ordering::SeqCst);
        let answer = match self.1.load(Ordering::SeqCst) {
            true => Err("the indexer is down".into()),
            false => Ok(self.0.lock().unwrap().get(&account).copied().unwrap_or(1)),
        };
        Box::pin(async move { answer })
    }

    fn facts(&self, account: Felt) -> FactsAnswer<'_> {
        let name = self.3.lock().unwrap().get(&account).cloned();
        let level = self.0.lock().unwrap().get(&account).copied();
        let known = name.is_some() || level.is_some();
        let head = self.4.load(Ordering::SeqCst);
        let level = self.level(account);
        Box::pin(async move {
            let level = if known { level.await? } else { 0 };
            Ok(Facts {
                head,
                known,
                name,
                level,
            })
        })
    }
}

/// The service on `file`, served on a free port, its clock the test's.
pub struct Server {
    pub runtime: tokio::runtime::Runtime,
    pub addr: SocketAddr,
    pub social: Social,
    pub clock: Arc<AtomicU64>,
    pub chain: Arc<Chain>,
    pub indexer: Arc<Indexer>,
}

impl Server {
    pub fn start(file: &TempFile, clock: Arc<AtomicU64>) -> Server {
        Server::with_words(file, clock, Vec::new())
    }

    /// The same, the World's word list `words`.
    pub fn with_words(file: &TempFile, clock: Arc<AtomicU64>, words: Vec<String>) -> Server {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let read = Arc::clone(&clock);
        let chain = Arc::new(Chain::default());
        let login = LoginSetup {
            origin: ORIGIN.into(),
            chain_id: chain_id(),
            accounts: chain.clone(),
        };
        let indexer = Arc::new(Indexer::default());
        let world = WorldSetup {
            levels: indexer.clone(),
            words,
        };
        let social = Social::new(Store::open(&file.0).unwrap(), login, world, move || {
            read.load(Ordering::SeqCst)
        });
        let router = axum::Router::new().nest("/v1", routes(social.clone()));
        let listener = runtime.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
        let addr = listener.local_addr().unwrap();
        let app = router.into_make_service_with_connect_info::<SocketAddr>();
        runtime.spawn(async move { axum::serve(listener, app).await });
        Server {
            runtime,
            addr,
            social,
            clock,
            chain,
            indexer,
        }
    }

    /// The status and the body of a request, with `token` as its bearer header.
    pub fn request(&self, method: &str, path: &str, token: Option<&str>) -> (u16, String) {
        self.send(method, path, token, "")
    }

    /// The same, with a body.
    pub fn send(&self, method: &str, path: &str, token: Option<&str>, body: &str) -> (u16, String) {
        let mut stream = TcpStream::connect(self.addr).unwrap();
        let auth = token
            .map(|t| format!("Authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        write!(
            stream,
            "{method} {path} HTTP/1.1\r\nHost: test\r\n{auth}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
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

    pub fn session(&self, account: Felt, key: Felt) -> String {
        self.runtime
            .block_on(self.social.start_session(account, key))
            .unwrap()
            .token
    }

    pub fn at(&self, now: u64) {
        self.clock.store(now, Ordering::SeqCst);
    }
}

pub fn refused(answer: (u16, String)) -> (u16, ErrorCode) {
    let error: SocialError = serde_json::from_str(&answer.1).unwrap_or_else(|_| panic!("a SocialError: {}", answer.1));
    (answer.0, error.code)
}
