//! Trial and the Puzzle (#1229, part 1): Trial's events through the fake node, the store's checks against the contract's
//! flags and claims (each a halt), a reorg, the decoder's ranges, and the route `/v1/puzzle/standing` against its
//! generated wire type.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::PuzzleStandingAnswer;
use serde_json::{Value, json};

const A1: &str = "0x00000000000000000000000000000000000000000000000000000000000000a1";
const A2: &str = "0x00000000000000000000000000000000000000000000000000000000000000a2";
/// Day 11 (the fake node's first blocks are at 1,000,000 s), its context and its end.
const DAY: u64 = 11;
const CONTEXT: u64 = 1 + DAY * 256;
const END: u64 = (DAY + 1) * 86_400;

struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

/// The indexer of a node (with a Trial) that mined `blocks` (each one transaction; `None` moves the clock past day 11).
async fn followed(name: &str, blocks: Vec<Option<Vec<FakeEvent>>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        for block in blocks {
            match block {
                Some(block) => _ = n.mine(vec![block]),
                None => n.time = END,
            }
        }
    });
    let file = File(format!(
        "{}/paved-puzzle-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    ));
    let s = json!({"options": {"depth": 1000, "contracts": ["trial"]}});
    let store = paved_indexer::store::Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(
        common::chain(&node, &s),
        store,
        &common::config(&s),
        common::options(&s),
    )
    .unwrap();
    indexer.settle().await.unwrap();
    (indexer, node, file)
}

/// The standing of `query` at the served block, checked against its wire type field for field.
fn standing(indexer: &Indexer, file: &File, query: &str) -> Value {
    let read = paved_indexer::puzzle::route(&["", "v1", "puzzle", "standing"], query)
        .unwrap()
        .unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let a: Value = serde_json::from_str(&read(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    let mut whole = json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}});
    whole.as_object_mut().unwrap().extend(a.as_object().unwrap().clone());
    whole["behind"] = json!(0);
    let typed: PuzzleStandingAnswer = serde_json::from_value(whole.clone()).unwrap();
    assert_eq!(serde_json::to_value(typed).unwrap(), whole);
    a
}

fn player(p: &str) -> u64 {
    u64::from_str_radix(&p[50..], 16).unwrap()
}

fn started(game: u64, p: &str) -> FakeEvent {
    event(Source::Trial, "TrialStarted", &[game, player(p)], &[CONTEXT, 0x5eed])
}

/// A game of day 11 that ends ranked: its record (order, best, leader), then its end.
fn ranked(game: u64, p: &str, score: u64, order: u64, flags: [u64; 2]) -> Vec<FakeEvent> {
    let data = [game, score, 1_000_000 + order, order, flags[0], flags[1]];
    vec![
        event(Source::Trial, "PuzzleRecorded", &[DAY, player(p)], &data),
        event(Source::Trial, "TrialOver", &[game, player(p)], &[CONTEXT, score, 1]),
    ]
}

fn claimed(p: &str) -> FakeEvent {
    event(Source::Trial, "PuzzlePrizeClaimed", &[player(p)], &[DAY, 250])
}

/// a1 scores 30, a2 ties it later (second), then scores 40 (first); a1's 20 is no best; a1's last game ends late.
fn day() -> Vec<Option<Vec<FakeEvent>>> {
    vec![
        Some(vec![started(1, A1), started(2, A2)]),
        Some(ranked(1, A1, 30, 1, [1, 1])),
        Some(ranked(2, A2, 30, 2, [1, 0])),
        Some([vec![started(3, A2)], ranked(3, A2, 40, 3, [1, 1])].concat()),
        Some([vec![started(4, A1)], ranked(4, A1, 20, 4, [0, 0]), vec![started(5, A1)]].concat()),
        None,
        Some(vec![
            event(Source::Trial, "TrialOver", &[5, player(A1)], &[CONTEXT, 50, 0]),
            claimed(A2),
        ]),
    ]
}

#[tokio::test]
async fn the_standing_ranks_the_day_as_the_contract_and_a_reorg_undoes_a_result() {
    let (mut indexer, node, file) = followed("standing", day()[..5].to_vec()).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let entry = |place: u64, p: &str, score: u64| json!({"place": place, "player_id": p, "name": null, "score": score});
    let seed = "0x0000000000000000000000000000000000000000000000000000000000005eed";
    let expected = |entries: Value, me: Value| json!({"day": DAY, "ends_at": END, "seed": seed, "entries": entries, "players": 2, "me": me, "next_offset": null});
    let me = json!({"place": 2, "score": 30});
    let both = json!([entry(1, A2, 40), entry(2, A1, 30)]);
    assert_eq!(
        standing(&indexer, &file, &format!("day=11&viewer={A1}")),
        expected(both, me)
    );
    // A page; the day of the served block (day 11 here); a viewer with no result.
    let page = standing(&indexer, &file, &format!("limit=1&offset=1&viewer={A2}"));
    assert_eq!(
        (&page["entries"], &page["me"]),
        (&json!([entry(2, A1, 30)]), &json!({"place": 1, "score": 40}))
    );
    let first = standing(&indexer, &file, "day=11&limit=1");
    assert_eq!(first["next_offset"], 1);
    let other = standing(
        &indexer,
        &file,
        "day=12&viewer=0x00000000000000000000000000000000000000000000000000000000000000a3",
    );
    assert_eq!(
        (&other["seed"], &other["players"], &other["me"]),
        (&Value::Null, &json!(0), &Value::Null)
    );
    // a2's 40 and a1's 20 replaced by empty blocks: the tie ranks a1 first, the earlier result.
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    let tie = json!([entry(1, A1, 30), entry(2, A2, 30)]);
    assert_eq!(
        standing(&indexer, &file, &format!("day=11&viewer={A1}")),
        expected(tie, json!({"place": 1, "score": 30}))
    );
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let mut early = day();
    early.remove(5);
    let cases = [
        (
            "unknown",
            vec![Some(ranked(9, A1, 30, 1, [1, 1]))],
            "game 9 is not this player's Puzzle game of day 11",
        ),
        (
            "order",
            [&day()[..3], &[Some(ranked(2, A2, 30, 1, [1, 0]))]].concat(),
            "order 1 after order 2",
        ),
        (
            "leader",
            vec![day()[0].clone(), Some(ranked(1, A1, 30, 1, [1, 0]))],
            "the ranking gives (true, true)",
        ),
        (
            "best",
            [
                &day()[..4],
                &[Some([vec![started(6, A2)], ranked(6, A2, 35, 4, [1, 0])].concat())],
            ]
            .concat(),
            "the ranking gives (false, false)",
        ),
        (
            "claim",
            [&day()[..6], &[Some(vec![claimed(A1)])]].concat(),
            "its first is Some",
        ),
        ("early", early, "the day ends at 1036800"),
        (
            "twice",
            [day(), vec![Some(vec![claimed(A2)])]].concat(),
            "day 11 is claimed already",
        ),
        (
            "over",
            vec![Some(vec![event(
                Source::Trial,
                "TrialOver",
                &[1, 0xa1],
                &[CONTEXT, 0, 0],
            )])],
            "was not started",
        ),
    ];
    for (name, blocks, why) in cases {
        let (indexer, _, _file) = followed(name, blocks).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(why), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_context_the_order_and_the_prize() {
    let check = |event: Indexed, e: FakeEvent| paved_indexer::decode::check(event, &e.keys, &e.data).err().map(|e| e.0);
    let start = |context: u64| event(Source::Trial, "TrialStarted", &[1, 0xa1], &[context, 1]);
    assert_eq!(check(Indexed::TrialStarted, start(CONTEXT)), None);
    for context in [CONTEXT - 1, 4, 1 << 48 | 1] {
        assert!(
            check(Indexed::TrialStarted, start(context))
                .unwrap()
                .contains("not a kind of 1 to 3")
        );
    }
    let record = event(Source::Trial, "PuzzleRecorded", &[DAY, 0xa1], &[1, 30, 1, 0, 1, 1]);
    assert!(check(Indexed::PuzzleRecorded, record).unwrap().contains("order 0"));
    let prize = event(Source::Trial, "PuzzlePrizeClaimed", &[0xa1], &[DAY, 100]);
    assert!(
        check(Indexed::PuzzlePrizeClaimed, prize)
            .unwrap()
            .contains("100 cobbles, not 250")
    );
}
