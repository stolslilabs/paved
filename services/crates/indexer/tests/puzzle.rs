//! The Puzzle (#1229, part 1b): the scenarios of `puzzle.json` replayed through the fake node, each route's answer
//! against the fixture and its generated wire type, the rows a pruned day keeps, the store's halts, the decoder's refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::follow::Status;
use paved_protocol::wire::indexer::{PlayerPuzzlePrizesAnswer, PuzzleResultAnswer, PuzzleStandingAnswer};
use serde_json::{Value, json};

fn fixture(part: &str) -> Vec<Value> {
    let all: Value = serde_json::from_str(include_str!("puzzle.json")).unwrap();
    all[part].as_array().unwrap().clone()
}

/// The scenario replayed into a database file of the temporary folder: the indexer, and the file's path.
async fn replayed(case: &Value) -> (paved_indexer::follow::Indexer, String) {
    let name = case["name"].as_str().unwrap();
    let path = format!(
        "{}/paved-puzzle-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    );
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    (common::replay(case, &path).await.0, path)
}

macro_rules! typed {
    ($wire:ty, $whole:expr) => {
        serde_json::to_value(serde_json::from_value::<$wire>($whole.clone()).unwrap()).unwrap()
    };
}

#[tokio::test]
async fn the_routes_answer_as_the_fixture_and_their_wire_types() {
    for case in fixture("cases") {
        let (indexer, path) = replayed(&case).await;
        assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
        let db = rusqlite::Connection::open(&path).unwrap();
        for check in case["checks"].as_array().unwrap() {
            let (route, query) = (check[0].as_str().unwrap(), check[1].as_str().unwrap());
            let parts: Vec<&str> = route.split('/').collect();
            let read = paved_indexer::puzzle::route(&parts, query).unwrap().unwrap();
            let Ok(text) = read(&db, indexer.served.as_ref().unwrap(), None) else {
                assert_eq!(check[2], Value::Null, "{} {route}?{query}: refused", case["name"]);
                continue;
            };
            let answer: Value = serde_json::from_str(&text).unwrap();
            assert_eq!(answer, check[2], "{} {route}?{query}", case["name"]);
            let mut whole = json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}});
            whole
                .as_object_mut()
                .unwrap()
                .extend(answer.as_object().unwrap().clone());
            whole["behind"] = json!(0);
            let typed = match parts[3] {
                "standing" => typed!(PuzzleStandingAnswer, whole),
                "games" => typed!(PuzzleResultAnswer, whole),
                _ => typed!(PlayerPuzzlePrizesAnswer, whole),
            };
            assert_eq!(typed, whole, "{route}: the wire type");
        }
        // A pruned day's bound: the rows it keeps.
        for (table, rows) in case["rows"].as_object().into_iter().flatten() {
            let count: i64 = db
                .query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))
                .unwrap();
            assert_eq!(Some(count), rows.as_i64(), "{} {table}", case["name"]);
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
fn the_decoder_bounds_the_context_the_order_and_the_prize() {
    let texts = |v: &Value| {
        v.as_array()
            .unwrap()
            .iter()
            .map(|s| s.as_str().unwrap().to_owned())
            .collect::<Vec<_>>()
    };
    for case in fixture("refusals") {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == case["event"]).unwrap();
        let refused = paved_indexer::decode::check(event, &texts(&case["keys"]), &texts(&case["data"]));
        assert!(
            refused.unwrap_err().0.contains(case["reason"].as_str().unwrap()),
            "{}",
            case["event"]
        );
    }
}
