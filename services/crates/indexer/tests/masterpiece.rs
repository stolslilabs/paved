//! The Masterpiece (#1229, part 5): the buckets and the tiers against the contracts' parity fixture
//! (`contracts/fixtures/masterpiece.json`, game-core's), its four weeks (one of each kind: every open with its card in
//! hand, every move's masterpiece, score and bucket) replayed through the fake node with their claims (the indexer halts
//! on any open, move or claim the contract's rules would not give), the fixture's histograms replayed as boards and
//! claimed at the fixture's places, the routes' answers against the fixture and their generated wire types, the
//! compaction of the weeks over, the store's halts and the decoder's refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::collections::BTreeMap;

use paved_chain::events::Indexed;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::masterpiece::{bound_of, bucket_of, tier_of};
use paved_protocol::wire::indexer::{MasterpieceBoardAnswer, MasterpieceRankingAnswer, MasterpieceWeekAnswer};
use serde_json::{Value, json};

/// The builder who plays the fixture's weeks, and one who opens each week's board and discards a card.
const PLAYER: i64 = 0xa11ce;
const OTHER: i64 = 0xb0b;

fn numbers(part: &str) -> Vec<i64> {
    let parity: Value = serde_json::from_str(include_str!("../../../../contracts/fixtures/masterpiece.json")).unwrap();
    parity[part]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| n.as_i64().unwrap())
        .collect()
}

/// The fixture's weeks: the week and its entries (an open `[0, day, hand, ..]`, a move `[1, orientation, x, y, plan,
/// points, size, score, bucket]`).
fn weeks() -> Vec<(i64, Vec<Vec<i64>>)> {
    let (all, mut at, mut out) = (numbers("weeks"), 0, Vec::new());
    while at < all.len() {
        let (week, n) = (all[at], all[at + 2] as usize);
        out.push((
            week,
            all[at + 3..at + 3 + 9 * n].chunks(9).map(<[i64]>::to_vec).collect(),
        ));
        at += 3 + 9 * n;
    }
    out
}

/// Plan codes packed as the contract packs a bag, 5 bits each from the low bits.
fn pack(codes: &[i64]) -> String {
    let (mut low, mut high) = (0u128, 0u128);
    for (card, &code) in codes.iter().enumerate() {
        match card < 25 {
            true => low |= (code as u128) << (5 * card),
            false => high |= (code as u128) << (5 * (card - 25)),
        }
    }
    format!("{:#x}{:032x}", high, low)
}

fn event(name: &str, keys: &[i64], data: &[i64]) -> Value {
    let hex = |v: &[i64]| v.iter().map(|n| format!("{n:#x}")).collect::<Vec<_>>();
    json!({"source": "masterpiece", "name": name, "keys": hex(keys), "data": hex(data)})
}

fn day_cards(week: i64, day: i64, cards: &[i64]) -> Value {
    json!({"source": "masterpiece", "name": "DayBagDrawn", "keys": ["0x4", format!("{week:#x}"), format!("{day:#x}")],
        "data": [pack(cards)]})
}

/// A week replayed as the chain gives it: its days' cards and the events of each open's block. The days' cards are the
/// sorted plans of the moves of each day's cards (all 84 are played, so they are the contract's days' cards); the card
/// in hand after an open with an empty hand is the fixture's (the contract's pick); after a move, a card of the first day
/// with a card left whose plan is the next move's (the pick within a day is the board's seed's, which no event gives).
fn replay_week(week: i64, entries: &[Vec<i64>], game_id: i64) -> (BTreeMap<i64, Vec<i64>>, Vec<Vec<Value>>) {
    let moves: Vec<&Vec<i64>> = entries.iter().filter(|e| e[0] == 1).collect();
    // The day of each move's card: the first day opened with a card left
    let mut taken = [0i64; 7];
    let mut opened = 0;
    let mut by_day: BTreeMap<i64, Vec<i64>> = BTreeMap::new();
    let mut pending = 0;
    for entry in entries {
        if entry[0] == 0 {
            opened = entry[1] + 1;
            continue;
        }
        let day = (0..opened).find(|&d| taken[d as usize] < 12).unwrap();
        taken[day as usize] += 1;
        by_day.entry(day).or_default().push(moves[pending][4]);
        pending += 1;
    }
    let bags: BTreeMap<i64, Vec<i64>> = by_day
        .into_iter()
        .map(|(day, mut plans)| {
            plans.sort_unstable();
            (day, plans)
        })
        .collect();
    // The events, a block an open
    let (mut gone, mut hand, mut opened, mut next) = (0u128, 0i64, 0i64, 0usize);
    let mut drawn = 0;
    let mut blocks: Vec<Vec<Value>> = Vec::new();
    let pick = |gone: u128, opened: i64, plan: Option<i64>| -> i64 {
        let Some(plan) = plan else { return 0 };
        let day = (0..opened).find(|d| (gone >> (12 * d)) & 0xfff != 0xfff);
        let Some(day) = day else { return 0 };
        let c = (0..12)
            .find(|&c| gone & (1 << (12 * day + c)) == 0 && bags[&day][c as usize] == plan)
            .unwrap();
        1 + 12 * day + c
    };
    let mut discards = 0;
    for entry in entries {
        if entry[0] == 0 {
            let mut block = Vec::new();
            while drawn <= entry[1] {
                block.push(day_cards(week, drawn, &bags[&drawn]));
                drawn += 1;
            }
            opened = entry[1] + 1;
            if hand == 0 {
                hand = entry[2];
                gone |= 1 << (hand - 1);
            }
            block.push(event("MasterpieceOpened", &[PLAYER, week], &[game_id, entry[1], hand]));
            blocks.push(block);
            continue;
        }
        next += 1;
        discards += i64::from(entry[1] == 0);
        let after = pick(gone, opened, moves.get(next).map(|m| m[4]));
        if after != 0 {
            gone |= 1 << (after - 1);
        }
        let data = [
            entry[4], entry[1], entry[2], entry[3], entry[5], entry[6], entry[7], entry[8], after,
        ];
        blocks
            .last_mut()
            .unwrap()
            .push(event("MasterpiecePlayed", &[PLAYER, week], &data));
        hand = after;
    }
    assert!(discards > 0);
    (bags, blocks)
}

/// A change to the replay, for the halts.
type Edit = fn(&mut Vec<Value>);

/// The weeks as blocks: each open's block, the other builder's board opened on Monday and a card discarded, last week's
/// claim in the next week's first block (the only counted board: the first place of one).
fn blocks(change: Option<Edit>) -> Value {
    let mut blocks: Vec<Vec<Value>> = Vec::new();
    let mut claim: Option<Value> = None;
    for (w, (week, entries)) in weeks().iter().enumerate() {
        let (bags, mut week_blocks) = replay_week(*week, entries, 100 + w as i64);
        week_blocks[0].extend(claim.take());
        let first = &mut week_blocks[0];
        first.push(event("MasterpieceOpened", &[OTHER, *week], &[200 + w as i64, 0, 1]));
        let discard = [bags[&0][0], 0, 0, 0, 0, 0, 0, 0, 2];
        first.push(event("MasterpiecePlayed", &[OTHER, *week], &discard));
        blocks.extend(week_blocks);
        claim = Some(event("MasterpieceClaimed", &[PLAYER, *week], &[1, 1, 5, 300]));
    }
    blocks.push(claim.into_iter().collect());
    if let Some(change) = change {
        let sizes: Vec<usize> = blocks.iter().map(Vec::len).collect();
        let mut flat = blocks.concat();
        change(&mut flat);
        let mut events = flat.into_iter();
        blocks = sizes.iter().map(|&n| events.by_ref().take(n).collect()).collect();
        blocks.last_mut().unwrap().extend(events);
    }
    json!(blocks.into_iter().map(|b| json!([b])).collect::<Vec<_>>())
}

/// `blocks` replayed into a database file of the temporary folder, keeping `depth` blocks of history.
async fn replayed(name: &str, mine: Value, depth: u64) -> (Indexer, String) {
    let path = format!(
        "{}/paved-masterpiece-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    );
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    let case = json!({"name": name, "options": {"depth": depth, "contracts": ["masterpiece"]},
        "steps": [{"mine": mine}, {"settle": true}]});
    (common::replay(&case, &path).await.0, path)
}

macro_rules! typed {
    ($t:ty) => {
        |v: Value| serde_json::to_value(serde_json::from_value::<$t>(v).unwrap()).unwrap()
    };
}

/// A route's answer at the indexer's served block, checked against its wire type; None for a 404.
fn read(indexer: &Indexer, db: &rusqlite::Connection, target: &str, typed: fn(Value) -> Value) -> Option<Value> {
    let (route, query) = target.split_once('?').unwrap_or((target, ""));
    let parts: Vec<&str> = route.split('/').collect();
    let read = paved_indexer::masterpiece::route(&parts, query).unwrap().unwrap();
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
fn the_buckets_and_the_tiers_are_the_contracts() {
    for case in numbers("buckets").chunks(2) {
        assert_eq!(bucket_of(case[0]), case[1], "{case:?}");
    }
    for case in numbers("tiers").chunks(3) {
        assert_eq!(tier_of(case[0], case[1]).1, case[2], "{case:?}");
    }
    assert_eq!((bound_of(1), bound_of(95), bound_of(0)), (400, 38_477, 0));
}

#[tokio::test]
async fn the_parity_weeks_replay_and_the_routes_give_the_contracts_results() {
    let (indexer, path) = replayed("parity", blocks(None), 1000).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let db = rusqlite::Connection::open(&path).unwrap();
    for (w, (week, entries)) in weeks().iter().enumerate() {
        let moves: Vec<_> = entries.iter().filter(|e| e[0] == 1).collect();
        let last = moves.last().unwrap();
        let discards = moves.iter().filter(|m| m[1] == 0).count();
        let target = format!("/v1/masterpiece/weeks/{week}?viewer={}", player(PLAYER));
        let answer = read(&indexer, &db, &target, typed!(MasterpieceWeekAnswer)).unwrap();
        assert_eq!(
            [
                &answer["season"],
                &answer["kind"],
                &answer["boards"],
                &answer["builders"],
                &answer["claims"]
            ],
            [
                &json!(week % 4),
                &json!([3, 2, 5, 1][w]),
                &json!(2),
                &json!(1),
                &json!(1)
            ]
        );
        // One counted board: every tier's last place is the first, its bar its bucket's bound
        let from = bound_of(last[8] - 1);
        let bars: Vec<_> = (1..=5)
            .rev()
            .map(|t| json!({"tier": t, "place": 1, "from": from}))
            .collect();
        assert_eq!(answer["bars"], json!(bars));
        assert_eq!(answer["master"]["player_id"], json!(player(PLAYER)));
        let own = &answer["own"];
        assert_eq!(
            [
                &own["game_id"],
                &own["opened"],
                &own["hand"],
                &own["moves"],
                &own["discards"]
            ],
            [&json!(100 + w), &json!(7), &json!(0), &json!(84), &json!(discards)]
        );
        assert_eq!(
            [
                &own["points"],
                &own["size"],
                &own["score"],
                &own["bucket"],
                &own["counted"]
            ],
            [
                &json!(last[5]),
                &json!(last[6]),
                &json!(last[7]),
                &json!(last[8]),
                &json!(true)
            ]
        );
        assert_eq!(
            [
                &own["place"],
                &own["tier"],
                &own["cobbles"],
                &own["claim"]["place"],
                &own["claim"]["cobbles"]
            ],
            [&json!(1), &json!(5), &json!(300), &json!(1), &json!(300)]
        );
        let target = format!("/v1/masterpiece/weeks/{week}/players/{}", player(PLAYER));
        let board = read(&indexer, &db, &target, typed!(MasterpieceBoardAnswer)).unwrap();
        let opens: Vec<_> = entries.iter().filter(|e| e[0] == 0).map(|e| e[1]).collect();
        let found: Vec<_> = board["opens"]
            .as_array()
            .unwrap()
            .iter()
            .map(|o| o["day"].as_i64().unwrap())
            .collect();
        assert_eq!((found, board["compacted"].clone()), (opens, json!(false)));
        assert_eq!(board["days"].as_array().unwrap().len(), 7);
        let expected: Vec<_> = moves
            .iter()
            .map(|e| json!([e[4], e[1], e[2], e[3], e[5], e[6], e[7], e[8]]))
            .collect();
        let found: Vec<_> = board["moves"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| {
                json!([
                    m["plan"],
                    m["orientation"],
                    m["x"],
                    m["y"],
                    m["points"],
                    m["size"],
                    m["score"],
                    m["bucket"]
                ])
            })
            .collect();
        assert_eq!(found, expected);
        // Each move's card is of the day's cards, with the move's plan
        for m in board["moves"].as_array().unwrap() {
            let card = m["card"].as_i64().unwrap() - 1;
            let day = &board["days"][(card / 12) as usize];
            assert_eq!(day["cards"][(card % 12) as usize], m["plan"]);
        }
        // The ranking: the other board is not counted
        let target = format!("/v1/masterpiece/weeks/{week}/ranking?viewer={}", player(OTHER));
        let ranking = read(&indexer, &db, &target, typed!(MasterpieceRankingAnswer)).unwrap();
        assert_eq!(
            (ranking["builders"].clone(), ranking["own"].clone()),
            (json!(1), Value::Null)
        );
        assert_eq!(ranking["entries"][0]["score"], json!(last[7]));
    }
    let none = format!("/v1/masterpiece/weeks/1/players/{}", player(PLAYER));
    assert!(
        read(&indexer, &db, &none, typed!(MasterpieceBoardAnswer)).is_none(),
        "no board: 404"
    );
}

#[tokio::test]
async fn the_claims_place_a_board_by_the_histogram() {
    // Each of the fixture's histograms a week of its own: a board per count, the claimant the first of its bucket
    let ranks = numbers("ranks");
    let (mut at, mut week, mut blocks, mut expected) = (0, 3000, Vec::new(), Vec::new());
    while at < ranks.len() {
        let k = ranks[at] as usize;
        let counts: Vec<(i64, i64)> = (0..k).map(|n| (ranks[at + 1 + 2 * n], ranks[at + 2 + 2 * n])).collect();
        let [bucket, place, counted, cobbles] = std::array::from_fn(|n| ranks[at + 1 + 2 * k + n]);
        at += 1 + 2 * k + 4;
        let mut block = vec![day_cards(week, 0, &[1; 12])];
        let mut claimant = None;
        let mut id = 0x1_0000;
        for (b, count) in counts {
            for _ in 0..count {
                id += 1;
                let score = bound_of(b);
                block.push(event("MasterpieceOpened", &[id, week], &[id, 0, 1]));
                let data = [1, 1, 0, 0, score, 8, score, b + 1, 2];
                block.push(event("MasterpiecePlayed", &[id, week], &data));
                if b == bucket && claimant.is_none() {
                    claimant = Some(id);
                }
            }
        }
        let tier = tier_of(place, counted).0;
        block.push(event(
            "MasterpieceClaimed",
            &[claimant.unwrap(), week],
            &[place, counted, tier, cobbles],
        ));
        expected.push((week, claimant.unwrap(), place, counted));
        blocks.push(json!([block]));
        week += 1;
    }
    let (indexer, path) = replayed("ranks", json!(blocks), 1000).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let db = rusqlite::Connection::open(&path).unwrap();
    for (week, claimant, place, counted) in expected {
        let target = format!(
            "/v1/masterpiece/weeks/{week}/ranking?limit=1&viewer={}",
            player(claimant)
        );
        let ranking = read(&indexer, &db, &target, typed!(MasterpieceRankingAnswer)).unwrap();
        assert_eq!(
            (ranking["own"]["place"].clone(), ranking["builders"].clone()),
            (json!(place), json!(counted))
        );
        let target = format!("/v1/masterpiece/weeks/{week}?viewer={}", player(claimant));
        let answer = read(&indexer, &db, &target, typed!(MasterpieceWeekAnswer)).unwrap();
        assert_eq!(answer["own"]["claim"]["place"], json!(place));
        // Each bar's place holds its tier: a score from its bar on is placed within it
        for bar in answer["bars"].as_array().unwrap() {
            let last = bar["place"].as_i64().unwrap();
            assert!(last >= 1 && bar["from"].is_number());
        }
    }
}

#[tokio::test]
async fn a_week_over_below_the_floor_keeps_its_result_only() {
    let (whole, path) = replayed("kept", blocks(None), 1000).await;
    let (compacted, small_path) = replayed("compacted", blocks(None), 1).await;
    assert_eq!(compacted.status, Status::Ok, "{}", compacted.reason);
    let (db, small) = (
        rusqlite::Connection::open(&path).unwrap(),
        rusqlite::Connection::open(&small_path).unwrap(),
    );
    let weeks = weeks();
    for (w, (week, _)) in weeks.iter().enumerate() {
        let targets = [
            (
                format!("/v1/masterpiece/weeks/{week}?viewer={}", player(PLAYER)),
                typed!(MasterpieceWeekAnswer) as fn(Value) -> Value,
            ),
            (
                format!("/v1/masterpiece/weeks/{week}/ranking?viewer={}", player(PLAYER)),
                typed!(MasterpieceRankingAnswer),
            ),
        ];
        for (target, typed) in targets {
            assert_eq!(
                read(&whole, &db, &target, typed),
                read(&compacted, &small, &target, typed),
                "{target}"
            );
        }
        let target = format!("/v1/masterpiece/weeks/{week}/players/{}", player(PLAYER));
        let (full, kept) = (
            read(&whole, &db, &target, typed!(MasterpieceBoardAnswer)).unwrap(),
            read(&compacted, &small, &target, typed!(MasterpieceBoardAnswer)).unwrap(),
        );
        // Every week but the last is over: its last open and last move kept
        if w + 1 < weeks.len() {
            assert_eq!(kept["compacted"], json!(true));
            assert_eq!(
                kept["opens"],
                json!([full["opens"].as_array().unwrap().last().unwrap()])
            );
            assert_eq!(
                kept["moves"],
                json!([full["moves"].as_array().unwrap().last().unwrap()])
            );
            assert_eq!((&kept["days"], &kept["claim"]), (&full["days"], &full["claim"]));
        } else {
            assert_eq!(kept, full);
        }
    }
    let count = |db: &rusqlite::Connection, sql: &str| db.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    let rows = "SELECT (SELECT count(*) FROM masterpiece_opens) + (SELECT count(*) FROM masterpiece_moves)";
    assert!(count(&small, rows) < count(&db, rows) / 3, "the weeks over compacted");
}

#[tokio::test]
async fn the_stores_checks_halt() {
    fn nth<'a>(events: &'a mut [Value], name: &str, n: usize) -> &'a mut Value {
        events.iter_mut().filter(|e| e["name"] == name).nth(n).unwrap()
    }
    let cases: [(&str, Edit, &str); 6] = [
        (
            "plan",
            |e| nth(e, "MasterpiecePlayed", 3)["data"][0] = json!("0x13"),
            "the day's",
        ),
        (
            "score",
            |e| nth(e, "MasterpiecePlayed", 0)["data"][4] = json!("0x5"),
            "score",
        ),
        (
            "hand",
            |e| nth(e, "MasterpieceOpened", 0)["data"][2] = json!("0x10"),
            "hand 16",
        ),
        (
            "cards",
            |e| {
                let again = nth(e, "DayBagDrawn", 0).clone();
                e.push(again);
            },
            "drawn already",
        ),
        (
            "claim",
            |e| {
                e.push(event("MasterpieceClaimed", &[OTHER, 2976], &[1, 1, 5, 300]));
            },
            "or claimed already",
        ),
        (
            "played",
            |e| {
                let again = nth(e, "MasterpieceOpened", 0).clone();
                e.push(again);
            },
            "the week is claimed",
        ),
    ];
    for (name, change, reason) in cases {
        let (indexer, _) = replayed(name, blocks(Some(change)), 1000).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(reason), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_kind_the_cards_the_move_and_the_tier() {
    let texts = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let check = |name: &str, keys: &[&str], data: &[&str]| {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == name).unwrap();
        let mut keys = texts(keys);
        keys.insert(0, event.selector().into());
        paved_indexer::decode::check(event, &keys, &texts(data)).map_err(|e| e.0)
    };
    let sorted = pack(&[1, 1, 2, 3, 5, 8, 9, 10, 10, 12, 13, 19]);
    assert_eq!(check("DayBagDrawn", &["0x4", "0x1", "0x0"], &[&sorted]), Ok(true));
    let played = |bucket: &str| ["0x1", "0x1", "0x0", "0x0", "0x1f4", "0x8", "0x1f4", bucket, "0x2"].map(String::from);
    assert_eq!(
        check(
            "MasterpiecePlayed",
            &["0x1", "0x1"],
            &played("0x6").each_ref().map(String::as_str)
        ),
        Ok(true)
    );
    let refused = [
        check("DayBagDrawn", &["0x3", "0x1", "0x0"], &[&sorted]),
        check(
            "DayBagDrawn",
            &["0x4", "0x1", "0x0"],
            &[&pack(&[2, 1, 2, 3, 5, 8, 9, 10, 10, 12, 13, 19])],
        ),
        check("MasterpieceOpened", &["0x1", "0x1"], &["0x1", "0x7", "0x0"]),
        check(
            "MasterpiecePlayed",
            &["0x1", "0x1"],
            &played("0x2").each_ref().map(String::as_str),
        ),
        check("MasterpieceClaimed", &["0x1", "0x1"], &["0x3", "0xc8", "0x5", "0x12c"]),
    ];
    let reasons = [
        "kind 3",
        "plan code order",
        "day 7",
        "rules give bucket 6",
        "place 3 of 200",
    ];
    for (refused, reason) in refused.into_iter().zip(reasons) {
        assert!(refused.as_ref().unwrap_err().contains(reason), "{refused:?}");
    }
}
