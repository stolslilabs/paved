//! The golden answers of the read API (#1226): `tests/differential/api/*.json` holds, for each group, a database (a
//! scenario of `tests/differential/` replayed, or none: a fresh indexer, still loading), a server's options, and requests
//! with the TypeScript server's answers (`packages/indexer/src/golden.test.ts` records them). This server is started
//! the same way, asked the same requests byte for byte over a socket, and must give the same status, the same headers
//! a client reads and the same body, byte for byte. The tables the Rust store does not fill yet (`common::PORTED`) are
//! taken from the scenario's TypeScript dump, so both servers read the same rows.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

use paved_chain::fake::FakeNode;
use paved_indexer::api::{Api, Options, router};
use paved_indexer::follow::Indexer;
use paved_indexer::names::{Clocks, Limits, Lookup, Resolver};
use paved_indexer::store::Store;
use rusqlite::{Connection, OpenFlags};
use serde_json::{Map, Value, json};

/// The headers of an answer a client reads (the recorder's `HEADERS`).
const HEADERS: &[&str] = &[
    "content-type",
    "cache-control",
    "vary",
    "access-control-allow-origin",
    "access-control-expose-headers",
    "retry-after",
];

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// A database file of its own in the temporary folder, removed when dropped.
struct TempDb(PathBuf);

impl TempDb {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::SeqCst);
        TempDb(std::env::temp_dir().join(format!("paved-api-{}-{n}.sqlite", std::process::id())))
    }
    fn path(&self) -> &str {
        self.0.to_str().unwrap()
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.path()));
        }
    }
}

/// The indexer of a group: its scenario replayed, or a fresh one that never stepped.
async fn indexer(scenario: &Value, db: &TempDb) -> (Indexer, FakeNode) {
    match scenario.as_str() {
        Some(file) => {
            let path = root().join("crates/indexer/tests/differential").join(file);
            let text = std::fs::read_to_string(&path).unwrap();
            let replayed = common::replay(&serde_json::from_str(&text).unwrap(), db.path()).await;
            common::load_unported(&path, db.path());
            replayed
        }
        None => {
            let node = FakeNode::start(1).await;
            let store = Store::open(db.path(), false).unwrap();
            let fresh = json!({ "options": { "depth": 1000 } });
            let indexer = Indexer::new(
                common::chain(&node, &fresh),
                store,
                &common::config(&fresh),
                common::options(&fresh),
            )
            .unwrap();
            (indexer, node)
        }
    }
}

/// Sends `request` as it is written (method, raw target, headers) and reads the answer: status, the headers of
/// `HEADERS`, the body.
fn send(addr: SocketAddr, request: &Value) -> Value {
    let mut stream = TcpStream::connect(addr).unwrap();
    let method = request["method"].as_str().unwrap_or("GET");
    let mut text = format!(
        "{method} {} HTTP/1.1\r\nhost: {addr}\r\nconnection: close\r\n",
        request["target"].as_str().unwrap()
    );
    for (name, value) in request["headers"].as_object().into_iter().flatten() {
        text.push_str(&format!("{name}: {}\r\n", value.as_str().unwrap()));
    }
    text.push_str("\r\n");
    stream.write_all(text.as_bytes()).unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    let (head, body) = answer.split_once("\r\n\r\n").unwrap();
    let mut lines = head.lines();
    let status: u16 = lines.next().unwrap().split(' ').nth(1).unwrap().parse().unwrap();
    let mut headers = Map::new();
    for line in lines {
        let (name, value) = line.split_once(':').unwrap();
        let name = name.trim().to_lowercase();
        assert_ne!(name, "transfer-encoding", "a whole body has a length");
        if HEADERS.contains(&name.as_str()) {
            headers.insert(name, value.trim().into());
        }
    }
    // The recorder lists the headers in its own order; the order of headers means nothing in HTTP.
    let mut ordered = Map::new();
    for name in HEADERS {
        if let Some(value) = headers.remove(*name) {
            ordered.insert((*name).to_owned(), value);
        }
    }
    json!({ "status": status, "headers": ordered, "body": body })
}

fn now_ms() -> i64 {
    let since = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap();
    i64::try_from(since.as_millis()).unwrap()
}

async fn group_answers(group: &Value) {
    let db = TempDb::new();
    let (indexer, _node) = indexer(&group["scenario"], &db).await;
    let reader = Connection::open_with_flags(db.path(), OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let server = &group["server"];
    let options = Options {
        allowed_origins: server["origins"]
            .as_array()
            .unwrap()
            .iter()
            .map(|o| o.as_str().unwrap().to_owned())
            .collect(),
        rate: server["rate"].as_f64().unwrap(),
        burst: server["burst"].as_f64().unwrap(),
    };
    let mut api = Api::new(indexer.serving(), reader, &options);
    // A names' resolver never flushed, over the group's cached usernames (as the recorder's).
    if let Some(cached) = server["names"].as_object() {
        let writer = Connection::open(db.path()).unwrap();
        for (address, name) in cached {
            writer
                .execute(
                    "INSERT INTO names (address, name, checked_at) VALUES (?, ?, ?)",
                    rusqlite::params![address, name.as_str(), now_ms()],
                )
                .unwrap();
        }
        let never: Lookup = Arc::new(|_| Box::pin(std::future::pending()));
        api = api.with_names(Arc::new(Resolver::new(
            writer,
            never,
            Limits::default(),
            Clocks::default(),
        )));
    }
    let api = Arc::new(api);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let serving = tokio::spawn(
        axum::serve(
            listener,
            router(api).into_make_service_with_connect_info::<SocketAddr>(),
        )
        .into_future(),
    );
    let exchanges = group["exchanges"].as_array().unwrap().clone();
    let about = group["about"].as_str().unwrap().to_owned();
    tokio::task::spawn_blocking(move || {
        for exchange in exchanges {
            let answer = send(addr, &exchange["request"]);
            let expected = &exchange["answer"];
            // Headers compared as sets: the recorder keeps Node's order.
            assert_eq!(answer["status"], expected["status"], "{about}\n{}", exchange["request"]);
            assert_eq!(answer["body"], expected["body"], "{about}\n{}", exchange["request"]);
            let set = |headers: &Value| {
                let mut list: Vec<(String, String)> = headers
                    .as_object()
                    .unwrap()
                    .iter()
                    .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_owned()))
                    .collect();
                list.sort();
                list
            };
            assert_eq!(
                set(&answer["headers"]),
                set(&expected["headers"]),
                "{about}\n{}",
                exchange["request"]
            );
        }
    })
    .await
    .unwrap();
    serving.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn every_golden_answer_is_the_typescript_servers() {
    let dir = root().join("crates/indexer/tests/differential/api");
    let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|e| e == "json"))
        .collect();
    files.sort();
    assert!(!files.is_empty(), "no golden answers in {}", dir.display());
    for file in files {
        let recorded: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        for group in recorded["groups"].as_array().unwrap() {
            group_answers(group).await;
        }
    }
}
