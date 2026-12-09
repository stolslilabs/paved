//! The village (#1228, part 3): Village's `LayoutSaved` and `LayoutActivated` through the fake node, the store's checks
//! (each a halt), a reorg, the decoder's ranges and packing, and the route `/v1/players/{id}/village`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::PlayerVillageAnswer;
use serde_json::{Value, json};

const ID: &str = "0x00000000000000000000000000000000000000000000000000000000000000a1";

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

/// The indexer of a node (with a Village) that mined `blocks` (each one transaction), settled.
async fn followed(name: &str, blocks: Vec<Vec<FakeEvent>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    node.with(|n| blocks.into_iter().for_each(|block| _ = n.mine(vec![block])));
    let file = File(format!(
        "{}/paved-village-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    ));
    let s = json!({"options": {"depth": 1000, "contracts": ["village"]}});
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
    let bits = |t: &[i64; 4]| (t[0] | t[1] << 8 | (t[2] + 64) << 11 | (t[3] + 64) << 18) as u128;
    let half = |ts: &[[i64; 4]]| ts.iter().rev().fold(0u128, |h, t| h << 25 | bits(t));
    let felt = |f: &[[i64; 4]]| (half(&f[..f.len().min(5)]), half(&f[f.len().min(5)..]));
    let hex = |(low, high): (u128, u128)| format!("0x{}", format!("{high:032x}{low:032x}").trim_start_matches('0'));
    tiles.chunks(9).map(|f| hex(felt(f))).collect()
}

fn saved(slot: u64, slots: u64, active: u64, tiles: &[[i64; 4]]) -> FakeEvent {
    let packed = pack(tiles);
    let head = [slot, tiles.len() as u64, slots, 10 * slot, active, packed.len() as u64];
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
    let mut spent = account("CobblesSpent", &[0x2222, 0, 100, 100]);
    spent.data[1] = format!(
        "0x{}",
        b"LAYOUT_SLOT".iter().map(|b| format!("{b:02x}")).collect::<String>()
    );
    let claim = event(Source::Missions, "CobblesClaimed", &[0xa1], &[6, 1, 1, 200, 200]);
    vec![
        account("Founded", &[3]),
        claim,
        spent,
        account("LayoutSlotBought", &[1]),
    ]
}

const ROAD: [[i64; 4]; 3] = [[2, 1, 2, 0], [2, 2, 3, 0], [10, 4, -1, 1]];

#[tokio::test]
async fn the_route_follows_the_layouts_and_a_reorg_undoes_them() {
    let blocks = [founded(), vec![saved(0, 9, 1, &ROAD)], vec![saved(1, 9, 0, &[])]];
    let blocks = [&blocks[..], &[vec![saved(1, 9, 0, &ROAD[..2])], vec![activated(1)]]].concat();
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let layout = |slot: u64, n: usize, block: u64| {
        json!({"slot": slot, "tiles": n, "slots": 9, "score": 10 * slot, "packed": pack(&ROAD[..n]), "block": block,
            "time": 1_000_000 + block})
    };
    let expected = json!({"player_id": ID, "active": 1, "layouts": [layout(0, 3, 2), layout(1, 2, 4)]});
    assert_eq!(village(&indexer, &file), expected);
    // The activation replaced by an empty block, then the second save of slot 1 too: the first is served.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(village(&indexer, &file)["active"], 0);
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(village(&indexer, &file)["layouts"][1], layout(1, 0, 3));
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let after = |e: FakeEvent| vec![founded(), vec![e]];
    let cases = [
        (
            "unfounded",
            vec![vec![saved(0, 9, 1, &ROAD)]],
            "the village is not founded",
        ),
        (
            "slot",
            vec![founded()[..1].to_vec(), vec![saved(1, 9, 0, &ROAD)]],
            "slot 1 is not bought",
        ),
        (
            "slots",
            after(saved(0, 11, 1, &ROAD)),
            "slots 11, the Town Hall at level 1 has 9",
        ),
        ("active", after(saved(1, 9, 1, &ROAD)), "active 1, the active slot is 0"),
        (
            "plan",
            after(saved(0, 9, 1, &[[3, 1, 2, 0]])),
            "1 tiles of plan 3, 0 held",
        ),
        (
            "copies",
            after(saved(
                0,
                9,
                1,
                &[[2, 1, 2, 0], [2, 1, 3, 0], [2, 1, 4, 0], [2, 1, 5, 0]],
            )),
            "4 tiles of plan 2, 3 held",
        ),
        ("empty", after(activated(2)), "slot 2 has no layout saved"),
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
        let event = [Indexed::LayoutActivated, Indexed::LayoutSaved][usize::from(e.data.len() > 1)];
        paved_indexer::decode::check(event, &e.keys, &e.data)
            .err()
            .map_or(String::new(), |e| e.0)
    };
    // `test_packing_a_tile_is_25_bits` of contracts/src/tests/village.cairo: tile(17, 2, -1, 3).
    let one = format!("{:#x}", 17 + 2 * 0x100 + 63 * 0x800 + 67 * 0x40000);
    assert_eq!(
        paved_indexer::village::tiles(std::slice::from_ref(&one)),
        Some(vec![[17, 2, -1, 3]])
    );
    assert_eq!(pack(&[[17, 2, -1, 3]]), [one]);
    assert_eq!(paved_indexer::village::tiles(&["0x0".into()]), None, "an empty felt");
    assert_eq!(
        paved_indexer::village::tiles(&vec!["0x1".to_owned(); 4]),
        None,
        "a fourth felt"
    );
    let ten: [[i64; 4]; 10] = std::array::from_fn(|i| [2, 1, 2 + i as i64, 0]);
    assert_eq!(refused(saved(2, 11, 0, &ten)), "");
    assert_eq!(refused(saved(0, 9, 0, &[])), "");
    assert!(refused(activated(3)).contains("slot 3, expected 0 to 2"));
    assert!(refused(saved(0, 10, 0, &ROAD)).contains("slots 10, no Town Hall level"));
    assert!(refused(saved(0, 9, 0, &ten[..9])).contains("9 tiles, more than 9 slots"));
    assert!(refused(saved(0, 9, 0, &[[2, 0, 2, 0]])).contains("orientation 0"));
    assert!(refused(saved(0, 9, 0, &[[2, 1, 1, 1]])).contains("the Town Hall's cell (1, 1)"));
    assert!(refused(saved(0, 9, 0, &[[2, 1, 2, 0], [2, 2, 2, 0]])).contains("two tiles on the cell (2, 0)"));
    let mut count = saved(0, 9, 0, &ROAD);
    count.data[1] = "0x2".into();
    assert!(refused(count).contains("3 tiles packed, the event says 2"));
    // A first felt not full (two felts of 5 tiles each), then a tile after a zero field.
    let (mut short, mut gap) = (saved(0, 11, 0, &ten), saved(0, 9, 0, &ROAD[..1]));
    (short.data[6], gap.data[6]) = (pack(&ten[..5])[0].clone(), format!("{:#x}", 1u128 << 50 | 0x201));
    assert!(refused(short).contains("not packed as Village packs them"));
    assert!(refused(gap).contains("not packed as Village packs them"));
}
