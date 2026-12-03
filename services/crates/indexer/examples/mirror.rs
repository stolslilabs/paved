//! The crate's read API (`Api::handle`, as the binary serves it) over the database of another indexer: the harness that
//! runs `@paved/chain`'s IndexerClient tests and the devnet scenario, unchanged, against the Rust API
//! (`packages/indexer/test/rust/`). The Rust store does not fill the read tables yet (#1225), so the TypeScript indexer
//! writes them and this process answers every request.
//!
//! `mirror <port> <origins, comma-separated> <rate> <burst> [<head URL> <database>]`. With no head URL, each line on
//! stdin is a state, `{"db", "status", "reason", "served": {number, hash, timestamp} or null, "chain_tip"}`, answered by
//! `ok` once served. With one, the state is polled from that indexer's `/v1/head` every 20 ms, over `<database>`.
//! Prints `listening <address>` first. An API is built for each state (a fresh answer cache).
// A test harness: a bad argument or a broken pipe ends it with a panic.
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout, clippy::print_stderr)]

use std::io::BufRead;
use std::net::SocketAddr;
use std::sync::{Arc, RwLock};
use std::time::Duration;

use axum::extract::Request;
use paved_chain::reader::Header;
use paved_indexer::api::{Api, Options};
use paved_indexer::follow::{Serving, Status};
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};

type Current = Arc<RwLock<Option<Arc<Api>>>>;

fn api_of(state: &Value, options: &Options) -> Result<Api, String> {
    let open = || Connection::open_with_flags(state["db"].as_str().unwrap_or(""), OpenFlags::SQLITE_OPEN_READ_ONLY);
    let status = match state["status"].as_str() {
        Some("ok") => Status::Ok,
        Some("halted") => Status::Halted,
        Some("rewinding") => Status::Rewinding,
        _ => Status::Loading,
    };
    let served = state["served"].as_object().map(|h| Header {
        number: h["number"].as_u64().unwrap_or(0),
        hash: h["hash"].as_str().unwrap_or("0x0").into(),
        parent: "0x0".into(),
        commitments: String::new(),
        timestamp: h["timestamp"].as_u64().unwrap_or(0),
    });
    let serving = Serving {
        status,
        reason: state["reason"].as_str().unwrap_or("").into(),
        served,
        chain_tip: state["chain_tip"].as_i64().and_then(|n| u64::try_from(n).ok()),
        rewinds: 0,
    };
    let (keep, serving) = tokio::sync::watch::channel(serving);
    std::mem::forget(keep);
    let mut api = Api::new(serving, open().map_err(|e| e.to_string())?, options);
    for _ in 1..4 {
        api = api.with_reader(open().map_err(|e| e.to_string())?);
    }
    Ok(api)
}

/// The state behind a `/v1/head` answer: the served block, the status and its reason, the chain's tip.
fn state_of(head: &Value, db: &str) -> Value {
    let served = &head["head"];
    let tip = match (served["number"].as_i64(), head["behind"].as_i64()) {
        (Some(number), Some(behind)) => Some(number + behind),
        _ => None,
    };
    json!({ "db": db, "status": head["status"], "reason": head["reason"], "served": served, "chain_tip": tip })
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let options = Options {
        allowed_origins: args[1].split(',').filter(|o| !o.is_empty()).map(String::from).collect(),
        rate: args[2].parse().unwrap(),
        burst: args[3].parse().unwrap(),
    };
    let current: Current = Arc::default();
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", args[0].parse::<u16>().unwrap()))
        .await
        .unwrap();
    println!("listening {}", listener.local_addr().unwrap());
    let setting = current.clone();
    let set = move |state: &Value| match api_of(state, &options) {
        Ok(api) => *setting.write().unwrap() = Some(Arc::new(api)),
        Err(error) => eprintln!("mirror: {error}"),
    };
    if let (Some(url), Some(db)) = (args.get(4).cloned(), args.get(5).cloned()) {
        tokio::spawn(async move {
            let client = reqwest::Client::new();
            let mut last = Value::Null;
            loop {
                if let Ok(answer) = client.get(format!("{url}/v1/head")).send().await
                    && let Ok(text) = answer.text().await
                    && let Ok(head) = serde_json::from_str::<Value>(&text)
                {
                    let state = state_of(&head, &db);
                    if state != last {
                        set(&state);
                        last = state;
                    }
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        });
    } else {
        std::thread::spawn(move || {
            for line in std::io::stdin().lock().lines() {
                set(&serde_json::from_str(&line.unwrap()).unwrap());
                println!("ok");
            }
            std::process::exit(0);
        });
    }
    let app = axum::Router::new().fallback(move |request: Request| {
        let api = current.read().unwrap().clone();
        async move {
            match api {
                Some(api) => api.handle(&request),
                None => axum::response::IntoResponse::into_response((
                    axum::http::StatusCode::SERVICE_UNAVAILABLE,
                    "mirror: no state yet",
                )),
            }
        }
    });
    axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>())
        .await
        .unwrap();
}
