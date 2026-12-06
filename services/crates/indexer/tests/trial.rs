//! Trial and the Puzzle (#1229, parts 1a and 1b): the scenarios of `trial.json` and `puzzle.json` replayed through the
//! fake node, each route's answer against the fixture and its generated wire type, the rows a pruned Puzzle day keeps,
//! the store's halts, the decoder's refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::{
    PlayerPuzzlePrizesAnswer, PlayerTrialPrizesAnswer, PuzzleResultAnswer, PuzzleStandingAnswer, TrialGameAnswer,
};
use serde_json::{Value, json};

/// A part of both fixtures, each case with its fixture's name.
fn fixture(part: &str) -> Vec<(&'static str, Value)> {
    let parse = |text: &str| {
        serde_json::from_str::<Value>(text).unwrap()[part]
            .as_array()
            .unwrap()
            .clone()
    };
    let trial = parse(include_str!("trial.json")).into_iter().map(|c| ("trial", c));
    trial
        .chain(parse(include_str!("puzzle.json")).into_iter().map(|c| ("puzzle", c)))
        .collect()
}

/// The scenario replayed into a database file of the temporary folder: the indexer, and the file's path.
async fn replayed((from, case): &(&str, Value)) -> (Indexer, String) {
    let temp = std::env::temp_dir();
    let path = format!(
        "{}/paved-{from}-{}-{}",
        temp.display(),
        std::process::id(),
        case["name"]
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
    for named in fixture("cases") {
        let (indexer, path) = replayed(&named).await;
        let (from, case) = named;
        assert_eq!(
            indexer.status,
            Status::Ok,
            "{from} {}: {}",
            case["name"],
            indexer.reason
        );
        let db = rusqlite::Connection::open(&path).unwrap();
        for check in case["checks"].as_array().unwrap() {
            // A check of `trial.json` is [route, answer], one of `puzzle.json` [route, query, answer].
            let (route, query) = (check[0].as_str().unwrap(), check[1].as_str().unwrap_or(""));
            let expected = &check[check.as_array().unwrap().len() - 1];
            let parts: Vec<&str> = route.split('/').collect();
            let read = if from == "trial" {
                paved_indexer::trial::route(&parts, query)
            } else {
                paved_indexer::puzzle::route(&parts, query)
            };
            let Ok(text) = read.unwrap().unwrap()(&db, indexer.served.as_ref().unwrap(), None) else {
                assert_eq!(expected, &Value::Null, "{} {route}?{query}: refused", case["name"]);
                continue;
            };
            let answer: Value = serde_json::from_str(&text).unwrap();
            assert_eq!(&answer, expected, "{} {route}?{query}", case["name"]);
            let mut whole = json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}});
            whole
                .as_object_mut()
                .unwrap()
                .extend(answer.as_object().unwrap().clone());
            whole["behind"] = json!(0);
            let typed = match (parts[2], parts[parts.len() - 2..].join("/").as_str()) {
                ("trial", _) => typed!(TrialGameAnswer, whole),
                (_, "trial/prizes") => typed!(PlayerTrialPrizesAnswer, whole),
                (_, "puzzle/standing") => typed!(PuzzleStandingAnswer, whole),
                (_, "puzzle/prizes") => typed!(PlayerPuzzlePrizesAnswer, whole),
                _ => typed!(PuzzleResultAnswer, whole),
            };
            assert_eq!(typed, whole, "{route}: the wire type");
        }
        // A pruned Puzzle day's bound: the rows it keeps.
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
    for named in fixture("halts") {
        let (indexer, _) = replayed(&named).await;
        let case = named.1;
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
            .map(|s| s.as_str().unwrap().into())
            .collect::<Vec<String>>()
    };
    for (_, case) in fixture("refusals") {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == case["event"]).unwrap();
        let refused = paved_indexer::decode::check(event, &texts(&case["keys"]), &texts(&case["data"])).unwrap_err();
        assert!(
            refused.0.contains(case["reason"].as_str().unwrap()),
            "{}",
            case["event"]
        );
    }
}
