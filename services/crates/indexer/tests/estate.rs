//! The estate and the inventory (#1228, part 1): Account's Hall events through the fake node, the store's checks (each a
//! halt), a reorg that undoes an upgrade, the decoder's ranges and the route `/v1/players/{id}/estate`, whose answer is
//! what `Account.estate` returns for the same events (`contracts/src/components/hall.cairo`).

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_chain::selector;
use paved_indexer::decode::check;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::PlayerEstateAnswer;
use rusqlite::Connection;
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

/// The indexer of `node` on a new database file (`rebuild`: from empty), settled.
async fn followed(node: &FakeNode, name: &str) -> (Indexer, File) {
    let path = std::env::temp_dir().join(format!("paved-estate-{}-{name}.sqlite", std::process::id()));
    let file = File(path.to_string_lossy().into_owned());
    let scenario = json!({"options": {"depth": 1000}});
    let store = Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(
        common::chain(node, &scenario),
        store,
        &common::config(&scenario),
        common::options(&scenario),
    )
    .unwrap();
    indexer.settle().await.unwrap();
    (indexer, file)
}

/// The route's answer at the served block.
fn estate(indexer: &Indexer, file: &File, player: &str) -> Value {
    let read = paved_indexer::players::route(&["", "v1", "players", player, "estate"], "")
        .unwrap()
        .unwrap();
    let db = Connection::open(&file.0).unwrap();
    let rows: Value = serde_json::from_str(&read(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    // The answer is its generated wire type's (packages/chain/src/wire.ts), field for field, beside an envelope.
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(rows.as_object().unwrap().clone());
    let typed: PlayerEstateAnswer = serde_json::from_value(whole.clone()).unwrap();
    assert_eq!(serde_json::to_value(typed).unwrap(), whole);
    rows
}

fn account(name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Account, name, &[0xa1], data)
}

/// Account's `CobblesSpent` of `reason` (a short string).
fn spent(reason: &str, cobbles: u64, balance: u64) -> FakeEvent {
    let mut e = account("CobblesSpent", &[0x2222, 0, cobbles, balance]);
    e.data[1] = format!("0x{}", reason.bytes().map(|b| format!("{b:02x}")).collect::<String>());
    e
}

/// 200 Cobbles (a village reward), then level 2 (100 XP).
fn funded() -> Vec<FakeEvent> {
    vec![
        event(Source::Missions, "CobblesClaimed", &[0xa1], &[6, 1, 1, 200, 200]),
        account("XpGained", &[1, 100, 100, 2]),
    ]
}

fn founded() -> Vec<FakeEvent> {
    vec![account("Founded", &[3])]
}

/// The Town Hall to `level` at `cobbles` (40 to level 2), from 200 Cobbles.
fn hall(cobbles: u64, level: u64, slots: u64) -> Vec<FakeEvent> {
    vec![
        spent("TOWN_HALL", cobbles, 200 - cobbles),
        account("TownHallUpgraded", &[level, slots]),
    ]
}

/// Slot 1 (100 Cobbles).
fn slot(balance: u64) -> Vec<FakeEvent> {
    vec![spent("LAYOUT_SLOT", 100, balance), account("LayoutSlotBought", &[1])]
}

#[tokio::test]
async fn the_estate_route_follows_the_hall_and_a_reorg_undoes_it() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![founded(), funded()]);
        n.mine(vec![hall(40, 2, 11)]);
        n.mine(vec![slot(60)]);
    });
    let (mut indexer, file) = followed(&node, "route").await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    // Starter 3: plans 11, 9, 2, 2, 2, 10, 10, 10 (contracts/fixtures/estate.json).
    let inventory =
        json!([{"plan": 2, "count": 3}, {"plan": 9, "count": 1}, {"plan": 10, "count": 3}, {"plan": 11, "count": 1}]);
    let answer = estate(&indexer, &file, ID);
    assert_eq!(answer["founded"]["starter"], 3);
    let view = |a: &Value| {
        [
            a["level"].clone(),
            a["slots"].clone(),
            a["bought"].clone(),
            a["inventory"].clone(),
        ]
    };
    assert_eq!(view(&answer), [json!(2), json!(11), json!(3), inventory.clone()]);
    let b2 = format!("0x{:0>64}", "b2");
    let none = json!({"player_id": b2, "founded": null, "level": 0, "slots": 0, "bought": 0, "inventory": []});
    assert_eq!(estate(&indexer, &file, &b2), none);

    // The last two blocks replaced by empty ones: the upgrade and the slot are undone, the founding stays.
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(
        view(&estate(&indexer, &file, ID)),
        [json!(1), json!(9), json!(1), inventory]
    );
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let unpaid = vec![account("TownHallUpgraded", &[2, 11])];
    let cases = [
        ("twice", vec![founded(), founded()], "the village is already founded"),
        ("unfounded", vec![funded(), hall(40, 2, 11)], "no village is founded"),
        (
            "unpaid",
            vec![founded(), funded(), unpaid],
            "no CobblesSpent 'TOWN_HALL'",
        ),
        (
            "price",
            vec![founded(), funded(), hall(39, 2, 11)],
            "'TOWN_HALL' of its price (40)",
        ),
        (
            "skip",
            vec![founded(), funded(), hall(40, 3, 13)],
            "level 3, the Town Hall is at 1",
        ),
        (
            "low",
            vec![founded(), funded()[..1].to_vec(), hall(40, 2, 11)],
            "the player is at level 1, the upgrade asks 2",
        ),
        (
            "slot",
            vec![founded(), funded(), slot(100), slot(0)],
            "slot 1 is already open",
        ),
    ];
    for (name, blocks, expected) in cases {
        let node = FakeNode::start(1).await;
        node.with(|n| blocks.into_iter().for_each(|block| _ = n.mine(vec![block])));
        let (indexer, _file) = followed(&node, name).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(
            indexer.reason.contains(expected) && indexer.reason.contains(ID),
            "{name}: {}",
            indexer.reason
        );
    }
}

#[test]
fn the_decoder_bounds_the_estates_fields() {
    let refused = |event: Indexed, data: &[&str]| {
        let keys = vec![selector(event.name()), "0xa1".into()];
        let data: Vec<String> = data.iter().map(|d| (*d).to_owned()).collect();
        check(event, &keys, &data).err().map_or(String::new(), |e| e.0)
    };
    assert_eq!(refused(Indexed::Founded, &["0x3f"]), "");
    assert!(refused(Indexed::Founded, &["0x40"]).contains("starter 64"));
    assert_eq!(refused(Indexed::TownHallUpgraded, &["0xa", "0x1b"]), "");
    for (level, slots, why) in [
        ("0xb", "0x1d", "level 11"),
        ("0x1", "0x9", "level 1,"),
        ("0x2", "0xc", "slots 12"),
    ] {
        assert!(
            refused(Indexed::TownHallUpgraded, &[level, slots]).contains(why),
            "{why}"
        );
    }
    assert_eq!(refused(Indexed::LayoutSlotBought, &["0x2"]), "");
    for slot in ["0x0", "0x3"] {
        assert!(refused(Indexed::LayoutSlotBought, &[slot]).contains("not a slot"));
    }
}
