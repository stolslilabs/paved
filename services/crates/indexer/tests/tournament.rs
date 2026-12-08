//! The weekly Tournament (#1229, part 2): the rules against the contracts' parity fixture (`contracts/fixtures/
//! tournament.json`, game-core's), its whole weeks replayed through the fake node (the indexer halts on any seat, entry or
//! claim the contract's rules would not give), and the scenarios of `tournament.json`: each route's answer against the
//! fixture and its generated wire type, the store's halts, the decoder's refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::tournament::{groups, shuffle};
use paved_protocol::wire::indexer::{KnockoutBracketAnswer, KnockoutWeekAnswer};
use serde_json::{Value, json};
use starknet_types_core::felt::Felt;
use starknet_types_core::hash::{Poseidon, StarkHash};

fn parity() -> Value {
    serde_json::from_str(include_str!("../../../../contracts/fixtures/tournament.json")).unwrap()
}

fn numbers(value: &Value) -> Vec<u64> {
    value.as_array().unwrap().iter().map(|n| n.as_u64().unwrap()).collect()
}

fn fixture(part: &str) -> Vec<Value> {
    let all: Value = serde_json::from_str(include_str!("tournament.json")).unwrap();
    all[part].as_array().unwrap().clone()
}

/// The scenario replayed into a database file of the temporary folder: the indexer, and the file's path.
async fn replayed(case: &Value) -> (Indexer, String) {
    let temp = std::env::temp_dir();
    let path = format!(
        "{}/paved-tournament-{}-{}",
        temp.display(),
        std::process::id(),
        case["name"]
    );
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    (common::replay(case, &path).await.0, path)
}

#[test]
fn the_carry_and_the_shuffle_are_the_contracts() {
    let fixture = parity();
    for case in numbers(&fixture["groups"]).chunks(18) {
        let into = groups(
            case[..9]
                .iter()
                .map(|&c| c as i64)
                .collect::<Vec<_>>()
                .try_into()
                .unwrap(),
        );
        assert_eq!(into.map(|g| g as u64).as_slice(), &case[9..], "{case:?}");
    }
    for case in numbers(&fixture["shuffles"]).chunks(4) {
        let seed = Poseidon::hash_array(&[Felt::from(case[1])]);
        assert_eq!(
            shuffle(case[0].into(), seed),
            (case[2].into(), case[3].into()),
            "{case:?}"
        );
    }
}

fn event(name: &str, keys: &[String], data: &[u64]) -> Value {
    let data: Vec<_> = data.iter().map(|d| format!("{d:#x}")).collect();
    json!({"source": "tournament", "name": name, "keys": keys, "data": data})
}

/// A week of the parity fixture as blocks: the registrations, the draw, each round's entries then results, the claims.
fn week(week: u64, s: u64, rows: &[Vec<u64>]) -> (Value, usize) {
    let keys = |p: usize| vec![format!("{week:#x}"), format!("{:#x}", 0xa000 + p)];
    let register = rows
        .iter()
        .enumerate()
        .map(|(p, r)| event("TournamentRegistered", &keys(p), &r[..2]));
    let word = Poseidon::hash_array(&[Felt::from(s)]).to_hex_string();
    let drawn =
        json!({"source": "tournament", "name": "TournamentDrawn", "keys": [format!("{week:#x}")], "data": [word]});
    let mut blocks = vec![json!([register.collect::<Vec<_>>()]), json!([[drawn]])];
    for round in 1..=6 {
        let (mut entered, mut recorded) = (Vec::new(), Vec::new());
        for (p, r) in rows.iter().enumerate().filter(|(_, r)| r[3 + 2 * round] != 0) {
            let (game, score, time) = (100 * p as u64 + round as u64, r[3 + 2 * round] - 1, r[4 + 2 * round]);
            entered.push(event(
                "TournamentEntered",
                &keys(p),
                &[round as u64, game, r[2], r[3], r[4]],
            ));
            if time != 0 {
                recorded.push(event(
                    "TournamentRecorded",
                    &keys(p),
                    &[round as u64, game, score, time],
                ));
            }
        }
        blocks.push(json!([entered]));
        blocks.push(json!([recorded]));
    }
    let claims = rows.iter().enumerate().filter(|(_, r)| r[19] != 0);
    let claims: Vec<_> = claims
        .map(|(p, r)| event("TournamentClaimed", &keys(p), &r[17..]))
        .collect();
    let count = claims.len();
    blocks.push(json!([claims]));
    (json!(blocks), count)
}

#[tokio::test]
async fn the_parity_weeks_replay_with_the_contracts_seats_entries_and_claims() {
    let all = numbers(&parity()["weeks"]);
    let (mut at, mut n) = (0, 0);
    while at < all.len() {
        let (s, players) = (all[at], all[at + 1] as usize);
        let rows: Vec<Vec<u64>> = all[at + 11..at + 11 + 20 * players]
            .chunks(20)
            .map(<[u64]>::to_vec)
            .collect();
        at += 11 + 20 * players;
        n += 1;
        let (blocks, claims) = week(n, s, &rows);
        let case = json!({"name": format!("parity-{n}"), "options": {"depth": 1000, "contracts": ["tournament"]},
            "steps": [{"mine": blocks}, {"settle": true}]});
        let (indexer, path) = replayed(&case).await;
        assert_eq!(indexer.status, Status::Ok, "week {n}: {}", indexer.reason);
        let db = rusqlite::Connection::open(&path).unwrap();
        let sql = "SELECT count(*), sum(cobbles) FROM tournament_claims WHERE week = ?1";
        let (count, sum): (i64, i64) = db.query_row(sql, [n as i64], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!(
            (count as usize, sum as u64),
            (claims, rows.iter().map(|r| r[19]).sum()),
            "week {n}"
        );
    }
    assert_eq!(n, 3);
}

#[tokio::test]
async fn the_routes_answer_as_the_fixture_and_their_wire_types() {
    for case in fixture("cases") {
        let (indexer, path) = replayed(&case).await;
        assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
        let db = rusqlite::Connection::open(&path).unwrap();
        for check in case["checks"].as_array().unwrap() {
            let (route, query) = check[0]
                .as_str()
                .unwrap()
                .split_once('?')
                .unwrap_or((check[0].as_str().unwrap(), ""));
            let parts: Vec<&str> = route.split('/').collect();
            let read = paved_indexer::tournament::route(&parts, query).unwrap().unwrap();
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
            let typed = if parts.len() == 5 {
                serde_json::to_value(serde_json::from_value::<KnockoutWeekAnswer>(whole.clone()).unwrap())
            } else {
                serde_json::to_value(serde_json::from_value::<KnockoutBracketAnswer>(whole.clone()).unwrap())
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
fn the_decoder_bounds_the_group_the_round_and_the_seat() {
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
