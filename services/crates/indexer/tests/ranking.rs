//! The players' ranking by crowns (#1228, part 5): on 100,000 generated players, every route's order and places against
//! a full sort of the same data (ties of one settlement, a season's reset, blocks above the served one, a rewind), each
//! answer checked against its wire type; then the routes' latency.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::collections::HashMap;
use std::time::Instant;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::event;
use paved_chain::reader::{Header, RawEvent};
use paved_indexer::seasons::crowns_at;
use paved_indexer::store::{Applied, Store};
use paved_protocol::wire::indexer::{RankingAmongAnswer, RankingPageAnswer, RankingPlaceAnswer};
use serde_json::{Value, json};

/// Season 1 from spring 2027 (`leagues.cairo`'s table), season 2 from its summer.
const SPRING: u64 = 1_805_574_281;
const SUMMER: u64 = 1_813_587_050;
const PLAYERS: u64 = 100_000;

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

fn felt(n: u64) -> String {
    format!("0x{n:064x}")
}

fn served(number: u64, timestamp: u64) -> Header {
    let hash = format!("0x{number:x}");
    let parent = hash.clone();
    Header {
        number,
        hash,
        parent,
        commitments: String::new(),
        timestamp,
    }
}

/// The body of `$target` at block `$head`, in summer, checked against its wire type `$ty` field for field.
macro_rules! get {
    ($ty:ty, $db:expr, $head:expr, $target:expr) => {{
        let target: &str = &$target;
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        let parts: Vec<&str> = path.split('/').collect();
        let read = paved_indexer::ranking::route(&parts, query).unwrap().unwrap();
        let body: Value = serde_json::from_str(&read($db, &served($head, SUMMER + 100), None).unwrap()).unwrap();
        let head = json!({"number": 1, "hash": "0x1", "timestamp": 1});
        let mut whole = json!({"version": 1, "status": "ok", "head": head, "behind": 0});
        whole.as_object_mut().unwrap().extend(body.as_object().unwrap().clone());
        let typed: $ty = serde_json::from_value(whole.clone()).unwrap();
        assert_eq!(serde_json::to_value(typed).unwrap(), whole);
        body
    }};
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

/// The reference: each player's counts in chain order, `(count, [block, tx, idx], time)`.
type History = HashMap<u64, Vec<(i64, [i64; 3], u64)>>;

/// The full sort at block `head`, in summer: each player at the count `crowns_at` gives then, by count descending, then
/// the first event of their last run of equal counts, then the player.
fn full_sort(history: &History, head: i64) -> Vec<(u64, i64)> {
    let mut all: Vec<(i64, [i64; 3], u64)> = Vec::new();
    for (&player, changes) in history {
        let changes: Vec<_> = changes.iter().filter(|(_, at, _)| at[0] <= head).collect();
        let Some(&&(last, _, rolled)) = changes.last() else {
            continue;
        };
        let run = changes
            .iter()
            .rev()
            .take_while(|(count, ..)| *count == last)
            .last()
            .unwrap();
        all.push((-crowns_at(last, 0, rolled, SPRING, SUMMER + 100), run.1, player));
    }
    all.sort_unstable();
    all.into_iter().map(|(crowns, _, player)| (player, -crowns)).collect()
}

/// `(player, crowns)` of each entry of an answer, checking its place from `first`.
fn entries(body: &Value, first: u64) -> Vec<(u64, i64)> {
    let all = body["entries"].as_array().unwrap().iter().enumerate();
    let entry = |(n, e): (usize, &Value)| {
        assert_eq!(e["place"], first + n as u64);
        let id = u64::from_str_radix(e["player_id"].as_str().unwrap().trim_start_matches("0x"), 16).unwrap();
        (id, e["crowns"].as_i64().unwrap())
    };
    all.map(entry).collect()
}

#[test]
fn every_route_is_a_full_sort_of_100_000_players() {
    let file = File(format!(
        "{}/paved-ranking-{}",
        std::env::temp_dir().display(),
        std::process::id()
    ));
    let mut store = Store::open(&file.0, true).unwrap();
    store
        .configure(&common::config(&json!({"options": {"contracts": ["matchmaker"]}})))
        .unwrap();
    let (mut n, mut history, mut paired) = (Numbers(1228), History::new(), Vec::new());
    // Blocks 1 to 20 in spring: each player's first count, 5,000 a block (many ties, one in 200 above the reset). Blocks
    // 21 to 30 in summer: 1,000 events each, NPCs among them: settlements (half of them leave both at one count), counts
    // set to the one the player has, new counts.
    for number in 1..=30_u64 {
        let time = if number <= 20 { SPRING } else { SUMMER } + number;
        let mut events = Vec::new();
        if number == 1 {
            events.push((event(Source::Matchmaker, "SeasonClockSet", &[], &[SPRING]), vec![]));
        }
        for p in 0..if number <= 20 { 5000 } else { 1000 } {
            let mut village = || match (number, n.below(50)) {
                (1..=20, _) => 0x1000 + (number - 1) * 5000 + p,
                (_, 0) => 1 + n.below(255),
                _ => 0x1000 + n.below(PLAYERS),
            };
            let (a, d) = (village(), village());
            let now = |v: &u64| history.get(v).and_then(|h| h.last()).map_or(0, |c| c.0 as u64);
            let count = if n.below(200) == 0 {
                5000 + n.below(1000)
            } else {
                n.below(5000)
            };
            let (name, keys, data, changes) = match (number, n.below(3)) {
                (21.., 0) if a != d => {
                    let other = if n.below(2) == 0 { count } else { n.below(5000) };
                    if number == 30 && other == count {
                        paired.extend([a, d]);
                    }
                    (
                        "CrownsSettled",
                        vec![a, d],
                        vec![1, 1, 1, 0, 0, count, other],
                        vec![(a, count), (d, other)],
                    )
                }
                (21.., 1) => ("CrownsSet", vec![a], vec![now(&a)], vec![(a, now(&a))]),
                _ => ("CrownsSet", vec![a], vec![count], vec![(a, count)]),
            };
            events.push((event(Source::Matchmaker, name, &keys, &data), changes));
        }
        let mut applied = Vec::new();
        for (index, (e, changes)) in events.into_iter().enumerate() {
            let (t, i) = (index as u64 / 100, index as u64 % 100);
            for (v, c) in changes.into_iter().filter(|(v, _)| *v > 255) {
                history
                    .entry(v)
                    .or_default()
                    .push((c as i64, [number as i64, t as i64, i as i64], time));
            }
            let kind = [Indexed::SeasonClockSet, Indexed::CrownsSet, Indexed::CrownsSettled];
            let event = kind
                .into_iter()
                .find(|k| paved_chain::selector(k.name()) == e.keys[0])
                .unwrap();
            let (transaction, block_hash) = (format!("0x{number:x}{t:x}"), format!("0x{number:x}"));
            let (source, keys, data) = (e.source, e.keys, e.data);
            let address = paved_chain::canonical(paved_chain::fake::address(source)).unwrap();
            let raw = RawEvent {
                source,
                address,
                keys,
                data,
                transaction,
                transaction_index: t,
                event_index: i,
                block: number,
                block_hash,
            };
            applied.push(Applied { raw, event });
        }
        store.apply(&served(number, time), &applied).unwrap();
    }
    let db = &rusqlite::Connection::open(&file.0).unwrap();

    // Pages: every one at the tip, some as of block 27 (three blocks late) and after a rewind to block 25.
    let pages = |head: u64, offsets: &mut dyn Iterator<Item = u64>| {
        let sorted = full_sort(&history, head as i64);
        for offset in offsets {
            let body = get!(
                RankingPageAnswer,
                db,
                head,
                format!("/v1/ranking/players?limit=100&offset={offset}")
            );
            assert_eq!(body["total"], sorted.len());
            let end = (offset as usize + 100).min(sorted.len());
            assert_eq!(
                entries(&body, offset + 1),
                sorted[offset as usize..end],
                "page {offset}, block {head}"
            );
        }
        sorted
    };
    let (tip, late) = (
        pages(30, &mut (0..PLAYERS).step_by(100)),
        pages(27, &mut [0, 50_000, 99_900].into_iter()),
    );
    // Places: each player left at one count with the other by the last block's settlements (a tie at one event), and
    // 100 others, at the tip and as of block 27.
    let places: HashMap<u64, usize> = tip.iter().enumerate().map(|(at, (p, _))| (*p, at)).collect();
    let sample: Vec<usize> = (0..100).map(|_| n.below(PLAYERS) as usize).collect();
    let tip_places = paired
        .iter()
        .filter(|p| **p > 255)
        .map(|p| places[p])
        .chain(sample.iter().copied());
    for (head, sorted, at) in tip_places
        .map(|at| (30, &tip, at))
        .chain(sample.iter().map(|at| (27, &late, *at)))
    {
        let body = get!(
            RankingPlaceAnswer,
            db,
            head,
            format!("/v1/ranking/players/{}", felt(sorted[at].0))
        );
        assert_eq!(
            entries(&json!({"entries": [body["entry"]]}), at as u64 + 1),
            [sorted[at]]
        );
    }
    // Among: 501 players, 6 of them NPCs or unknown.
    let mut listed: Vec<u64> = (0..495).map(|_| tip[n.below(PLAYERS) as usize].0).collect();
    listed.extend([1, 2, 255, 0x0fff, 0x1000 + PLAYERS, 0x2000 + PLAYERS]);
    let target = format!(
        "/v1/ranking/among?players={}",
        listed.iter().map(|p| felt(*p)).collect::<Vec<_>>().join(",")
    );
    let mut expected: Vec<(usize, u64)> = listed.iter().filter_map(|p| Some((*places.get(p)?, *p))).collect();
    expected.sort_unstable();
    expected.dedup();
    let among = get!(RankingAmongAnswer, db, 30, target);
    assert_eq!(
        entries(&among, 1),
        expected.iter().map(|(at, _)| tip[*at]).collect::<Vec<_>>()
    );
    store.rewind(25).unwrap();
    pages(25, &mut (0..PLAYERS).step_by(10_000));

    // The latency at the tip (block 25): the median and the largest of 21 reads of each route.
    let last = felt(full_sort(&history, 25).last().unwrap().0);
    let page = |offset| format!("/v1/ranking/players?limit=100&offset={offset}");
    for target in [page(0), page(99_900), format!("/v1/ranking/players/{last}"), target] {
        let (path, query) = target.split_once('?').unwrap_or((&target, ""));
        let parts: Vec<&str> = path.split('/').collect();
        let mut times: Vec<f64> = (0..21)
            .map(|_| {
                let read = paved_indexer::ranking::route(&parts, query).unwrap().unwrap();
                let start = Instant::now();
                read(db, &served(25, SUMMER + 100), None).unwrap();
                start.elapsed().as_secs_f64() * 1000.0
            })
            .collect();
        times.sort_by(f64::total_cmp);
        eprintln!(
            "latency {}: median {:.2} ms, max {:.2} ms",
            &target[..48.min(target.len())],
            times[10],
            times[20]
        );
    }
}
