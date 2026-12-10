//! `paved-services admin` (#1236 part 1): the moderators' command line on the social service's database file, its
//! answers JSON lines, its actions logged with their moderator, a refusal on stderr with a failing status.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Command, Output};

use clap::Parser;
use paved_services::admin::{self, Admin};
use paved_social::store::Store;
use serde_json::Value;

struct Db(PathBuf);

impl Drop for Db {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0.display()));
        }
    }
}

fn admin(db: &Db, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_paved-services"))
        .arg("admin")
        .arg("--social-db")
        .arg(&db.0)
        .args(args)
        .env_remove("PAVED_MODERATOR")
        .output()
        .unwrap()
}

fn lines(out: &Output) -> Vec<Value> {
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let text = String::from_utf8(out.stdout.clone()).unwrap();
    text.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

#[test]
fn the_moderators_act_on_the_database_and_each_action_is_logged() {
    let db = Db(std::env::temp_dir().join(format!("paved-admin-{}.sqlite", std::process::id())));
    let missing = admin(&db, &["reports"]);
    assert!(!missing.status.success(), "the service creates the file, not the tools");
    drop(Store::open(&db.0).unwrap());

    assert_eq!(lines(&admin(&db, &["reports"])), Vec::<Value>::new());
    let unnamed = admin(&db, &["words", "add", "scam"]);
    assert!(!unnamed.status.success());
    assert!(String::from_utf8_lossy(&unnamed.stderr).contains("moderator"));

    let ops = ["--moderator", "ops"];
    let added = lines(&admin(&db, &[&ops[..], &["words", "add", "scam"]].concat()));
    assert_eq!(added, [serde_json::json!({ "added": "scam" })]);
    assert_eq!(lines(&admin(&db, &["words"])), [Value::from("scam")]);
    let ban = lines(&admin(
        &db,
        &[&ops[..], &["ban", "0xabc", "--for", "1h", "--reason", "spam"]].concat(),
    ));
    assert_eq!(
        (&ban[0]["action"], &ban[0]["account"]),
        (&Value::from("ban"), &Value::from(format!("0x{:0>64}", "abc")))
    );
    assert!(ban[0]["until"].is_u64());
    let wrong = admin(&db, &[&ops[..], &["mute", "not-an-address", "--for", "1h"]].concat());
    assert!(!wrong.status.success());
    assert!(
        !admin(&db, &[&ops[..], &["mute", "0xabc"]].concat()).status.success(),
        "a mute has a duration"
    );
    assert!(
        !admin(&db, &[&ops[..], &["handle", "7"]].concat()).status.success(),
        "no report 7"
    );
    assert!(!admin(&db, &["report", "7"]).status.success());

    let log = lines(&admin(&db, &["log"]));
    let actions: Vec<(&str, &str)> = log
        .iter()
        .map(|e| (e["moderator"].as_str().unwrap(), e["action"].as_str().unwrap()))
        .collect();
    assert_eq!(actions, [("ops", "word-add"), ("ops", "ban")]);
    assert_eq!(log[1]["detail"]["reason"], "spam");
}

/// A node whose every call answers "no contract at this address" (an account not deployed yet), on a local port.
fn undeployed_node() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for mut stream in listener.incoming().flatten() {
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut length = 0;
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                    break;
                }
                if let Some(n) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    length = n.trim().parse().unwrap_or(0);
                }
            }
            let mut body = vec![0; length];
            let _ = reader.read_exact(&mut body);
            let answer = r#"{"jsonrpc":"2.0","id":1,"error":{"code":20,"message":"Contract not found"}}"#;
            let _ = write!(
                stream,
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
                answer.len()
            );
        }
    });
    url
}

/// `paved-services admin` in this process, at `now`, its node `rpc_url`: its answers, or its refusal.
fn run_at(args: &[&str], now: u64, rpc_url: &str) -> Result<Vec<Value>, String> {
    let mut admin = Admin::parse_from([&["admin"][..], args].concat());
    admin.rpc_url = Some(rpc_url.into());
    let mut out = Vec::new();
    admin::run(admin, now, &mut out)?;
    let text = String::from_utf8(out).unwrap();
    Ok(text.lines().map(|line| serde_json::from_str(line).unwrap()).collect())
}

#[test]
fn the_retention_runs_by_hand_and_a_signed_request_deletes_its_accounts_data() {
    let dir = std::env::temp_dir().join(format!("paved-admin-deletion-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let db = Db(dir.join("social.sqlite"));
    let path = db.0.to_string_lossy().into_owned();
    drop(Store::open(&db.0).unwrap());

    // The fixture's signed request of key 0 (`services/fixtures/typed-data.json`), for SN_SEPOLIA, at `at`.
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/typed-data.json")).unwrap();
    let vector = fixture["vectors"]
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["typedData"]["primaryType"] == "DataDeletion" && v["key"] == 0)
        .unwrap();
    let message = &vector["typedData"]["message"];
    let (account, at) = (message["account"].as_str().unwrap(), message["at"].as_str().unwrap());
    let at: u64 = at.parse().unwrap();
    let request = serde_json::json!({
        "chain_id": "0x534e5f5345504f4c4941",
        "deletion": message,
        "signature": vector["signature"],
        "public_key": fixture["keys"][0]["publicKey"],
    });
    let request_path = dir.join("request.json");
    std::fs::write(&request_path, request.to_string()).unwrap();
    let deployment = dir.join("deployment.json");
    let write_deployment = |chain_id: &str| {
        let contract = |address: &str| serde_json::json!({ "address": address });
        let file = serde_json::json!({
            "network": "sepolia",
            "chain_id": chain_id,
            "deployed_block": 1,
            "contracts": {
                "Challenge": contract("0x1"),
                "Account": contract("0x2"),
                "Missions": contract("0x3"),
                "Economy": contract("0x4"),
            },
        });
        std::fs::write(&deployment, file.to_string()).unwrap();
    };
    write_deployment("0x534e5f5345504f4c4941");

    // Her World message from long ago, and her follow.
    let full = format!("0x{:0>64}", &account[2..]);
    let mut db_file = rusqlite::Connection::open(&db.0).unwrap();
    let tx = db_file.transaction().unwrap();
    tx.execute(
        "INSERT INTO messages (conversation, author, author_level, at, text, signed_at, counter, repeat_key) \
         VALUES ('world', ?1, 5, 0, 'old', 0, '1', x'00')",
        [&full],
    )
    .unwrap();
    tx.execute(
        "INSERT INTO messages (conversation, author, author_level, at, text, signed_at, counter, repeat_key) \
         VALUES ('world', ?1, 5, ?2, 'recent', 0, '1', x'00')",
        rusqlite::params![full, at as i64],
    )
    .unwrap();
    tx.execute("INSERT INTO follows VALUES ('0xb', ?1, 0, '0x1', '0x2', 0)", [&full])
        .unwrap();
    tx.commit().unwrap();
    drop(db_file);

    let node = undeployed_node();
    let now = at + 10;
    let swept = run_at(&["--social-db", &path, "retention"], now, &node).unwrap();
    assert_eq!(swept[0]["world"], 1, "{swept:?}");

    let delete = |chain: &str| {
        write_deployment(chain);
        let request = request_path.to_string_lossy().into_owned();
        let deployment = deployment.to_string_lossy().into_owned();
        let args = [
            "--social-db",
            &path,
            "--moderator",
            "ops",
            "delete-account",
            "--request",
            &request,
        ];
        run_at(&[&args[..], &["--deployment", &deployment]].concat(), now, &node)
    };
    assert!(delete("0x1234").unwrap_err().contains("another chain"));
    let answer = delete("0x534e5f5345504f4c4941").unwrap();
    assert_eq!(answer[0]["account"], full.as_str());
    assert_eq!(
        (
            answer[0]["removed"]["world_messages"].clone(),
            answer[0]["removed"]["follows"].clone()
        ),
        (1.into(), 1.into())
    );
    assert!(answer[0]["not_removable"][0].as_str().unwrap().contains("chain"));
    let log = run_at(&["--social-db", &path, "log"], now, &node).unwrap();
    assert_eq!(
        (log[0]["action"].clone(), log[0]["target"].clone()),
        ("delete-account".into(), full.as_str().into())
    );
    let late = run_at(
        &[
            "--social-db",
            &path,
            "--moderator",
            "ops",
            "delete-account",
            "--request",
            &request_path.to_string_lossy(),
            "--deployment",
            &deployment.to_string_lossy(),
        ],
        at + 31 * 86_400,
        &node,
    );
    assert!(late.unwrap_err().contains("within 30 days"));
    let _ = std::fs::remove_dir_all(&dir);
}
