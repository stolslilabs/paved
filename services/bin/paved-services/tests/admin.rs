//! `paved-services admin` (#1236 part 1): the moderators' command line on the social service's database file, its
//! answers JSON lines, its actions logged with their moderator, a refusal on stderr with a failing status.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::path::PathBuf;
use std::process::{Command, Output};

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
