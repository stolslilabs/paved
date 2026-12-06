//! The players' ranking by crowns (#1228, part 5): the Matchmaker's events through the fake node and a reorg, the routes
//! checked against their generated wire types, and on 100,000 generated players the order and the places against a full
//! sort of the same data, with the routes' latency.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::collections::HashMap;
use std::time::Instant;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_chain::reader::{Header, RawEvent};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::{Applied, Store};
use paved_protocol::wire::indexer::{RankingAmongAnswer, RankingPageAnswer, RankingPlaceAnswer};
use serde_json::{Value, json};

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl File {
    fn new(name: &str) -> File {
        let dir = std::env::temp_dir().display().to_string();
        File(format!("{dir}/paved-ranking-{}-{name}", std::process::id()))
    }
}

impl Drop for File {
    fn drop(&mut self) {
        _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

fn felt(n: u64) -> String {
    format!("0x{n:064x}")
}

fn served(number: u64) -> Header {
    let hash = format!("0x{number:x}");
    Header {
        number,
        hash: hash.clone(),
        parent: hash,
        commitments: String::new(),
        timestamp: 1,
    }
}

/// The body of `path?query` read at block `head`.
fn body(db: &rusqlite::Connection, head: u64, target: &str) -> Value {
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    let parts: Vec<&str> = path.split('/').collect();
    let read = paved_indexer::ranking::route(&parts, query).unwrap().unwrap();
    serde_json::from_str(&read(db, &served(head), None).unwrap()).unwrap()
}

/// The body of `$target` at block `$head`, checked against its wire type `$ty` field for field (in the envelope).
macro_rules! get {
    ($ty:ty, $db:expr, $head:expr, $target:expr) => {{
        let body = body($db, $head, $target);
        let mut whole =
            json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
        whole.as_object_mut().unwrap().extend(body.as_object().unwrap().clone());
        let typed: $ty = serde_json::from_value(whole.clone()).unwrap();
        assert_eq!(serde_json::to_value(typed).unwrap(), whole);
        body
    }};
}

/// Entries as a test reads them: `place player crowns`, the player as its last hex digits.
fn entries(body: &Value) -> Vec<String> {
    let short = |e: &Value| {
        e["player_id"]
            .as_str()
            .unwrap()
            .trim_start_matches("0x")
            .trim_start_matches('0')
            .to_owned()
    };
    let line = |e: &Value| format!("{} {} {}", e["place"], short(e), e["crowns"]);
    body["entries"].as_array().unwrap().iter().map(line).collect()
}

fn set(village: u64, crowns: u64) -> FakeEvent {
    event(Source::Matchmaker, "CrownsSet", &[village], &[crowns])
}

#[tokio::test]
async fn the_ranking_follows_the_crowns_as_of_the_served_block_and_a_reorg_undoes_them() {
    // Players above the NPCs' addresses (1 to 255).
    let (a, b, c, d, npc) = (0xa10, 0xb20, 0xc30, 0xd40, 0x5);
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![set(a, 100), set(b, 100), set(c, 50), set(npc, 300)]]);
        // C beats A (C 120, A 80); B set to the count it has keeps its place; D reaches B's count after B.
        let settled = event(
            Source::Matchmaker,
            "CrownsSettled",
            &[c, a],
            &[3, 25, 5, 70, 20, 120, 80],
        );
        n.mine(vec![vec![settled, set(b, 100), set(d, 100)]]);
    });
    let scenario = json!({"options": {"depth": 1000, "contracts": ["matchmaker"]}});
    let file = File::new("follow");
    let store = Store::open(&file.0, true).unwrap();
    let (chain, options) = (common::chain(&node, &scenario), common::options(&scenario));
    let mut indexer = Indexer::new(chain, store, &common::config(&scenario), options).unwrap();
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let db = rusqlite::Connection::open(&file.0).unwrap();

    let page = get!(RankingPageAnswer, &db, 2, "/v1/ranking/players");
    assert_eq!(entries(&page), ["1 c30 120", "2 b20 100", "3 d40 100", "4 a10 80"]);
    assert_eq!((&page["total"], &page["next_offset"]), (&json!(4), &Value::Null));
    let page = get!(RankingPageAnswer, &db, 2, "/v1/ranking/players?limit=2&offset=1");
    assert_eq!(entries(&page), ["2 b20 100", "3 d40 100"]);
    assert_eq!(page["next_offset"], 3);
    let place = get!(RankingPlaceAnswer, &db, 2, &format!("/v1/ranking/players/{}", felt(a)));
    assert_eq!((&place["entry"]["place"], &place["total"]), (&json!(4), &json!(4)));
    let unknown = get!(
        RankingPlaceAnswer,
        &db,
        2,
        &format!("/v1/ranking/players/{}", felt(npc))
    );
    assert_eq!(unknown["entry"], Value::Null);
    let listed = [a, d, npc, 0xe50].map(felt).join(",");
    let among = get!(
        RankingAmongAnswer,
        &db,
        2,
        &format!("/v1/ranking/among?players={listed}")
    );
    assert_eq!(entries(&among), ["1 d40 100", "2 a10 80"]);

    // Served at block 1 (the store a block ahead): A, C and D are read as they stood then.
    let page = get!(RankingPageAnswer, &db, 1, "/v1/ranking/players");
    assert_eq!(entries(&page), ["1 a10 100", "2 b20 100", "3 c30 50"]);
    let place = get!(RankingPlaceAnswer, &db, 1, &format!("/v1/ranking/players/{}", felt(c)));
    assert_eq!(place["entry"]["place"], 3);
    let late = get!(RankingPlaceAnswer, &db, 1, &format!("/v1/ranking/players/{}", felt(d)));
    assert_eq!((&late["entry"], &late["total"]), (&Value::Null, &json!(3)));

    // A reorg replaces block 2: A alone rises to 200, the others stand as in block 1.
    node.with(|n| n.reorg(1, vec![vec![vec![set(a, 200)]]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let page = get!(RankingPageAnswer, &db, 2, "/v1/ranking/players");
    assert_eq!(entries(&page), ["1 a10 200", "2 b20 100", "3 c30 50"]);
    let rows = indexer.store().dump().unwrap()["ranking"].clone();
    let rows: Vec<String> = rows
        .as_array()
        .unwrap()
        .iter()
        .map(|r| format!("{} {}", r["crowns"], r["block"]))
        .collect();
    assert_eq!(rows, ["200 2", "100 1", "50 1"]);
}

/// A generator of numbers (a 64-bit LCG, Knuth's MMIX constants): the same set at every run.
struct Numbers(u64);

impl Numbers {
    fn below(&mut self, n: u64) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 33) % n
    }
}

/// The reference: each player's counts in chain order, `(count, [block, tx, idx])`.
type History = HashMap<u64, Vec<(i64, [i64; 3])>>;

/// The full sort at `head`: each player's standing (the first event of their last run of equal counts), by count
/// descending, then that event's position.
fn full_sort(history: &History, head: i64) -> Vec<(u64, i64)> {
    let mut all: Vec<(i64, [i64; 3], u64)> = history
        .iter()
        .filter_map(|(player, changes)| {
            let changes: Vec<_> = changes.iter().filter(|(_, at)| at[0] <= head).collect();
            let &&(last, _) = changes.last()?;
            let run = changes.iter().rev().take_while(|(count, _)| *count == last).last()?;
            Some((-last, run.1, *player))
        })
        .collect();
    all.sort_unstable();
    all.into_iter().map(|(crowns, _, player)| (player, -crowns)).collect()
}

const PLAYERS: u64 = 100_000;

#[test]
fn the_order_and_places_are_a_full_sort_of_100_000_players() {
    let file = File::new("sort");
    let mut store = Store::open(&file.0, true).unwrap();
    store
        .configure(&common::config(&json!({"options": {"contracts": ["matchmaker"]}})))
        .unwrap();
    let mut numbers = Numbers(1228);
    let mut history = History::new();
    // Blocks 1 to 20: each player's first count, 5,000 a block, from 0 to 2,999 (many ties). Blocks 21 to 30: 1,000
    // counts each, a third of them the count the player has (their place kept), the others new (NPCs among them).
    let mut block = |number: u64, events: Vec<(u64, u64)>, history: &mut History| {
        let applied: Vec<Applied> = events
            .iter()
            .enumerate()
            .map(|(index, &(village, crowns))| {
                let e = set(village, crowns);
                let raw = RawEvent {
                    source: e.source,
                    keys: e.keys,
                    data: e.data,
                    transaction: format!("0x{number:x}{index:x}"),
                    transaction_index: index as u64 / 100,
                    event_index: index as u64 % 100,
                    block: number,
                    block_hash: format!("0x{number:x}"),
                };
                let at = [number as i64, (index / 100) as i64, (index % 100) as i64];
                if village > 255 {
                    history.entry(village).or_default().push((crowns as i64, at));
                }
                Applied {
                    raw,
                    event: Indexed::CrownsSet,
                }
            })
            .collect();
        let header = Header {
            timestamp: number,
            ..served(number)
        };
        store.apply(&header, &applied).unwrap();
    };
    for number in 1..=20 {
        let first = (number - 1) * PLAYERS / 20;
        let events = (first..first + PLAYERS / 20)
            .map(|p| (0x1000 + p, numbers.below(3000)))
            .collect();
        block(number, events, &mut history);
    }
    for number in 21..=30 {
        let events = (0..1000)
            .map(|_| {
                let village = if numbers.below(50) == 0 {
                    1 + numbers.below(255)
                } else {
                    0x1000 + numbers.below(PLAYERS)
                };
                let now = history
                    .get(&village)
                    .and_then(|h| h.last())
                    .map_or(0, |(c, _)| *c as u64);
                (
                    village,
                    if numbers.below(3) == 0 {
                        now
                    } else {
                        numbers.below(3000)
                    },
                )
            })
            .collect();
        block(number, events, &mut history);
    }
    let db = rusqlite::Connection::open(&file.0).unwrap();

    // The whole order at the tip, page by page; then the pages and places as of block 27 (three blocks late).
    let pages = |head: u64, offsets: &mut dyn Iterator<Item = u64>| {
        let expected = full_sort(&history, head as i64);
        for offset in offsets {
            let body = get!(
                RankingPageAnswer,
                &db,
                head,
                &format!("/v1/ranking/players?limit=100&offset={offset}")
            );
            assert_eq!(body["total"], expected.len());
            let got: Vec<(u64, i64)> = body["entries"]
                .as_array()
                .unwrap()
                .iter()
                .enumerate()
                .map(|(n, e)| {
                    assert_eq!(e["place"], offset + n as u64 + 1);
                    let id =
                        u64::from_str_radix(e["player_id"].as_str().unwrap().trim_start_matches("0x"), 16).unwrap();
                    (id, e["crowns"].as_i64().unwrap())
                })
                .collect();
            let end = (offset as usize + 100).min(expected.len());
            assert_eq!(
                got,
                expected[offset as usize..end],
                "the page at {offset}, block {head}"
            );
        }
        expected
    };
    let expected = pages(30, &mut (0..PLAYERS).step_by(100));
    assert_eq!(expected.len() as u64, PLAYERS);
    let at_27 = pages(27, &mut [0, 100, 50_000, 99_900].into_iter());
    for head in [30, 27] {
        let sorted = if head == 30 { &expected } else { &at_27 };
        for _ in 0..200 {
            let place = numbers.below(PLAYERS) as usize;
            let (player, crowns) = sorted[place];
            let body = get!(
                RankingPlaceAnswer,
                &db,
                head,
                &format!("/v1/ranking/players/{}", felt(player))
            );
            assert_eq!(
                (&body["entry"]["place"], &body["entry"]["crowns"]),
                (&json!(place + 1), &json!(crowns))
            );
        }
    }

    // A rewind to block 25: the rows written above it are rebuilt, and the tip's order is block 25's.
    store.rewind(25).unwrap();
    pages(25, &mut (0..PLAYERS).step_by(10_000));

    // The latency at the tip (block 25, five blocks of late rows gone): the median of 21 reads of each route.
    let listed: Vec<String> = (0..501).map(|_| felt(0x1000 + numbers.below(PLAYERS))).collect();
    let last = felt(full_sort(&history, 25).last().unwrap().0);
    let targets = [
        "/v1/ranking/players?limit=100".to_owned(),
        "/v1/ranking/players?limit=100&offset=99900".to_owned(),
        format!("/v1/ranking/players/{last}"),
        format!("/v1/ranking/among?players={}", listed.join(",")),
    ];
    for target in targets {
        let (path, query) = target.split_once('?').unwrap_or((&target, ""));
        let parts: Vec<&str> = path.split('/').collect();
        let mut times: Vec<f64> = (0..21)
            .map(|_| {
                let read = paved_indexer::ranking::route(&parts, query).unwrap().unwrap();
                let start = Instant::now();
                read(&db, &served(25), None).unwrap();
                start.elapsed().as_secs_f64() * 1000.0
            })
            .collect();
        times.sort_by(f64::total_cmp);
        eprintln!(
            "latency {}: median {:.2} ms, max {:.2} ms",
            &target[..target.len().min(48)],
            times[10],
            times[20]
        );
    }
}
