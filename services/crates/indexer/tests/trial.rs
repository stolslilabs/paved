//! Trial (#1229, part 1a): the scenarios of `trial.json` replayed through the fake node, each route's answer against the
//! fixture and its generated wire type, the store's halts, the decoder's refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::{PlayerTrialPrizesAnswer, TrialGameAnswer};
use serde_json::{Value, json};

fn fixture(part: &str) -> Vec<Value> {
    let all: Value = serde_json::from_str(include_str!("trial.json")).unwrap();
    all[part].as_array().unwrap().clone()
}

/// The scenario replayed into a database file of the temporary folder: the indexer, and the file's path.
async fn replayed(case: &Value) -> (Indexer, String) {
    let temp = std::env::temp_dir();
    let path = format!("{}/paved-trial-{}-{}", temp.display(), std::process::id(), case["name"]);
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    (common::replay(case, &path).await.0, path)
}

#[tokio::test]
async fn the_routes_answer_as_the_fixture_and_their_wire_types() {
    for case in fixture("cases") {
        let (indexer, path) = replayed(&case).await;
        assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
        let db = rusqlite::Connection::open(&path).unwrap();
        for check in case["checks"].as_array().unwrap() {
            let route = check[0].as_str().unwrap();
            let parts: Vec<&str> = route.split('/').collect();
            let read = paved_indexer::trial::route(&parts, "").unwrap().unwrap();
            let Ok(text) = read(&db, indexer.served.as_ref().unwrap(), None) else {
                assert_eq!(check[1], Value::Null, "{} {route}: refused", case["name"]);
                continue;
            };
            let answer: Value = serde_json::from_str(&text).unwrap();
            assert_eq!(answer, check[1], "{} {route}", case["name"]);
            let mut whole = json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}});
            whole
                .as_object_mut()
                .unwrap()
                .extend(answer.as_object().unwrap().clone());
            whole["behind"] = json!(0);
            let typed = if parts[2] == "trial" {
                serde_json::to_value(serde_json::from_value::<TrialGameAnswer>(whole.clone()).unwrap())
            } else {
                serde_json::to_value(serde_json::from_value::<PlayerTrialPrizesAnswer>(whole.clone()).unwrap())
            };
            assert_eq!(typed.unwrap(), whole, "{route}: the wire type");
        }
    }
}

#[tokio::test]
async fn the_stores_checks_halt() {
    for case in fixture("halts") {
        let (indexer, _) = replayed(&case).await;
        assert_eq!(indexer.status, Status::Halted, "{}", case["name"]);
        let reason = case["reason"].as_str().unwrap();
        assert!(indexer.reason.contains(reason), "{}: {}", case["name"], indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_context_and_the_prize() {
    let texts = |v: &Value| {
        v.as_array()
            .unwrap()
            .iter()
            .map(|s| s.as_str().unwrap().into())
            .collect::<Vec<String>>()
    };
    for case in fixture("refusals") {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == case["event"]).unwrap();
        let refused = paved_indexer::decode::check(event, &texts(&case["keys"]), &texts(&case["data"])).unwrap_err();
        assert!(
            refused.0.contains(case["reason"].as_str().unwrap()),
            "{}",
            case["event"]
        );
    }
}
