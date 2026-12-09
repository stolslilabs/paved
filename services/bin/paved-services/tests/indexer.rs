//! The built binary in the `indexer` role on the fake node (#1226): it follows the node, serves the read API over its
//! database (`/v1/head` at the node's tip, the routes, CORS), follows the blocks mined after, keeps its database across
//! a restart, refuses a node of another chain, and needs its deployment and its database. Unix only (SIGTERM).

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use paved_chain::fake::{self, FakeNode};
use serde_json::Value;

/// A ceiling, not a wait: each step returns as soon as its state is there.
const CEILING: Duration = Duration::from_secs(30);
const ORIGIN: &str = "http://localhost:5173";

struct Running(Child);

impl Drop for Running {
    fn drop(&mut self) {
        if let Ok(None) = self.0.try_wait() {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

/// A folder of its own in the temporary folder, removed when dropped: the deployment file and the database.
struct Dir(PathBuf);

impl Dir {
    fn new(name: &str, chain_id: &str) -> Dir {
        let dir = std::env::temp_dir().join(format!("paved-indexer-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let contract = |address: &str| serde_json::json!({ "address": address });
        let deployment = serde_json::json!({
            "network": "sepolia",
            "chain_id": chain_id,
            "deployed_block": 1,
            "contracts": {
                "Challenge": contract(fake::CHALLENGE),
                "Account": contract(fake::ACCOUNT),
                "Missions": contract(fake::MISSIONS),
                "Economy": contract(fake::ECONOMY),
            },
        });
        std::fs::write(dir.join("deployment.json"), deployment.to_string()).unwrap();
        Dir(dir)
    }

    fn path(&self, name: &str) -> String {
        self.0.join(name).to_string_lossy().into_owned()
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The binary's command; display names off unless `extra` names their URL (no test reaches a third party).
fn command(dir: &Dir, node: &FakeNode, extra: &[&str]) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_paved-services"));
    command
        .args([
            "--role",
            "indexer",
            "--host",
            "127.0.0.1",
            "--port",
            "0",
            "--poll",
            "20",
        ])
        .args(["--depth", "1000", "--allow-origin", ORIGIN, "--rate", "0"])
        .args([
            "--deployment",
            &dir.path("deployment.json"),
            "--db",
            &dir.path("indexer.sqlite"),
        ])
        .args(if extra.contains(&"--names-url") {
            &[][..]
        } else {
            &["--no-names"][..]
        })
        .args(extra)
        .env("PAVED_RPC_URL", node.url());
    command
}

/// Starts the binary; its address once it listens, and its log lines.
fn start(dir: &Dir, node: &FakeNode, extra: &[&str]) -> (Running, SocketAddr, Receiver<String>) {
    let mut child = Running(
        command(dir, node, extra)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let stderr = child.0.stderr.take().unwrap();
    let (send, lines) = channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if send.send(line).is_err() {
                break;
            }
        }
    });
    let deadline = Instant::now() + CEILING;
    loop {
        let line = lines
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .expect("a listening line");
        if let Some(addr) = line.split("addr=").nth(1) {
            let addr = addr.split_whitespace().next().unwrap().parse().unwrap();
            return (child, addr, lines);
        }
    }
}

/// The status, the headers and the JSON body of `GET path`.
fn get(addr: SocketAddr, path: &str) -> (u16, String, Value) {
    let mut stream = TcpStream::connect_timeout(&addr, CEILING).unwrap();
    stream.set_read_timeout(Some(CEILING)).unwrap();
    write!(
        stream,
        "GET {path} HTTP/1.1\r\nHost: {addr}\r\nOrigin: {ORIGIN}\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    let (head, body) = answer.split_once("\r\n\r\n").unwrap();
    let status = head.split(' ').nth(1).unwrap().parse().unwrap();
    (status, head.to_lowercase(), serde_json::from_str(body).unwrap())
}

/// Waits until `/v1/head` serves block `number`.
fn served(addr: SocketAddr, number: u64) -> Value {
    let deadline = Instant::now() + CEILING;
    loop {
        let (status, _, body) = get(addr, "/v1/head");
        if status == 200 && body["head"]["number"] == number {
            return body;
        }
        assert!(Instant::now() < deadline, "block {number} never served: {body}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn terminate(child: &mut Child) {
    let status = Command::new("kill")
        .args(["-TERM", &child.id().to_string()])
        .status()
        .unwrap();
    assert!(status.success());
    let deadline = Instant::now() + CEILING;
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            assert!(status.success(), "{status}");
            return;
        }
        assert!(Instant::now() < deadline, "the binary did not stop on SIGTERM");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Runs the binary to its end (a refusal) with a ceiling: whether it succeeded, and its log.
fn refused(mut command: Command) -> (bool, String) {
    let mut running = Running(command.stdout(Stdio::null()).stderr(Stdio::piped()).spawn().unwrap());
    let deadline = Instant::now() + CEILING;
    let status = loop {
        if let Some(status) = running.0.try_wait().unwrap() {
            break status;
        }
        assert!(Instant::now() < deadline, "the binary did not stop");
        std::thread::sleep(Duration::from_millis(20));
    };
    let mut log = String::new();
    running.0.stderr.take().unwrap().read_to_string(&mut log).unwrap();
    (status.success(), log)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_indexer_follows_the_node_and_serves_the_api() {
    let node = FakeNode::start(5).await;
    let dir = Dir::new("follows", fake::CHAIN_ID);
    let (mut child, addr, _lines) = tokio::task::block_in_place(|| start(&dir, &node, &[]));
    tokio::task::block_in_place(|| {
        let head = served(addr, 4);
        assert_eq!(head["status"], "ok");
        assert_eq!(head["from_block"], 1);
        assert_eq!(head["contracts"]["challenge"], fake::CHALLENGE);
        let (status, headers, body) = get(addr, "/v1/tournaments");
        assert_eq!(status, 200);
        assert!(
            headers.contains(&format!("access-control-allow-origin: {ORIGIN}")),
            "{headers}"
        );
        assert_eq!(body["tournaments"], serde_json::json!([]));
        assert_eq!(get(addr, "/v1/games/challenge/1").0, 404);
        assert_eq!(get(addr, "/v1/nope").0, 404);
        assert_eq!(get(addr, "/v1/health").2["role"], "indexer");
    });
    node.with(|n| n.mine_empty(3));
    tokio::task::block_in_place(|| {
        served(addr, 7);
        terminate(&mut child.0);
    });
    // Restarted on the same database: it serves from where it was, and follows on.
    node.with(|n| n.mine_empty(1));
    let (mut child, addr, _lines) = tokio::task::block_in_place(|| start(&dir, &node, &[]));
    tokio::task::block_in_place(|| {
        served(addr, 8);
        terminate(&mut child.0);
    });
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_node_of_another_chain_stops_the_indexer() {
    let node = FakeNode::start(2).await;
    let dir = Dir::new("chain", "0x534e5f4d41494e");
    let (success, log) = tokio::task::block_in_place(|| refused(command(&dir, &node, &[])));
    assert!(!success);
    assert!(log.contains("is not the deployment file's"), "{log}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_indexer_needs_its_deployment_and_its_database() {
    let node = FakeNode::start(0).await;
    let dir = Dir::new("flags", fake::CHAIN_ID);
    let run = |argv: &[&str]| {
        let out = Command::new(env!("CARGO_BIN_EXE_paved-services"))
            .args(["--role", "indexer", "--port", "0"])
            .args(argv)
            .env("PAVED_RPC_URL", node.url())
            .output()
            .unwrap();
        (out.status.code(), String::from_utf8_lossy(&out.stderr).into_owned())
    };
    let deployment = dir.path("deployment.json");
    let db = dir.path("indexer.sqlite");
    tokio::task::block_in_place(|| {
        let (code, err) = run(&["--db", &db]);
        assert_eq!(code, Some(2));
        assert!(err.contains("--deployment is required"), "{err}");
        let (code, err) = run(&["--deployment", &deployment]);
        assert_eq!(code, Some(2));
        assert!(err.contains("--db is required"), "{err}");
        let (code, err) = run(&["--deployment", &dir.path("none.json"), "--db", &db]);
        assert_eq!(code, Some(2));
        assert!(err.contains("cannot read the deployment file"), "{err}");
        let (code, err) = run(&["--deployment", &deployment, "--db", &db, "--allow-origin", "http://a/b"]);
        assert_eq!(code, Some(2));
        assert!(err.contains("an origin"), "{err}");
    });
}

/// A player row the store does not fill yet (#1225), written beside the running indexer: the player's route reads it.
fn add_player(dir: &Dir, player: &str) {
    let db = rusqlite::Connection::open(dir.path("indexer.sqlite")).unwrap();
    db.busy_timeout(CEILING).unwrap();
    db.execute(
        "INSERT INTO players (player_id, created_block, created_time) VALUES (?, 1, 1000000)",
        [player],
    )
    .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_cartridge_username_is_looked_up_in_the_background_and_served() {
    use axum::routing::post;
    let asked: Arc<Mutex<Vec<String>>> = Arc::default();
    let seen = asked.clone();
    let lookup = axum::Router::new().route(
        "/lookup",
        post(move |body: String| async move {
            seen.lock().unwrap().push(body);
            r#"{"results":[{"username":"Ada Mason","addresses":["0xb2"]}]}"#
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/lookup", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, lookup).await });
    let node = FakeNode::start(3).await;
    let dir = Dir::new("names", fake::CHAIN_ID);
    let (mut child, addr, _lines) = tokio::task::block_in_place(|| start(&dir, &node, &["--names-url", &url]));
    let player = format!("0x{:0>64}", "b2");
    tokio::task::block_in_place(|| {
        served(addr, 2);
        add_player(&dir, &player);
        // Null at first (the cache only), then the username once the background lookup has landed.
        let route = format!("/v1/players/{player}");
        assert_eq!(get(addr, &route).2["player"]["name"], Value::Null);
        let deadline = Instant::now() + CEILING;
        loop {
            let body = get(addr, &route).2;
            if body["player"]["name"] == "Ada Mason" {
                break;
            }
            assert!(Instant::now() < deadline, "the name never came: {body}");
            std::thread::sleep(Duration::from_millis(50));
        }
        terminate(&mut child.0);
    });
    assert_eq!(*asked.lock().unwrap(), [format!(r#"{{"addresses":["{player}"]}}"#)]);
}
