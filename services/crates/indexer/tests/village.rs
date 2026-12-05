//! The village (#1228, part 3): Village's `LayoutSaved` and `LayoutActivated` through the fake node, the store's checks
//! (each a halt), a reorg that undoes an activation, the decoder's ranges and packing, and the route
//! `/v1/players/{id}/village`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::PlayerVillageAnswer;
use serde_json::{Value, json};

const ID: &str = "0x00000000000000000000000000000000000000000000000000000000000000a1";

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

/// The indexer of a node (with a Village) that mined `blocks` (each one transaction), settled.
async fn followed(name: &str, blocks: Vec<Vec<FakeEvent>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    node.with(|n| blocks.into_iter().for_each(|block| _ = n.mine(vec![block])));
    let path = std::env::temp_dir().join(format!("paved-village-{}-{name}", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000, "contracts": ["village"]}});
    let (chain, config, store) = (
        common::chain(&node, &s),
        common::config(&s),
        Store::open(&file.0, true).unwrap(),
    );
    let mut indexer = Indexer::new(chain, store, &config, common::options(&s)).unwrap();
    indexer.settle().await.unwrap();
    (indexer, node, file)
}

/// The route's answer at the served block, checked against its generated wire type field for field.
fn village(indexer: &Indexer, file: &File) -> Value {
    let read = paved_indexer::players::route(&["", "v1", "players", ID, "village"], "")
        .unwrap()
        .unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let a: Value = serde_json::from_str(&read(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(a.as_object().unwrap().clone());
    let typed: PlayerVillageAnswer = serde_json::from_value(whole.clone()).unwrap();
    assert_eq!(serde_json::to_value(typed).unwrap(), whole);
    a
}

/// Tiles (plan, orientation, x, y relative to the Town Hall) packed as `village::packing::encode` does, canonical.
fn pack(tiles: &[[i64; 4]]) -> Vec<String> {
    tiles
        .chunks(9)
        .map(|felt| {
            let bits = |t: &[i64; 4]| (t[0] | t[1] << 8 | (t[2] + 64) << 11 | (t[3] + 64) << 18) as u128;
            let half = |ts: &[[i64; 4]]| ts.iter().rev().fold(0u128, |h, t| h << 25 | bits(t));
            let (low, high) = (half(&felt[..felt.len().min(5)]), half(&felt[felt.len().min(5)..]));
            let hex = format!("{high:032x}{low:032x}");
            format!("0x{}", hex.trim_start_matches('0'))
        })
        .collect()
}

fn saved(slot: u64, slots: u64, score: u64, active: bool, tiles: &[[i64; 4]]) -> FakeEvent {
    let packed = pack(tiles);
    let head = [
        slot,
        tiles.len() as u64,
        slots,
        score,
        active.into(),
        packed.len() as u64,
    ];
    let mut e = event(Source::Village, "LayoutSaved", &[0xa1], &head);
    e.data.extend(packed);
    e
}

fn activated(slot: u64) -> FakeEvent {
    event(Source::Village, "LayoutActivated", &[0xa1], &[slot])
}

/// Founded with starter 3 (plans 11, 9, 2, 2, 2, 10, 10, 10), 200 Cobbles, then slot 1 bought (100).
fn founded() -> Vec<FakeEvent> {
    let account = |name: &str, data: &[u64]| event(Source::Account, name, &[0xa1], data);
    let claim = event(Source::Missions, "CobblesClaimed", &[0xa1], &[6, 1, 1, 200, 200]);
    let mut spent = account("CobblesSpent", &[0x2222, 0, 100, 100]);
    spent.data[1] = format!("0x{}", hex(b"LAYOUT_SLOT"));
    vec![
        account("Founded", &[3]),
        claim,
        spent,
        account("LayoutSlotBought", &[1]),
    ]
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

const ROAD: [[i64; 4]; 3] = [[2, 1, 2, 0], [2, 2, 3, 0], [10, 4, -1, 1]];

#[tokio::test]
async fn the_route_follows_the_layouts_and_a_reorg_undoes_an_activation() {
    let blocks = vec![
        founded(),
        vec![saved(0, 9, 12, true, &ROAD)],
        vec![saved(1, 9, 0, false, &[])],
        vec![saved(1, 9, 30, false, &ROAD[..2])],
        vec![activated(1)],
    ];
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let placed = |n: usize| {
        let tiles = ROAD[..n]
            .iter()
            .map(|[p, o, x, y]| json!({"plan": p, "orientation": o, "x": x, "y": y}));
        tiles.collect::<Vec<_>>()
    };
    let first = json!({"slot": 0, "tiles": 3, "slots": 9, "score": 12, "packed": pack(&ROAD), "placed": placed(3),
        "block": 2, "time": 1_000_002});
    let second = json!({"slot": 1, "tiles": 2, "slots": 9, "score": 30, "packed": pack(&ROAD[..2]),
        "placed": placed(2), "block": 4, "time": 1_000_004});
    let expected = json!({"player_id": ID, "active": 1, "layouts": [first, second]});
    assert_eq!(village(&indexer, &file), expected);
    // The activation replaced by an empty block, then the save of slot 1 too: the save before it is served.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(village(&indexer, &file)["active"], 0);
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    let a = village(&indexer, &file);
    assert_eq!(a["layouts"][1]["tiles"], 0);
    assert_eq!(a["layouts"][1]["packed"], json!([]));
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let cases = [
        (
            "unfounded",
            vec![vec![saved(0, 9, 0, true, &ROAD)]],
            "the village is not founded",
        ),
        (
            "slot",
            vec![founded()[..1].to_vec(), vec![saved(1, 9, 0, false, &ROAD)]],
            "slot 1 is not bought",
        ),
        (
            "slots",
            vec![founded(), vec![saved(0, 11, 0, true, &ROAD)]],
            "slots 11, the Town Hall at level 1 has 9",
        ),
        (
            "active",
            vec![founded(), vec![saved(1, 9, 0, true, &ROAD)]],
            "active 1, the active slot is 0",
        ),
        (
            "plan",
            vec![founded(), vec![saved(0, 9, 0, true, &[[3, 1, 2, 0]])]],
            "1 tiles of plan 3, 0 held",
        ),
        (
            "copies",
            vec![founded(), vec![saved(0, 9, 0, true, &[[2, 1, 2, 0]; 4])]],
            "4 tiles of plan 2, 3 held",
        ),
        (
            "empty",
            vec![founded(), vec![activated(2)]],
            "slot 2 has no layout saved",
        ),
    ];
    for (name, blocks, why) in cases {
        let (indexer, _, _file) = followed(name, blocks).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(why), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_fields_and_reads_the_packing() {
    let refused = |e: FakeEvent| {
        let event = if e.data.len() == 1 {
            Indexed::LayoutActivated
        } else {
            Indexed::LayoutSaved
        };
        let checked = paved_indexer::decode::check(event, &e.keys, &e.data);
        checked.err().map_or(String::new(), |e| e.0)
    };
    // `test_packing_a_tile_is_25_bits` of contracts/src/tests/village.cairo: tile(17, 2, -1, 3).
    let one = format!("{:#x}", 17 + 2 * 0x100 + 63 * 0x800 + 67 * 0x40000);
    assert_eq!(
        paved_indexer::village::tiles(std::slice::from_ref(&one)),
        Some(vec![[17, 2, -1, 3]])
    );
    assert_eq!(pack(&[[17, 2, -1, 3]]), [one]);
    assert_eq!(paved_indexer::village::tiles(&["0x0".into()]), None, "an empty felt");
    let ten = [[2, 1, 2, 0]; 10];
    assert_eq!(refused(saved(2, 11, 0, false, &ten)), "");
    assert_eq!(refused(saved(0, 9, 0, false, &[])), "");
    assert!(refused(activated(3)).contains("slot 3, expected 0 to 2"));
    assert!(refused(saved(0, 10, 0, false, &ROAD)).contains("slots 10, no Town Hall level"));
    assert!(refused(saved(0, 9, 0, false, &ten[..9])).contains("9 tiles, more than 9 slots"));
    assert!(refused(saved(0, 9, 0, false, &[[2, 0, 2, 0]])).contains("orientation 0"));
    let mut count = saved(0, 9, 0, false, &ROAD);
    count.data[1] = "0x2".into();
    assert!(refused(count).contains("3 tiles packed, the event says 2"));
    // A first felt not full (two felts of 5 tiles each), then a tile after a zero field.
    let mut short = saved(0, 11, 0, false, &ten);
    short.data[6] = pack(&ten[..5])[0].clone();
    assert!(refused(short).contains("not packed as Village packs them"));
    let mut gap = saved(0, 9, 0, false, &ROAD[..1]);
    gap.data[6] = format!("{:#x}", 1u128 << 50 | 0x201);
    assert!(refused(gap).contains("not packed as Village packs them"));
}
