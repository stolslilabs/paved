//! The load measure's Rust side (#1226, `scripts/services/load.sh`): the read API (`Api`, `router`, as the binary serves
//! it) over the database `<file>` the TypeScript side saved, at its tip, one read-only connection per core as
//! `service.rs` opens them. `load_serve <file> <port>`.
// A measuring tool: a bad argument or a broken connection ends it with a panic.
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout, clippy::print_stderr)]
use std::net::SocketAddr;
use std::sync::Arc;

use paved_chain::reader::Header;
use paved_indexer::api::{Api, Options, router};
use paved_indexer::follow::{Serving, Status};
use rusqlite::{Connection, OpenFlags};

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let db = Connection::open_with_flags(&args[1], OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let tip = db
        .query_row(
            "SELECT number, hash, parent, commitments, timestamp FROM blocks ORDER BY number DESC LIMIT 1",
            [],
            |r| {
                Ok(Header {
                    number: r.get::<_, i64>(0)? as u64,
                    hash: r.get(1)?,
                    parent: r.get(2)?,
                    commitments: r.get(3)?,
                    timestamp: r.get::<_, i64>(4)? as u64,
                })
            },
        )
        .unwrap();
    let serving = Serving {
        status: Status::Ok,
        reason: String::new(),
        chain_tip: Some(tip.number),
        served: Some(tip),
        rewinds: 0,
    };
    let (_keep, receiver) = tokio::sync::watch::channel(serving);
    // One read-only connection per core, as the service opens them.
    let mut api = Api::new(
        receiver,
        db,
        &Options {
            allowed_origins: vec![],
            rate: 0.0,
            burst: 20.0,
        },
    );
    for _ in 1..std::thread::available_parallelism().map_or(1, usize::from) {
        api = api.with_reader(Connection::open_with_flags(&args[1], OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap());
    }
    let api = Arc::new(api);
    let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{}", args[2]))
        .await
        .unwrap();
    println!("listening {}", listener.local_addr().unwrap());
    axum::serve(
        listener,
        router(api).into_make_service_with_connect_info::<SocketAddr>(),
    )
    .await
    .unwrap();
}
