//! The attack v2 (#1228, part 4): Arena's `AttackPlayed` and the game of `AttackFinished` through the fake node, a reorg,
//! and the routes `/v1/players/{id}/attack` and `/v1/players/{id}/attacks/{n}/moves`, each answer checked against its
//! generated wire type.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_protocol::wire::indexer::{AttackMovesAnswer, PlayerArenaAttackAnswer};
use serde_json::{Value, json};

const ID: &str = "0x00000000000000000000000000000000000000000000000000000000000000a1";
const DEFENDER: &str = "0x00000000000000000000000000000000000000000000000000000000000000b2";

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

/// The indexer of a node (with an Arena) that mined `blocks` (each one transaction), settled.
async fn followed(name: &str, blocks: Vec<Vec<FakeEvent>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    node.with(|n| blocks.into_iter().for_each(|block| _ = n.mine(vec![block])));
    let file = File(format!(
        "{}/paved-attacks-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    ));
    let s = json!({"options": {"depth": 1000, "contracts": ["arena"]}});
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

/// A route's answer at the served block (its body, or the failure's debug text).
fn read(indexer: &Indexer, file: &File, path: &str) -> Result<Value, String> {
    let parts: Vec<&str> = ["", "v1", "players", ID].into_iter().chain(path.split('/')).collect();
    let read = paved_indexer::players::route(&parts, "").unwrap().unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let body = read(&db, indexer.served.as_ref().unwrap(), None).map_err(|e| format!("{e:?}"))?;
    Ok(serde_json::from_str(&body).unwrap())
}

/// The answer of `$path`, checked against its wire type `$ty` field for field (in the envelope).
macro_rules! get {
    ($ty:ty, $indexer:expr, $file:expr, $path:expr) => {
        read($indexer, $file, $path).inspect(|a| {
            let mut whole =
                json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
            whole.as_object_mut().unwrap().extend(a.as_object().unwrap().clone());
            let typed: $ty = serde_json::from_value(whole.clone()).unwrap();
            assert_eq!(serde_json::to_value(typed).unwrap(), whole);
        })
    };
}

fn attack(indexer: &Indexer, file: &File) -> Value {
    get!(PlayerArenaAttackAnswer, indexer, file, "attack").unwrap()["attack"].clone()
}

fn arena(name: &str, defender: u64, data: &[u64]) -> FakeEvent {
    event(Source::Arena, name, &[0xa1, defender], data)
}

/// Attack 1 on 0xb2: offer 1, target 100, a deck of 3.
fn opened() -> FakeEvent {
    arena("AttackOpened", 0xb2, &[1, 0, 1, 100, 3])
}

/// Move `index`: plan 5, discarded or built turned North at (10 + index, 20), the running score after it.
fn played(index: u64, discard: bool, score: u64) -> FakeEvent {
    let (orientation, x, y) = if discard { (0, 0, 0) } else { (1, 10 + index, 20) };
    event(
        Source::Arena,
        "AttackPlayed",
        &[0xa1],
        &[1, index, 5, u64::from(discard), orientation, x, y, score],
    )
}

/// The end of attack 1: game 7, its score and stars, surrendered or not, 5 crowns gained.
fn finished(score: u64, stars: u64, surrendered: bool) -> FakeEvent {
    arena(
        "AttackFinished",
        0xb2,
        &[1, 7, score, stars, u64::from(surrendered), 5, 0],
    )
}

#[tokio::test]
async fn the_routes_follow_the_moves_and_a_reorg_undoes_them() {
    let blocks = vec![
        vec![opened()],
        vec![played(0, false, 20), played(1, true, 20)],
        vec![played(2, false, 90), finished(90, 2, false)],
    ];
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let base = json!({"id": 1, "defender": DEFENDER, "npc": false, "target": 100, "size": 3, "started_at": 1_000_001});
    let with = |extra: Value| {
        let mut whole = base.clone();
        whole
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        whole
    };
    let ended = with(json!({"status": 2, "game": 7, "played": 3, "score": 90, "stars": 2}));
    assert_eq!(attack(&indexer, &file), ended);
    let one = |index: u64, discard: bool, score: u64, block: u64| {
        let (orientation, x, y) = if discard { (0, 0, 0) } else { (1, 10 + index, 20) };
        json!({"index": index, "plan": 5, "discard": discard, "orientation": orientation, "x": x, "y": y,
            "score": score, "block": block, "time": 1_000_000 + block})
    };
    let moves = vec![one(0, false, 20, 2), one(1, true, 20, 2), one(2, false, 90, 3)];
    let replay = json!({"attacker": ID, "id": 1, "defender": DEFENDER, "game": 7, "moves": moves});
    assert_eq!(
        get!(AttackMovesAnswer, &indexer, &file, "attacks/1/moves").unwrap(),
        replay
    );
    // The last move and the end undone: open again at its running score, its game unknown.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let open = with(json!({"status": 1, "game": null, "played": 2, "score": 20, "stars": 0}));
    assert_eq!(attack(&indexer, &file), open);
    let replay = json!({"attacker": ID, "id": 1, "defender": DEFENDER, "game": null, "moves": moves[..2]});
    assert_eq!(
        get!(AttackMovesAnswer, &indexer, &file, "attacks/1/moves").unwrap(),
        replay
    );
    // A surrender ends it there, its score the running one.
    node.with(|n| _ = n.mine(vec![vec![finished(20, 0, true)]]));
    indexer.settle().await.unwrap();
    let surrendered = with(json!({"status": 3, "game": 7, "played": 2, "score": 20, "stars": 0}));
    assert_eq!(attack(&indexer, &file), surrendered);
}

#[tokio::test]
async fn a_skipped_npc_and_no_attack() {
    let (indexer, _node, file) = followed("none", vec![vec![]]).await;
    assert_eq!(attack(&indexer, &file), Value::Null);
    assert!(
        get!(AttackMovesAnswer, &indexer, &file, "attacks/1/moves")
            .unwrap_err()
            .contains("NotFound")
    );
    let skipped = vec![vec![event(Source::Arena, "AttackSkipped", &[0xa1, 5], &[1])]];
    let (indexer, _node, file) = followed("skipped", skipped).await;
    let npc = "0x0000000000000000000000000000000000000000000000000000000000000005";
    let expected = json!({"id": 1, "status": 4, "defender": npc, "npc": true, "target": 0, "game": 0, "size": 0,
        "played": 0, "started_at": 1_000_001, "score": 0, "stars": 0});
    assert_eq!(attack(&indexer, &file), expected);
    assert!(
        get!(AttackMovesAnswer, &indexer, &file, "attacks/1/moves")
            .unwrap_err()
            .contains("NotFound")
    );
}
