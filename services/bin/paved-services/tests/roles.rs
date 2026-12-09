//! Starts the built binary in each role on free ports, asks `GET /v1/health` of each service, then stops it with SIGTERM
//! and expects a clean exit. Unix only (SIGTERM through `kill`). The indexer follows a node that never answers here;
//! `tests/indexer.rs` runs it on the fake node.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{Receiver, channel};
use std::thread;
use std::time::{Duration, Instant};

/// A ceiling, not a wait: each step returns as soon as its state is there.
const CEILING: Duration = Duration::from_secs(20);
const SECRET: &str = "https://rpc.example/v1/key-of-the-provider";

/// The started binary, killed when dropped: a failed assertion never leaves it running.
struct Running(Child);

impl Drop for Running {
    fn drop(&mut self) {
        if let Ok(None) = self.0.try_wait() {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

/// A deployment file and a database path of their own in the temporary folder, removed when dropped. The node is the
/// unreachable `SECRET`: the indexer waits for it and answers `loading` meanwhile.
struct Files(PathBuf);

impl Files {
    fn new() -> Files {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!("paved-roles-{}-{n}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a temporary folder");
        let contract = |address: &str| format!(r#"{{"address":"{address}"}}"#);
        let deployment = format!(
            r#"{{"network":"sepolia","chain_id":"0x534e5f5345504f4c4941","deployed_block":1,"contracts":{{"Challenge":{},"Account":{},"Missions":{},"Economy":{}}}}}"#,
            contract("0x1111"),
            contract("0x2222"),
            contract("0x3333"),
            contract("0x4444")
        );
        std::fs::write(dir.join("deployment.json"), deployment).expect("the deployment file is written");
        Files(dir)
    }

    fn args(&self) -> Vec<String> {
        let path = |name: &str| self.0.join(name).to_string_lossy().into_owned();
        vec![
            "--deployment".into(),
            path("deployment.json"),
            "--db".into(),
            path("indexer.sqlite"),
            // No player is read here; no test reaches a third party all the same.
            "--no-names".into(),
        ]
    }
}

impl Drop for Files {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn start(role: &str, extra: &[&str]) -> (Running, Receiver<String>) {
    let files = Files::new();
    // The social service reads the chain's id from the deployment file too; it ignores the indexer's other flags.
    let mut child = Command::new(env!("CARGO_BIN_EXE_paved-services"))
        .args(["--role", role, "--host", "127.0.0.1", "--port", "0"])
        .args(files.args())
        .args(extra)
        .env("PAVED_RPC_URL", SECRET)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("the binary starts");
    let stderr = child.stderr.take().expect("stderr is piped");
    let (send, lines) = channel();
    thread::spawn(move || {
        // The files live as long as the process writes its log.
        let _files = files;
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if send.send(line).is_err() {
                break;
            }
        }
    });
    (Running(child), lines)
}

/// The addresses of the `listening` lines, by role, read until `n` are there.
fn listening(lines: &Receiver<String>, n: usize, log: &mut Vec<String>) -> Vec<(String, SocketAddr)> {
    let deadline = Instant::now() + CEILING;
    let mut out = Vec::new();
    while out.len() < n {
        let line = lines
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .expect("a listening line");
        if line.contains("listening") {
            let field = |key: &str| {
                line.split(key)
                    .nth(1)
                    .and_then(|r| r.split_whitespace().next())
                    .map(str::to_owned)
            };
            let role = field("role=").expect("a role field");
            let addr = field("addr=").expect("an addr field").parse().expect("an address");
            out.push((role, addr));
        }
        log.push(line);
    }
    out
}

fn get(addr: SocketAddr, path: &str) -> String {
    let mut stream = TcpStream::connect_timeout(&addr, CEILING).expect("the service accepts");
    stream.set_read_timeout(Some(CEILING)).expect("a read timeout");
    write!(
        stream,
        "GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n"
    )
    .expect("the request is sent");
    let mut answer = String::new();
    stream.read_to_string(&mut answer).expect("an answer");
    answer
}

fn terminate(child: &mut Child) -> ExitStatus {
    let status = Command::new("kill")
        .args(["-TERM", &child.id().to_string()])
        .status()
        .expect("kill runs");
    assert!(status.success());
    let deadline = Instant::now() + CEILING;
    loop {
        if let Some(status) = child.try_wait().expect("the child is waited") {
            return status;
        }
        assert!(Instant::now() < deadline, "the binary did not stop on SIGTERM");
        thread::sleep(Duration::from_millis(20));
    }
}

/// A database path of its own in the system's temporary folder, removed with its WAL files when dropped.
struct TempDb(String);

impl TempDb {
    fn new(name: &str) -> TempDb {
        let db = TempDb(
            std::env::temp_dir()
                .join(format!("paved-services-{}-{name}.sqlite", std::process::id()))
                .display()
                .to_string(),
        );
        db.remove();
        db
    }

    fn remove(&self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        self.remove();
    }
}

fn health_then_sigterm(role: &str, expected: &[&str]) {
    let db = TempDb::new(role);
    let (mut child, lines) = start(
        role,
        &[
            "--social-db",
            &db.0,
            "--social-origin",
            "http://social.test",
            "--social-indexer",
            "http://127.0.0.1:1",
        ],
    );
    let mut log = Vec::new();
    let services = listening(&lines, expected.len(), &mut log);
    assert_eq!(services.iter().map(|(r, _)| r.as_str()).collect::<Vec<_>>(), expected);
    for (served, addr) in &services {
        let answer = get(*addr, "/v1/health");
        assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        assert!(
            answer.ends_with(&format!(r#"{{"status":"ok","role":"{served}"}}"#)),
            "{answer}"
        );
        assert!(
            get(*addr, "/health").starts_with("HTTP/1.1 404"),
            "the routes are under /v1 only"
        );
    }
    assert!(terminate(&mut child.0).success());
    log.extend(lines.iter());
    let log = log.join("\n");
    assert!(log.contains("SIGTERM: stopping") && log.contains("stopped"), "{log}");
    assert!(
        !log.contains("key-of-the-provider"),
        "the RPC URL is never logged: {log}"
    );
}

#[test]
fn the_indexer_answers_its_health() {
    health_then_sigterm("indexer", &["indexer"]);
}

#[test]
fn the_social_service_answers_its_health() {
    health_then_sigterm("social", &["social"]);
}

#[test]
fn all_runs_both_on_two_ports() {
    health_then_sigterm("all", &["indexer", "social"]);
}

/// Waits until the server has read what the client sent: its side of the connection is in `/proc/net/tcp` with an empty
/// receive queue, so the server accepted it and holds it as a request in progress. Without this, a SIGTERM sent before the
/// accept finds no connection to wait for (a loaded machine). Where `/proc/net/tcp` is absent (macOS), it does not wait.
fn read_by_the_server(server: SocketAddr, client: SocketAddr) {
    let ours = format!(":{:04X} ", server.port());
    let theirs = format!(":{:04X} ", client.port());
    let deadline = Instant::now() + CEILING;
    while let Ok(table) = std::fs::read_to_string("/proc/net/tcp") {
        let read = table.lines().any(|line| {
            let fields: Vec<&str> = line.split_whitespace().collect();
            fields.len() > 4
                && format!("{} ", fields[1]).ends_with(&ours)
                && format!("{} ", fields[2]).ends_with(&theirs)
                && fields[3] == "01"
                && fields[4].ends_with(":00000000")
        });
        if read {
            return;
        }
        assert!(Instant::now() < deadline, "the server never read the half request");
        thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn a_request_never_finished_does_not_hold_the_shutdown() {
    let (mut child, lines) = start("indexer", &["--shutdown-grace", "1"]);
    let mut log = Vec::new();
    let (_, addr) = listening(&lines, 1, &mut log).remove(0);
    let mut stalled = TcpStream::connect_timeout(&addr, CEILING).expect("the service accepts");
    write!(stalled, "GET /v1/health HTTP/1.1\r\nHost:").expect("half a request is sent");
    read_by_the_server(addr, stalled.local_addr().expect("a local address"));
    let started = Instant::now();
    assert!(terminate(&mut child.0).success());
    assert!(
        started.elapsed() < CEILING,
        "stopped after the grace, the connection still open"
    );
    log.extend(lines.iter());
    assert!(log.join("\n").contains("connections still open: dropped"), "{log:?}");
    drop(stalled);
}

#[test]
fn a_database_it_cannot_open_stops_the_start_before_any_port() {
    let db = TempDb::new("unreadable");
    std::fs::write(
        &db.0,
        "a text file, not a SQLite database: the store refuses it\n".repeat(64),
    )
    .expect("written");
    let files = Files::new();
    let out = Command::new(env!("CARGO_BIN_EXE_paved-services"))
        .args(["--role", "social", "--port", "0", "--social-db", &db.0])
        .args([
            "--social-origin",
            "http://social.test",
            "--social-indexer",
            "http://127.0.0.1:1",
        ])
        .args(files.args())
        .env("PAVED_RPC_URL", SECRET)
        .output()
        .expect("runs");
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{stderr}");
    assert!(stderr.contains("database") && !stderr.contains("listening"), "{stderr}");
}

#[test]
fn the_social_service_needs_a_database() {
    let out = Command::new(env!("CARGO_BIN_EXE_paved-services"))
        .args(["--role", "social", "--port", "0"])
        .env_remove("PAVED_SOCIAL_DB")
        .output()
        .expect("runs");
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("--social-db"));
}

#[test]
fn an_unknown_role_exits_with_an_error() {
    let out = Command::new(env!("CARGO_BIN_EXE_paved-services"))
        .args(["--role", "chat"])
        .output()
        .expect("runs");
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("invalid value 'chat'"));
}
