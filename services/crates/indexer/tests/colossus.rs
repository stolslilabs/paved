//! The Colossus (#1229, part 6): the contracts' parity fixture (`contracts/fixtures/colossus.json`, game-core's), its week
//! replayed through the fake node: the site opened from its seed, its 13 boards raised (the stones of their starts),
//! every tile laid (its plan from the builder's hand, which the fixture's last cells check, its stones, the holes it
//! sealed, the gauge after it, the tiers it reached at its block's time) and each builder's claim after the week (the
//! indexer halts on any of them the contract's rules would not give); the routes' answers against the fixture's end, top
//! ten and claims and their generated wire types, the compaction of a week over, the store's halts and the decoder's
//! refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::colossus::{hand_plan, stones_for};
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::{ColossusBoardAnswer, ColossusBuildersAnswer, ColossusWeekAnswer};
use serde_json::{Value, json};
use starknet_types_core::felt::Felt;
use starknet_types_core::hash::{Poseidon, StarkHash};

/// The fixture's week's start (any time: the fixture's times are from it).
const START: i64 = 1_800_000_000;

fn fixture() -> Value {
    serde_json::from_str(include_str!("../../../../contracts/fixtures/colossus.json")).unwrap()
}

fn numbers(part: &str) -> Vec<i64> {
    fixture()[part]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| n.as_i64().unwrap())
        .collect()
}

fn week() -> i64 {
    fixture()["week"].as_i64().unwrap()
}

/// The seed of the week's open (`seedOf`: `Poseidon(week, 'COLOSSUS')`).
fn seed() -> String {
    let word = Poseidon::hash_array(&[Felt::from(week() as u64), Felt::from(0x434f_4c4f_5353_5553u64)]);
    format!("{word:#x}")
}

fn player(builder: i64) -> String {
    format!("0x{:064x}", 0x1000 + builder)
}

/// The 13 boards' cells of a part (`starts` or `ends`): the heart's 256, then 64 a district.
fn boards(part: &str) -> Vec<Vec<i64>> {
    let all = numbers(part);
    let mut out = vec![all[..256].to_vec()];
    out.extend((0..12).map(|d| all[256 + 64 * d..256 + 64 * (d + 1)].to_vec()));
    out
}

/// A tile laid of the fixture: `[time, builder, card, board, orientation, x, y, stones, gauge]` and its sealed cells.
fn laid() -> Vec<([i64; 9], Vec<i64>)> {
    let (all, mut at, mut out) = (numbers("attempts"), 0, Vec::new());
    while at < all.len() {
        let k = all[at + 10] as usize;
        if all[at + 7] == 0 {
            let e = &all[at..];
            out.push((
                [e[0], e[1], e[2], e[3], e[4], e[5], e[6], e[8], e[9]],
                e[11..11 + k].to_vec(),
            ));
        }
        at += 11 + k;
    }
    out
}

fn event(name: &str, keys: &[String], data: &[i64]) -> Value {
    let hex = |v: &[i64]| v.iter().map(|n| format!("{n:#x}")).collect::<Vec<_>>();
    json!({"source": "colossus", "name": name, "keys": keys, "data": hex(data)})
}

fn period(week: i64) -> String {
    format!("{week:#x}")
}

/// A change to the replay's events (flat, in order), for the halts.
type Edit = fn(&mut Vec<Value>);

/// The week as steps: the site's open and its raises, then a block a tile (at its time; the tiers it reaches first in its
/// transaction), then the next week's site and the claims of each builder.
fn steps(change: Option<Edit>) -> Value {
    let week = week();
    let mut blocks: Vec<(i64, Vec<Value>)> = Vec::new();
    let mut first = vec![
        json!({"source": "colossus", "name": "ColossusOpened", "keys": [period(week)],
        "data": ["0x1", seed()]}),
    ];
    for (board, cells) in boards("starts").iter().enumerate() {
        let stones = cells.iter().filter(|&&c| c & 0x80 != 0).count() as i64;
        first.push(event("BoardRaised", &[period(week)], &[board as i64, stones]));
    }
    blocks.push((START, first));
    let (ends, mut reached) = (boards("ends"), 0);
    for ([time, builder, card, board, orientation, x, y, stones, gauge], sealed) in laid() {
        let size = if board == 0 { 16 } else { 8 };
        let cell = ends[board as usize][(y * size + x) as usize] & 0x7f;
        let plan = (cell - orientation) / 4 + 1;
        let mut tx = Vec::new();
        while reached < 4 && gauge >= stones_for(1024, [25, 50, 75, 100][reached]) {
            tx.push(event("TierReached", &[period(week)], &[reached as i64, START + time]));
            reached += 1;
        }
        let mut data = vec![board, card, plan, orientation, x, y, stones, sealed.len() as i64];
        data.extend(&sealed);
        data.push(gauge);
        tx.push(event("TilePlaced", &[player(builder), period(week)], &data));
        blocks.push((START + time, tx));
    }
    // The next week's site, sized from this one's 30 builders: one ring; then the claims
    let next = vec![
        json!({"source": "colossus", "name": "ColossusOpened", "keys": [period(week + 1)],
        "data": ["0x1", "0x7"]}),
    ];
    blocks.push((START + 7 * 86_400, next));
    let top = numbers("top");
    let mut claims = Vec::new();
    for (builder, cobbles) in numbers("claims").into_iter().enumerate() {
        let place = top
            .chunks(3)
            .position(|t| t[0] == builder as i64)
            .map_or(0, |p| p as i64 + 1);
        claims.push(event(
            "ColossusClaimed",
            &[player(builder as i64), period(week)],
            &[0b111, place, cobbles],
        ));
    }
    blocks.push((START + 7 * 86_400 + 10, claims));
    if let Some(change) = change {
        let sizes: Vec<usize> = blocks.iter().map(|(_, b)| b.len()).collect();
        let mut flat: Vec<Value> = blocks.iter().flat_map(|(_, b)| b.clone()).collect();
        change(&mut flat);
        let mut events = flat.into_iter();
        for ((_, block), n) in blocks.iter_mut().zip(sizes) {
            *block = events.by_ref().take(n).collect();
        }
        blocks.last_mut().unwrap().1.extend(events);
    }
    let mut steps = Vec::new();
    for (time, block) in blocks {
        steps.push(json!({"time": time}));
        steps.push(json!({"mine": [[block]]}));
    }
    json!(steps)
}

async fn replayed(name: &str, change: Option<Edit>, depth: u64) -> (Indexer, String) {
    let path = format!(
        "{}/paved-colossus-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    );
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    let mut all = steps(change).as_array().unwrap().clone();
    all.push(json!({"settle": true}));
    let case = json!({"name": name, "options": {"depth": depth, "contracts": ["colossus"]}, "steps": all});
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
    let read = paved_indexer::colossus::route(&parts, query).unwrap().unwrap();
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

#[test]
fn the_hands_are_the_contracts() {
    // Every tile's plan, as the fixture's last cells hold it, is its builder's hand's card
    let (ends, seed) = (boards("ends"), seed());
    for ([_, builder, card, board, orientation, x, y, ..], _) in laid() {
        let size = if board == 0 { 16 } else { 8 };
        let cell = ends[board as usize][(y * size + x) as usize] & 0x7f;
        assert_eq!((cell - orientation) % 4, 0, "orientation at ({x}, {y}) of {board}");
        assert_eq!(
            hand_plan(&seed, &player(builder), card),
            (cell - orientation) / 4 + 1,
            "card {card} of {builder}"
        );
    }
}

#[tokio::test]
async fn the_parity_week_replays_and_the_routes_give_the_contracts_results() {
    let (indexer, path) = replayed("parity", None, 1000).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let db = rusqlite::Connection::open(&path).unwrap();
    let (week, ends) = (week(), numbers("ends"));
    let [stones, builders, tiers] = [ends[1024], ends[1025], ends[1026]];
    let target = format!("/v1/colossus/weeks/{week}?viewer={}", player(9));
    let answer = read(&indexer, &db, &target, typed!(ColossusWeekAnswer)).unwrap();
    assert_eq!(
        [
            &answer["season"],
            &answer["rings"],
            &answer["cells"],
            &answer["raised"],
            &answer["stones"]
        ],
        [&json!(week % 4), &json!(1), &json!(1024), &json!(13), &json!(stones)]
    );
    assert_eq!(
        (&answer["builders"], &answer["heart_open"], &answer["completed"]),
        (&json!(builders), &json!(true), &Value::Null)
    );
    let reached: i64 = (0..4)
        .filter(|&t| !answer["tiers"][t]["reached_at"].is_null())
        .map(|t| 1 << t)
        .sum();
    assert_eq!(reached, tiers);
    // Each board's stones (the sealed holes too) and holes left, as the fixture's last cells
    for (board, cells) in boards("ends").iter().enumerate() {
        let lot = &answer["boards"][board];
        let stones = cells.iter().filter(|&&c| c & 0x80 != 0).count();
        let holes = cells.iter().filter(|&&c| c == 0).count();
        assert_eq!(
            (&lot["stones"], &lot["holes"]),
            (&json!(stones), &json!(holes)),
            "board {board}"
        );
    }
    // The top ten: the fixture's builders, stones and times
    let top: Vec<_> = numbers("top")
        .chunks(3)
        .map(|t| json!([player(t[0]), t[1], START + t[2]]))
        .collect();
    let found: Vec<_> = answer["top"]
        .as_array()
        .unwrap()
        .iter()
        .map(|b| json!([b["player_id"], b["stones"], b["at"]]))
        .collect();
    assert_eq!(found, top);
    let own = &answer["own"];
    assert_eq!(
        [
            &own["place"],
            &own["claimed"],
            &own["top_claimed"],
            &own["to_claim"],
            &own["top_cobbles"]
        ],
        [&json!(1), &json!(0b111), &json!(true), &json!(0), &json!(0)]
    );
    assert_eq!(own["claims"][0]["cobbles"], json!(195));
    // Every builder by stones: the top ten first, then the rest
    let target = format!("/v1/colossus/weeks/{week}/builders?limit=100&viewer={}", player(0));
    let all = read(&indexer, &db, &target, typed!(ColossusBuildersAnswer)).unwrap();
    assert_eq!(all["entries"].as_array().unwrap().len(), builders as usize);
    assert_eq!(all["entries"][9]["player_id"], answer["top"][9]["player_id"]);
    assert_eq!(all["entries"][10]["cobbles"], json!(0));
    // A board: its tiles where the fixture's last cells hold them, its seals where they are sealed
    let cells = &boards("ends")[1];
    let board = read(
        &indexer,
        &db,
        &format!("/v1/colossus/weeks/{week}/boards/1"),
        typed!(ColossusBoardAnswer),
    )
    .unwrap();
    for tile in board["tiles"].as_array().unwrap() {
        let [x, y, plan, orientation] = ["x", "y", "plan", "orientation"].map(|n| tile[n].as_i64().unwrap());
        assert_eq!(cells[(y * 8 + x) as usize] & 0x7f, 4 * (plan - 1) + orientation);
    }
    let sealed: Vec<_> = board["sealed"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["y"].as_i64().unwrap() * 8 + c["x"].as_i64().unwrap())
        .collect();
    let mut expected: Vec<_> = (0..64).filter(|&c| cells[c as usize] == 0xff).collect();
    let mut sorted = sealed.clone();
    sorted.sort_unstable();
    expected.sort_unstable();
    assert_eq!(sorted, expected);
    let none = format!("/v1/colossus/weeks/{week}/boards/13");
    assert!(
        read(&indexer, &db, &none, typed!(ColossusBoardAnswer)).is_none(),
        "no board 13: 404"
    );
    assert!(
        read(&indexer, &db, "/v1/colossus/weeks/1", typed!(ColossusWeekAnswer)).is_none(),
        "no site: 404"
    );
}

#[tokio::test]
async fn a_week_over_below_the_floor_keeps_its_totals() {
    let (whole, path) = replayed("kept", None, 1000).await;
    let (compacted, small_path) = replayed("compacted", None, 1).await;
    assert_eq!(compacted.status, Status::Ok, "{}", compacted.reason);
    let (db, small) = (
        rusqlite::Connection::open(&path).unwrap(),
        rusqlite::Connection::open(&small_path).unwrap(),
    );
    let week = week();
    for target in [
        format!("/v1/colossus/weeks/{week}?viewer={}", player(3)),
        format!("/v1/colossus/weeks/{week}/builders?limit=100"),
    ] {
        let typed = if target.contains("builders") {
            typed!(ColossusBuildersAnswer)
        } else {
            typed!(ColossusWeekAnswer)
        };
        assert_eq!(
            read(&whole, &db, &target, typed),
            read(&compacted, &small, &target, typed),
            "{target}"
        );
    }
    for board in 0..13 {
        let target = format!("/v1/colossus/weeks/{week}/boards/{board}");
        let (full, kept) = (
            read(&whole, &db, &target, typed!(ColossusBoardAnswer)).unwrap(),
            read(&compacted, &small, &target, typed!(ColossusBoardAnswer)).unwrap(),
        );
        assert_eq!(
            (&kept["compacted"], &kept["tiles"], &kept["sealed"]),
            (&json!(true), &json!([]), &json!([]))
        );
        assert_eq!([&kept["stones"], &kept["holes"]], [&full["stones"], &full["holes"]]);
    }
    let count = |db: &rusqlite::Connection, sql: &str| db.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    let rows = "SELECT (SELECT count(*) FROM colossus_tiles) + (SELECT count(*) FROM colossus_seals)
                + (SELECT count(*) FROM colossus_builders)";
    assert_eq!(count(&small, rows), 30, "a row a builder");
}

#[tokio::test]
async fn the_stores_checks_halt() {
    fn nth<'a>(events: &'a mut [Value], name: &str, n: usize) -> &'a mut Value {
        events.iter_mut().filter(|e| e["name"] == name).nth(n).unwrap()
    }
    let cases: [(&str, Edit, &str); 7] = [
        (
            "plan",
            |e| {
                let tile = nth(e, "TilePlaced", 0);
                let plan = if tile["data"][2] == "0x1" { "0x2" } else { "0x1" };
                tile["data"][2] = json!(plan);
            },
            "not theirs",
        ),
        (
            "gauge",
            |e| {
                let tile = nth(e, "TilePlaced", 0);
                let at = tile["data"].as_array().unwrap().len() - 1;
                tile["data"][at] = json!("0x1");
            },
            "the gauge 118 before",
        ),
        (
            "card",
            |e| {
                let again = nth(e, "TilePlaced", 0).clone();
                nth(e, "TilePlaced", 1)["keys"] = again["keys"].clone();
                nth(e, "TilePlaced", 1)["data"][1] = again["data"][1].clone();
            },
            "used already",
        ),
        (
            "tier",
            |e| {
                let at = e.iter().position(|x| x["name"] == "TierReached").unwrap();
                e.remove(at);
            },
            "tiers",
        ),
        (
            "raised",
            |e| {
                e.push(json!({"source": "colossus", "name": "BoardRaised", "keys": [period(week())], "data": ["0x1", "0x0"]}));
            },
            "raised already",
        ),
        (
            "place",
            |e| nth(e, "ColossusClaimed", 0)["data"][1] = json!("0x2"),
            "place 2",
        ),
        (
            "rings",
            |e| nth(e, "ColossusOpened", 1)["data"][0] = json!("0x2"),
            "rings 2",
        ),
    ];
    for (name, change, reason) in cases {
        let (indexer, _) = replayed(name, Some(change), 1000).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(reason), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_rings_the_tile_the_tier_and_the_claim() {
    let texts = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let check = |name: &str, keys: &[&str], data: &[&str]| {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == name).unwrap();
        let mut keys = texts(keys);
        keys.insert(0, event.selector().into());
        paved_indexer::decode::check(event, &keys, &texts(data)).map_err(|e| e.0)
    };
    let tile = |orientation: &str, sealed: &str| {
        let data = [
            "0x1",
            "0x0",
            "0x3",
            orientation,
            "0x1",
            "0x1",
            "0x0",
            "0x1",
            sealed,
            "0x10",
        ];
        check("TilePlaced", &["0x1", "0x1"], &data)
    };
    assert_eq!(tile("0x1", "0x3f"), Ok(true));
    assert_eq!(
        check("ColossusClaimed", &["0x1", "0x1"], &["0x3", "0x1", "0xaf"]),
        Ok(true)
    );
    let refused = [
        check("ColossusOpened", &["0x1"], &["0x0", "0x7"]),
        tile("0x5", "0x3f"),
        tile("0x1", "0x40"),
        check("TierReached", &["0x1"], &["0x4", "0x1"]),
        check("ColossusClaimed", &["0x1", "0x1"], &["0x3", "0x1", "0xae"]),
    ];
    let reasons = [
        "rings 0",
        "orientation 5",
        "sealed cell 64",
        "tier 4",
        "the rules give 175",
    ];
    for (refused, reason) in refused.into_iter().zip(reasons) {
        assert!(refused.as_ref().unwrap_err().contains(reason), "{refused:?}");
    }
}
