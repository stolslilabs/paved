//! The village (#1228, part 3): Village's `LayoutSaved` and `LayoutActivated` through the fake node, a reorg, and the
//! route `/v1/players/{id}/village`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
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

const ROAD: [[i64; 4]; 3] = [[2, 1, 2, 0], [2, 2, 3, 0], [10, 4, -1, 1]];

#[tokio::test]
async fn the_route_follows_the_layouts_and_a_reorg_undoes_them() {
    let blocks = vec![
        vec![saved(0, 9, 1, &ROAD)],
        vec![saved(1, 9, 0, &[])],
        vec![saved(1, 9, 0, &ROAD[..2])],
        vec![activated(1)],
    ];
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let layout = |slot: u64, n: usize, block: u64| {
        json!({"slot": slot, "tiles": n, "slots": 9, "score": 10 * slot, "packed": pack(&ROAD[..n]), "block": block,
            "time": 1_000_000 + block})
    };
    let expected = json!({"player_id": ID, "active": 1, "layouts": [layout(0, 3, 1), layout(1, 2, 3)]});
    assert_eq!(village(&indexer, &file), expected);
    // The activation replaced by an empty block, then the second save of slot 1 too: the first is served.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(village(&indexer, &file)["active"], 0);
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(village(&indexer, &file)["layouts"][1], layout(1, 0, 2));
}
