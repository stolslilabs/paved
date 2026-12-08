//! A player's records (#1228, part 5b): generated Challenge games over four seasons, the route's Stats and Hall of Fame
//! against sums and counts the test keeps itself (as of the tip, as of an earlier block, after a rewind), each answer
//! checked against its wire type; the store's halts and the decoder's refusals; then the route's latency for a player of
//! 1,200 structures among 201,200 rows.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::collections::BTreeMap;
use std::time::Instant;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::event;
use paved_chain::reader::{Header, RawEvent};
use paved_indexer::store::{Applied, Error, Store};
use paved_protocol::wire::indexer::PlayerRecordsAnswer;
use serde_json::{Value, json};

/// Seasons 1, 2 and 4 of a clock set to spring 2027 (`leagues.cairo`'s table); season 3 (autumn) has no closing.
const SPRING: u64 = 1_805_574_281;
const SUMMER: u64 = 1_813_587_050;
const WINTER: u64 = 1_829_443_330;
const NOW: u64 = WINTER + 100_000;
/// The players: two with records, one with a count only, and the many of the latency's measure.
const A: u64 = 0xa1;
const B: u64 = 0xa2;
const C: u64 = 0xa3;
/// `Scored`'s categories in the Stats' order, City, Road, Forest, Wonder.
const CATEGORIES: [(u64, &str); 4] = [(3, "City"), (2, "Road"), (1, "Forest"), (5, "Wonder")];

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

fn header(number: u64, timestamp: u64) -> Header {
    let hash = format!("0x{number:x}");
    Header {
        number,
        parent: hash.clone(),
        hash,
        commitments: String::new(),
        timestamp,
    }
}

fn felt(n: u64) -> String {
    format!("0x{n:064x}")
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

/// An event to apply: its source, name, keys and data.
type Event = (Source, &'static str, Vec<u64>, Vec<u64>);

/// The store and its blocks: each applied at its number and time, its events one transaction each.
struct Chain {
    store: Store,
    number: u64,
}

impl Chain {
    fn applied(number: u64, events: &[Event]) -> Vec<Applied> {
        let applied = events.iter().enumerate().map(|(t, (source, name, keys, data))| {
            let e = event(*source, name, keys, data);
            let event = Indexed::ALL.into_iter().find(|k| k.name() == *name).unwrap();
            let address = paved_chain::canonical(paved_chain::fake::address(*source)).unwrap();
            let raw = RawEvent {
                source: *source,
                address,
                keys: e.keys,
                data: e.data,
                transaction: format!("0x{number:x}{t:x}"),
                transaction_index: t as u64,
                event_index: 0,
                block: number,
                block_hash: format!("0x{number:x}"),
            };
            assert!(paved_indexer::decode::check(event, &raw.keys, &raw.data).unwrap());
            Applied { raw, event }
        });
        applied.collect()
    }

    fn mine(&mut self, time: u64, events: &[Event]) -> paved_indexer::store::Result<()> {
        self.number += 1;
        let result = self
            .store
            .apply(&header(self.number, time), &Self::applied(self.number, events));
        if result.is_err() {
            self.number -= 1;
        }
        result
    }
}

/// The Challenge's game `game` of `player`: its spawn, its end.
fn spawned(game: u64, player: u64) -> Event {
    (Source::Challenge, "GameSpawned", vec![game, player], vec![1, 1, 1, 0])
}

fn over(game: u64, player: u64) -> Event {
    (Source::Challenge, "GameOver", vec![game, player, 1], vec![1, 0, 1, 2])
}

fn scored(game: u64, winner: u64, category: u64, points: u64) -> Event {
    (
        Source::Challenge,
        "Scored",
        vec![game],
        vec![winner, category, 3, points],
    )
}

/// The reference: each closing `(block, player, season, category, points)`, and each count `(block, player, time,
/// crowns)`.
#[derive(Default)]
struct Reference {
    closings: Vec<(u64, u64, u64, u64, u64)>,
    counts: Vec<(u64, u64, u64, i64)>,
}

/// A span's figures from its closings, as the route writes them (`span` of `records.rs`), after `head`'s fields.
fn span(mut head: serde_json::Map<String, Value>, closings: &[(u64, u64)]) -> Value {
    let figures = |of: &mut dyn Iterator<Item = u64>| {
        let points: Vec<u64> = of.collect();
        (
            points.iter().sum::<u64>(),
            points.iter().copied().max().unwrap_or(0),
            points.len(),
        )
    };
    let structures: Vec<Value> = CATEGORIES
        .iter()
        .map(|(c, name)| {
            let (points, best, closed) = figures(&mut closings.iter().filter(|(k, _)| k == c).map(|(_, p)| *p));
            json!({"category": name, "points": points, "best": best, "closed": closed})
        })
        .collect();
    let (points, best, closed) = figures(&mut closings.iter().map(|(_, p)| *p));
    head.extend([
        ("points".into(), json!(points)),
        ("best".into(), json!(best)),
        ("closed".into(), json!(closed)),
        ("structures".into(), json!(structures)),
    ]);
    Value::Object(head)
}

impl Reference {
    /// `player`'s records as of block `head`, at `NOW` (season 4).
    fn records(&self, player: u64, head: u64, hall: &[(u64, u64, i64)]) -> Value {
        let mine: Vec<_> = self.closings.iter().filter(|c| c.1 == player && c.0 <= head).collect();
        let mut seasons: BTreeMap<u64, Vec<(u64, u64)>> = BTreeMap::new();
        for (_, _, season, category, points) in &mine {
            seasons.entry(*season).or_default().push((*category, *points));
        }
        let seasons: Vec<Value> = seasons
            .into_iter()
            .map(|(season, closings)| span(json!({"season": season}).as_object().unwrap().clone(), &closings))
            .collect();
        let all: Vec<(u64, u64)> = mine.iter().map(|c| (c.3, c.4)).collect();
        let hall: Vec<Value> = hall
            .iter()
            .map(|(season, league, crowns)| json!({"season": season, "league": league, "crowns": crowns}))
            .collect();
        json!({"player_id": felt(player), "season": 4, "seasons": seasons, "all_time": span(Default::default(), &all),
            "hall_of_fame": hall})
    }
}

/// The body of `/v1/players/{player}/records` at block `head` and `NOW`, checked against its wire type field for field.
fn records(db: &rusqlite::Connection, head: u64, player: u64) -> Value {
    let target = format!("/v1/players/{}/records", felt(player));
    let parts: Vec<&str> = target.split('/').collect();
    let read = paved_indexer::records::route(&parts, "").unwrap().unwrap();
    let body: Value = serde_json::from_str(&read(db, &header(head, NOW), None).unwrap()).unwrap();
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(body.as_object().unwrap().clone());
    let typed: PlayerRecordsAnswer = serde_json::from_value(whole.clone()).unwrap();
    assert_eq!(serde_json::to_value(typed).unwrap(), whole);
    body
}

fn opened(name: &str) -> (File, Chain) {
    let file = File(format!(
        "{}/paved-records-{name}-{}",
        std::env::temp_dir().display(),
        std::process::id()
    ));
    let mut store = Store::open(&file.0, true).unwrap();
    store
        .configure(&common::config(&json!({"options": {"contracts": ["matchmaker"]}})))
        .unwrap();
    (file, Chain { store, number: 0 })
}

/// Games of A and B in seasons 1, 2 and 4, each closing some tens of structures (ties among them), A's and C's counts.
fn generated(chain: &mut Chain) -> Reference {
    let (mut n, mut reference, mut game) = (Numbers(1228), Reference::default(), 0);
    let clock = (Source::Matchmaker, "SeasonClockSet", vec![], vec![SPRING]);
    chain.mine(SPRING, &[clock]).unwrap();
    let counts: [(u64, u64, i64); 3] = [(SPRING + 10, A, 7000), (SUMMER + 10, C, 800), (WINTER + 10, A, 450)];
    for (season, start) in [(1, SPRING), (2, SUMMER), (4, WINTER)] {
        for (at, player, crowns) in counts.iter().filter(|c| c.0 == start + 10) {
            let set = (Source::Matchmaker, "CrownsSet", vec![*player], vec![*crowns as u64]);
            chain.mine(*at, &[set]).unwrap();
            reference.counts.push((chain.number, *player, *at, *crowns));
        }
        for player in [A, B] {
            for _ in 0..3 {
                game += 1;
                let time = start + 100 + game;
                chain.mine(time, &[spawned(game, player)]).unwrap();
                for _ in 0..4 {
                    let mut events = Vec::new();
                    for _ in 0..10 {
                        let category = CATEGORIES[n.below(4) as usize].0;
                        let tie = n.below(20) == 0;
                        let points = if tie { 0 } else { n.below(500) };
                        events.push(scored(game, if tie { 0 } else { player }, category, points));
                        reference
                            .closings
                            .push((chain.number + 1, player, season, category, points));
                    }
                    chain.mine(time, &events).unwrap();
                }
                chain.mine(time, &[over(game, player)]).unwrap();
            }
        }
    }
    reference
}

#[test]
fn the_records_are_the_sums_of_the_closings_and_the_hall_of_fame_the_counts_at_each_season_s_end() {
    let (file, mut chain) = opened("route");
    let reference = generated(&mut chain);
    let (tip, db) = (chain.number, rusqlite::Connection::open(&file.0).unwrap());
    // A: 7,000 crowns in spring, reset to 5,000 at summer's end, 450 in winter. B: no count. C: 800 from summer.
    let hall_a = [(1, 22, 7000), (2, 22, 5000), (3, 22, 5000), (4, 1, 450)];
    assert_eq!(records(&db, tip, A), reference.records(A, tip, &hall_a));
    assert_eq!(records(&db, tip, B), reference.records(B, tip, &[]));
    assert_eq!(
        records(&db, tip, C),
        reference.records(C, tip, &[(2, 4, 800), (3, 4, 800), (4, 4, 800)])
    );
    let none = records(&db, tip, 0xdead);
    assert_eq!((&none["seasons"], &none["all_time"]["closed"]), (&json!([]), &json!(0)));

    // As of a block in summer: winter's closings and count are not served yet.
    let summer = reference.counts.iter().find(|c| c.1 == C).unwrap().0 + 20;
    let hall = [(1, 22, 7000), (2, 22, 5000), (3, 22, 5000), (4, 22, 5000)];
    assert_eq!(records(&db, summer, A), reference.records(A, summer, &hall));

    // A rewind to that block drops them.
    chain.store.rewind(summer as i64).unwrap();
    assert_eq!(records(&db, tip, A), reference.records(A, summer, &hall));
    assert_eq!(records(&db, tip, B), reference.records(B, summer, &[]));
}

#[test]
fn a_closing_of_no_game_under_way_or_of_another_player_halts() {
    let (_file, mut chain) = opened("halts");
    chain.mine(SPRING, &[spawned(1, A), spawned(2, B)]).unwrap();
    chain.mine(SPRING, &[scored(1, A, 3, 40), scored(2, 0, 2, 0)]).unwrap();
    let halts = [scored(9, A, 3, 40), scored(1, B, 3, 40), over(1, A)];
    for (n, halt) in halts.iter().enumerate().take(2) {
        let result = chain.mine(SPRING, std::slice::from_ref(halt));
        assert!(
            matches!(result, Err(Error::Halt(ref why)) if why.contains("no such game under way")),
            "{n}: {result:?}"
        );
    }
    chain.mine(SPRING, &[halts[2].clone()]).unwrap();
    let result = chain.mine(SPRING, &[scored(1, A, 3, 40)]);
    assert!(
        matches!(result, Err(Error::Halt(_))),
        "a closing after the game's end: {result:?}"
    );
}

#[test]
fn the_decoder_refuses_a_category_that_does_not_score_and_points_to_nobody() {
    let refused = |data: [u64; 4]| {
        let e = event(Source::Challenge, "Scored", &[1], &data);
        paved_indexer::decode::check(Indexed::Scored, &e.keys, &e.data)
            .unwrap_err()
            .0
    };
    assert!(refused([A, 4, 3, 10]).contains("category 4, not a structure that scores"));
    assert!(refused([A, 0, 3, 10]).contains("category 0"));
    assert!(refused([A, 6, 3, 10]).contains("category 6"));
    assert!(refused([0, 3, 3, 10]).contains("10 points to player 0"));
    let e = event(Source::Challenge, "Scored", &[1], &[0, 1, 3, 0]);
    assert!(paved_indexer::decode::check(Indexed::Scored, &e.keys, &e.data).unwrap());
}

/// The route's latency for a player of 1,200 structures over six seasons, among 1,000 others of 200 each (201,200 rows
/// in all): the median of 21 reads, printed.
#[test]
fn the_route_s_latency_for_a_long_time_player() {
    let (file, mut chain) = opened("latency");
    let clock = (Source::Matchmaker, "SeasonClockSet", vec![], vec![SPRING]);
    chain.mine(SPRING, &[clock]).unwrap();
    let (mut n, mut game) = (Numbers(5), 0);
    // Six seasons of the heavy player: 200 structures each, in 5 games of 40.
    for season in 0..6_u64 {
        let time = paved_indexer::seasons::season_start(SPRING, season as u32 + 1) + 10;
        let set = (Source::Matchmaker, "CrownsSet", vec![A], vec![1000 + 500 * season]);
        let mut events = vec![set];
        let players = if season == 5 { 1001 } else { 1 };
        for p in 0..players {
            let player = if p == 0 { A } else { 0x1000 + p };
            for _ in 0..5 {
                game += 1;
                events.push(spawned(game, player));
                for _ in 0..40 {
                    events.push(scored(game, player, CATEGORIES[n.below(4) as usize].0, n.below(10_000)));
                }
                events.push(over(game, player));
            }
            if events.len() > 5_000 {
                chain.mine(time, &std::mem::take(&mut events)).unwrap();
            }
        }
        chain.mine(time, &events).unwrap();
    }
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let rows: i64 = db.query_row("SELECT count(*) FROM scores", [], |r| r.get(0)).unwrap();
    assert_eq!(rows, 1_200 + 1_000 * 200);
    let mut times: Vec<f64> = (0..21)
        .map(|_| {
            let start = Instant::now();
            let body = records(&db, chain.number, A);
            assert_eq!(body["all_time"]["closed"], 1_200);
            start.elapsed().as_secs_f64() * 1000.0
        })
        .collect();
    times.sort_by(f64::total_cmp);
    println!(
        "records of 1,200 structures among {rows} rows: median {:.2} ms (max {:.2})",
        times[10], times[20]
    );
}
