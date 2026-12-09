//! The Expedition (#1229, part 4): the tiers against the contracts' parity fixture (`contracts/fixtures/expedition.json`,
//! game-core's), its four weeks (one of each season: every draw with its losses and hand, every move's total and
//! objectives) replayed through the fake node with their claims (the indexer halts on any draw, move or claim the
//! contract's rules would not give), the routes' answers against the fixture and their generated wire types, the
//! compaction of the weeks over, the store's halts and the decoder's refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::expedition::{plan_of, tier_of};
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::{ExpeditionBoardAnswer, ExpeditionStandingAnswer, ExpeditionWeekAnswer};
use serde_json::{Value, json};

/// The explorer who plays the fixture's weeks, and one who opens each week's board and discards a card.
const PLAYER: i64 = 0xa11ce;
const OTHER: i64 = 0xb0b;

fn numbers(part: &str) -> Vec<i64> {
    let parity: Value = serde_json::from_str(include_str!("../../../../contracts/fixtures/expedition.json")).unwrap();
    parity[part]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| n.as_i64().unwrap())
        .collect()
}

/// The fixture's weeks: the week and its entries (a draw `[0, day, drawn, lost, hand, ..]`, a move `[1, card,
/// orientation, x, y, plan, total, done]`), its refused moves left out.
fn weeks() -> Vec<(i64, Vec<Vec<i64>>)> {
    let (all, mut at, mut out) = (numbers("weeks"), 0, Vec::new());
    while at < all.len() {
        let (week, n) = (all[at], all[at + 2] as usize);
        let entries = all[at + 3..at + 3 + 8 * n]
            .chunks(8)
            .filter(|e| e[0] != 2)
            .map(<[i64]>::to_vec);
        out.push((week, entries.collect()));
        at += 3 + 8 * n;
    }
    out
}

/// A bag of 42 cards holding each move's plan at its card (plan 10 elsewhere), packed as the contract packs it.
fn bag(entries: &[Vec<i64>]) -> (String, Vec<i64>) {
    let mut codes = vec![10; 42];
    entries
        .iter()
        .filter(|e| e[0] == 1)
        .for_each(|e| codes[e[1] as usize] = e[5]);
    let (mut low, mut high) = (0u128, 0u128);
    for (card, &code) in codes.iter().enumerate() {
        match card < 25 {
            true => low |= (code as u128) << (5 * card),
            false => high |= (code as u128) << (5 * (card - 25)),
        }
    }
    (format!("{:#x}{:032x}", high, low), codes)
}

fn event(name: &str, keys: &[i64], data: &[i64]) -> Value {
    let hex = |v: &[i64]| v.iter().map(|n| format!("{n:#x}")).collect::<Vec<_>>();
    json!({"source": "voyage", "name": name, "keys": hex(keys), "data": hex(data)})
}

/// A change to the replay, for the halts.
type Edit = fn(&mut Vec<Value>);
type Change = Option<Edit>;

/// The weeks as blocks: each day's draw and moves one block (the week's bag with its first draw), the other explorer's
/// board opened and a card discarded on Monday, last week's claim in the next week's first block (a tier reached).
fn blocks(change: Change) -> Value {
    let mut blocks: Vec<Vec<Value>> = Vec::new();
    let mut claim = None;
    for (w, (week, entries)) in weeks().iter().enumerate() {
        let (bag, _) = bag(entries);
        let mut block = vec![
            json!({"source": "voyage", "name": "BagDrawn", "keys": ["0x3", format!("{week:#x}")],
            "data": [bag]}),
        ];
        block.extend(claim.take());
        for entry in entries {
            if entry[0] == 0 && block.len() > 2 {
                blocks.push(std::mem::take(&mut block));
            }
            block.push(match entry[0] {
                0 => event(
                    "ExpeditionDrawn",
                    &[PLAYER, *week],
                    &[100 + w as i64, entry[1], entry[4], entry[2], entry[3]],
                ),
                _ => event(
                    "ExpeditionPlayed",
                    &[PLAYER, *week],
                    &[entry[1], entry[5], entry[2], entry[3], entry[4], entry[6], entry[7]],
                ),
            });
        }
        let (_, codes) = self::bag(entries);
        let first = entries[0][4].trailing_zeros() as i64;
        let other = [
            event(
                "ExpeditionDrawn",
                &[OTHER, *week],
                &[200 + w as i64, 0, entries[0][4], 6, 0],
            ),
            event(
                "ExpeditionPlayed",
                &[OTHER, *week],
                &[first, codes[first as usize], 0, 0, 0, 0, 0],
            ),
        ];
        block.extend(other);
        blocks.push(block);
        let total = entries.iter().rev().find(|e| e[0] == 1).unwrap()[6];
        let (tier, cobbles) = tier_of(total);
        claim = Some(event("ExpeditionClaimed", &[PLAYER, *week], &[tier, cobbles]));
    }
    blocks.push(claim.into_iter().collect());
    if let Some(change) = change {
        // The events changed in place, any added in the last block
        let sizes: Vec<usize> = blocks.iter().map(Vec::len).collect();
        let mut flat = blocks.concat();
        change(&mut flat);
        let mut events = flat.into_iter();
        blocks = sizes.iter().map(|&n| events.by_ref().take(n).collect()).collect();
        blocks.last_mut().unwrap().extend(events);
    }
    json!(blocks.into_iter().map(|b| json!([b])).collect::<Vec<_>>())
}

/// The weeks replayed into a database file of the temporary folder, keeping `depth` blocks of history.
async fn replayed(name: &str, change: Change, depth: u64) -> (Indexer, String) {
    let path = format!(
        "{}/paved-expedition-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    );
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    let case = json!({"name": name, "options": {"depth": depth, "contracts": ["voyage"]},
        "steps": [{"mine": blocks(change)}, {"settle": true}]});
    (common::replay(&case, &path).await.0, path)
}

/// A JSON value through a wire type and back.
macro_rules! typed {
    ($t:ty) => {
        |v: Value| serde_json::to_value(serde_json::from_value::<$t>(v).unwrap()).unwrap()
    };
}

/// A route's answer at the indexer's served block, checked against its wire type; None for a 404.
fn read(indexer: &Indexer, db: &rusqlite::Connection, target: &str, typed: fn(Value) -> Value) -> Option<Value> {
    let (route, query) = target.split_once('?').unwrap_or((target, ""));
    let parts: Vec<&str> = route.split('/').collect();
    let read = paved_indexer::expedition::route(&parts, query).unwrap().unwrap();
    let answer: Value = serde_json::from_str(&read(db, indexer.served.as_ref().unwrap(), None).ok()?).unwrap();
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole
        .as_object_mut()
        .unwrap()
        .extend(answer.as_object().unwrap().clone());
    assert_eq!(typed(whole.clone()), whole, "{target}: the wire type");
    Some(answer)
}

fn player(n: i64) -> String {
    format!("0x{n:064x}")
}

#[test]
fn the_tiers_and_the_bags_cards_are_the_contracts() {
    for case in numbers("tiers").chunks(2) {
        assert_eq!(tier_of(case[0]).1, case[1], "{case:?}");
    }
    for (_, entries) in weeks() {
        let (bag, codes) = bag(&entries);
        assert_eq!((0..42).map(|c| plan_of(&bag, c)).collect::<Vec<_>>(), codes);
    }
}

#[tokio::test]
async fn the_parity_weeks_replay_and_the_routes_give_the_contracts_results() {
    let (indexer, path) = replayed("parity", None, 1000).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let db = rusqlite::Connection::open(&path).unwrap();
    for (w, (week, entries)) in weeks().iter().enumerate() {
        let moves: Vec<_> = entries.iter().filter(|e| e[0] == 1).collect();
        let last = moves.last().unwrap();
        let (tier, cobbles) = tier_of(last[6]);
        let target = format!("/v1/expedition/weeks/{week}?viewer={}", player(PLAYER));
        let answer = read(&indexer, &db, &target, typed!(ExpeditionWeekAnswer)).unwrap();
        let reached: Vec<i64> = (1..=4).map(|t| i64::from(tier >= t)).collect();
        let done: Vec<i64> = (0..4).map(|i| (last[7] >> i) & 1).collect();
        assert_eq!(answer["season"], json!(week % 4));
        assert_eq!(answer["bag"], json!(bag(entries).1));
        assert_eq!(
            (answer["explorers"].clone(), answer["tiers"].clone()),
            (json!(2), json!(reached))
        );
        assert_eq!(
            (answer["objectives"].clone(), answer["claims"].clone()),
            (json!(done), json!(1))
        );
        let own = &answer["own"];
        assert_eq!(
            [
                &own["game_id"],
                &own["moves"],
                &own["total"],
                &own["done"],
                &own["tier"],
                &own["cobbles"]
            ],
            [
                &json!(100 + w),
                &json!(moves.len()),
                &json!(last[6]),
                &json!(last[7]),
                &json!(tier),
                &json!(cobbles)
            ],
        );
        // Each week's claim, made in the next week's first block
        assert_eq!(
            [&own["claim"]["tier"], &own["claim"]["cobbles"]],
            [&json!(tier), &json!(cobbles)]
        );
        let target = format!("/v1/expedition/weeks/{week}/players/{}", player(PLAYER));
        let board = read(&indexer, &db, &target, typed!(ExpeditionBoardAnswer)).unwrap();
        let draws: Vec<_> = entries
            .iter()
            .filter(|e| e[0] == 0)
            .map(|e| json!([e[1], e[4], e[2], e[3]]))
            .collect();
        let found: Vec<_> = board["draws"]
            .as_array()
            .unwrap()
            .iter()
            .map(|d| json!([d["day"], d["hand"], d["drawn"], d["lost"]]))
            .collect();
        assert_eq!((found, board["compacted"].clone()), (draws, json!(false)));
        let expected: Vec<_> = moves
            .iter()
            .map(|e| json!([e[1], e[5], e[2], e[3], e[4], e[6], e[7]]))
            .collect();
        let found: Vec<_> = board["moves"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| {
                json!([
                    m["card"],
                    m["plan"],
                    m["orientation"],
                    m["x"],
                    m["y"],
                    m["total"],
                    m["done"]
                ])
            })
            .collect();
        assert_eq!(found, expected);
        // The standing: the fixture's explorer first, the other at 0
        let target = format!(
            "/v1/expedition/weeks/{week}/standing?limit=1&offset=1&viewer={}",
            player(OTHER)
        );
        let standing = read(&indexer, &db, &target, typed!(ExpeditionStandingAnswer)).unwrap();
        assert_eq!(standing["explorers"], json!(2));
        assert_eq!(standing["entries"][0]["player_id"], json!(player(OTHER)));
        assert_eq!(standing["own"], json!({"place": 2, "total": 0}));
    }
    let none = format!("/v1/expedition/weeks/1/players/{}", player(PLAYER));
    assert!(
        read(&indexer, &db, &none, typed!(ExpeditionBoardAnswer)).is_none(),
        "no board: 404"
    );
}

#[tokio::test]
async fn a_week_over_below_the_floor_keeps_its_result_only() {
    let (whole, path) = replayed("kept", None, 1000).await;
    let (compacted, small_path) = replayed("compacted", None, 1).await;
    assert_eq!(compacted.status, Status::Ok, "{}", compacted.reason);
    let (db, small) = (
        rusqlite::Connection::open(&path).unwrap(),
        rusqlite::Connection::open(&small_path).unwrap(),
    );
    let weeks = weeks();
    for (w, (week, _)) in weeks.iter().enumerate() {
        for target in [
            format!("/v1/expedition/weeks/{week}?viewer={}", player(PLAYER)),
            format!("/v1/expedition/weeks/{week}/standing?viewer={}", player(PLAYER)),
        ] {
            let typed = if target.contains("standing") {
                typed!(ExpeditionStandingAnswer)
            } else {
                typed!(ExpeditionWeekAnswer)
            };
            assert_eq!(
                read(&whole, &db, &target, typed),
                read(&compacted, &small, &target, typed),
                "{target}"
            );
        }
        let target = format!("/v1/expedition/weeks/{week}/players/{}", player(PLAYER));
        let (full, kept) = (
            read(&whole, &db, &target, typed!(ExpeditionBoardAnswer)).unwrap(),
            read(&compacted, &small, &target, typed!(ExpeditionBoardAnswer)).unwrap(),
        );
        // Every week but the last is over: its last move kept, its draws gone; the last week whole
        if w + 1 < weeks.len() {
            assert_eq!(
                (kept["compacted"].clone(), kept["draws"].clone()),
                (json!(true), json!([]))
            );
            assert_eq!(
                kept["moves"],
                json!([full["moves"].as_array().unwrap().last().unwrap()])
            );
            assert_eq!(kept["claim"], full["claim"]);
        } else {
            assert_eq!(kept, full);
        }
    }
    let count = |db: &rusqlite::Connection, sql: &str| db.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    let rows = "SELECT (SELECT count(*) FROM expedition_draws) + (SELECT count(*) FROM expedition_moves)";
    assert!(count(&small, rows) < count(&db, rows) / 3, "the weeks over compacted");
}

#[tokio::test]
async fn the_stores_checks_halt() {
    fn played(events: &mut [Value], discard: bool) -> &mut Value {
        let is = |e: &&mut Value| e["name"] == "ExpeditionPlayed" && (e["data"][2] == "0x0") == discard;
        events.iter_mut().find(is).unwrap()
    }
    fn drawn(events: &mut [Value], nth: usize) -> &mut Value {
        events
            .iter_mut()
            .filter(|e| e["name"] == "ExpeditionDrawn")
            .nth(nth)
            .unwrap()
    }
    let cases: [(&str, Edit, &str); 6] = [
        ("discard", |e| played(e, true)["data"][5] = json!("0x5"), "total 5"),
        ("plan", |e| played(e, false)["data"][1] = json!("0x13"), "plan 19"),
        ("card", |e| played(e, false)["data"][0] = json!("0x29"), "card 41"),
        ("drawn", |e| drawn(e, 0)["data"][3] = json!("0x5"), "drawn 5"),
        ("redrawn", |e| drawn(e, 1)["data"][1] = json!("0x0"), "drawn already"),
        (
            "claim",
            |e| e.push(event("ExpeditionClaimed", &[OTHER, 2976], &[1, 20])),
            "the total 0",
        ),
    ];
    for (name, change, reason) in cases {
        let (indexer, _) = replayed(name, Some(change), 1000).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(reason), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_kind_the_bag_the_day_the_move_and_the_tier() {
    let texts = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let check = |name: &str, keys: &[&str], data: &[&str]| {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == name).unwrap();
        let mut keys = texts(keys);
        keys.insert(0, event.selector().into());
        paved_indexer::decode::check(event, &keys, &texts(data)).map_err(|e| e.0)
    };
    let (good, _) = bag(&weeks()[0].1);
    assert_eq!(check("BagDrawn", &["0x3", "0x1"], &[&good]), Ok(true));
    let refused = [
        check("BagDrawn", &["0x4", "0x1"], &[&good]),
        check("BagDrawn", &["0x3", "0x1"], &["0x1"]),
        check("ExpeditionDrawn", &["0x1", "0x1"], &["0x1", "0x7", "0x1", "0x1", "0x0"]),
        check(
            "ExpeditionPlayed",
            &["0x1", "0x1"],
            &["0x1", "0x2", "0x5", "0x0", "0x0", "0x0", "0x0"],
        ),
        check("ExpeditionClaimed", &["0x1", "0x1"], &["0x2", "0x14"]),
    ];
    let reasons = ["kind 4", "not 42 cards", "day 7", "orientation 5", "tier 2, 20"];
    for (refused, reason) in refused.into_iter().zip(reasons) {
        assert!(refused.as_ref().unwrap_err().contains(reason), "{refused:?}");
    }
}
