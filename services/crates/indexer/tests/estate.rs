//! The estate and the inventory (#1228, part 1): Account's Hall events through the fake node, the store's checks (each a
//! halt), a reorg that undoes an upgrade, the decoder's ranges and the route `/v1/players/{id}/estate`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::PlayerEstateAnswer;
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

/// The indexer of a node that mined `blocks` (each one transaction), on a new database file, settled.
async fn followed(name: &str, blocks: Vec<Vec<FakeEvent>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    node.with(|n| blocks.into_iter().for_each(|block| _ = n.mine(vec![block])));
    let path = std::env::temp_dir().join(format!("paved-estate-{}-{name}", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000}});
    let (chain, config, store) = (
        common::chain(&node, &s),
        common::config(&s),
        Store::open(&file.0, true).unwrap(),
    );
    let mut indexer = Indexer::new(chain, store, &config, common::options(&s)).unwrap();
    indexer.settle().await.unwrap();
    (indexer, node, file)
}

/// The route's answer at the served block: level, slots, bought and inventory, then the founding's starter.
fn estate(indexer: &Indexer, file: &File, player: &str) -> (Value, Value) {
    let parts = ["", "v1", "players", player, "estate"];
    let read = paved_indexer::players::route(&parts, "").unwrap().unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let a: Value = serde_json::from_str(&read(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    assert_eq!(a["player_id"], player);
    // The answer is its generated wire type's (packages/chain/src/wire.ts), field for field, beside an envelope.
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(a.as_object().unwrap().clone());
    let typed: PlayerEstateAnswer = serde_json::from_value(whole.clone()).unwrap();
    assert_eq!(serde_json::to_value(typed).unwrap(), whole);
    (
        json!([a["level"], a["slots"], a["bought"], a["inventory"]]),
        a["founded"]["starter"].clone(),
    )
}

fn account(name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Account, name, &[0xa1], data)
}

/// Account's `CobblesSpent` of `reason` (a short string), then the estate event it pays for.
fn paid(reason: &str, cobbles: u64, balance: u64, then: FakeEvent) -> Vec<FakeEvent> {
    let mut spent = account("CobblesSpent", &[0x2222, 0, cobbles, balance]);
    spent.data[1] = format!("0x{}", reason.bytes().map(|b| format!("{b:02x}")).collect::<String>());
    vec![spent, then]
}

/// 200 Cobbles (a village reward), then level 2 (100 XP); Town Hall to `level` at `cobbles`; slot 1 at 100.
fn funded() -> Vec<FakeEvent> {
    let claim = event(Source::Missions, "CobblesClaimed", &[0xa1], &[6, 1, 1, 200, 200]);
    vec![claim, account("XpGained", &[1, 100, 100, 2])]
}
fn founded() -> Vec<FakeEvent> {
    vec![account("Founded", &[3])]
}
fn hall(cobbles: u64, level: u64, slots: u64) -> Vec<FakeEvent> {
    paid(
        "TOWN_HALL",
        cobbles,
        200 - cobbles,
        account("TownHallUpgraded", &[level, slots]),
    )
}
fn slot(balance: u64) -> Vec<FakeEvent> {
    paid("LAYOUT_SLOT", 100, balance, account("LayoutSlotBought", &[1]))
}

#[tokio::test]
async fn the_estate_route_follows_the_hall_and_a_reorg_undoes_it() {
    let blocks = vec![[founded(), funded()].concat(), hall(40, 2, 11), slot(60)];
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    // Starter 3: plans 11, 9, 2, 2, 2, 10, 10, 10 (contracts/fixtures/estate.json).
    let held =
        json!([{"plan": 2, "count": 3}, {"plan": 9, "count": 1}, {"plan": 10, "count": 3}, {"plan": 11, "count": 1}]);
    assert_eq!(estate(&indexer, &file, ID), (json!([2, 11, 3, held]), json!(3)));
    let none = estate(&indexer, &file, &format!("0x{:0>64}", "b2"));
    assert_eq!(none, (json!([0, 0, 0, []]), Value::Null));
    // The last two blocks replaced by empty ones: the upgrade and the slot are undone, the founding stays.
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(estate(&indexer, &file, ID), (json!([1, 9, 1, held]), json!(3)));
}

/// The indexer halts on the founding and funding, then `then`, with a reason that holds `why` and the player.
async fn halts(name: &str, then: Vec<Vec<FakeEvent>>, why: &str) {
    let (indexer, _, _file) = followed(name, [vec![founded(), funded()], then].concat()).await;
    assert_eq!(indexer.status, Status::Halted, "{name}");
    assert!(
        indexer.reason.contains(why) && indexer.reason.contains(ID),
        "{name}: {}",
        indexer.reason
    );
}

#[tokio::test]
async fn the_stores_checks_halt() {
    halts("twice", vec![founded()], "the village is already founded").await;
    let (unfounded, _, _file) = followed("unfounded", vec![funded(), hall(40, 2, 11)]).await;
    assert!(
        unfounded.reason.contains("no village is founded"),
        "{}",
        unfounded.reason
    );
    let unpaid = vec![account("TownHallUpgraded", &[2, 11])];
    halts("unpaid", vec![unpaid], "no CobblesSpent 'TOWN_HALL'").await;
    halts("price", vec![hall(39, 2, 11)], "'TOWN_HALL' of 40 before it").await;
    halts("skip", vec![hall(40, 3, 13)], "level 3, the Town Hall is at 1").await;
    halts("slot", vec![slot(100), slot(0)], "slot 1 is already open").await;
    // No XP: level 1.
    let low = vec![founded(), funded()[..1].to_vec(), hall(40, 2, 11)];
    let (low, _, _file) = followed("low", low).await;
    assert!(low.reason.contains("level 1, the upgrade asks 2"), "{}", low.reason);
}

fn refused(event: Indexed, data: &[&str]) -> String {
    let keys = vec![paved_chain::selector(event.name()), "0xa1".into()];
    let data: Vec<String> = data.iter().map(|d| (*d).to_owned()).collect();
    let checked = paved_indexer::decode::check(event, &keys, &data);
    checked.err().map_or(String::new(), |e| e.0)
}

#[test]
fn the_decoder_bounds_the_estates_fields() {
    use Indexed::{Founded, LayoutSlotBought, TownHallUpgraded};
    assert_eq!(refused(Founded, &["0x3f"]), "");
    assert!(refused(Founded, &["0x40"]).contains("starter 64"));
    assert_eq!(refused(TownHallUpgraded, &["0xa", "0x1b"]), "");
    assert!(refused(TownHallUpgraded, &["0xb", "0x1d"]).contains("level 11"));
    assert!(refused(TownHallUpgraded, &["0x1", "0x9"]).contains("level 1,"));
    assert!(refused(TownHallUpgraded, &["0x2", "0xc"]).contains("slots 12"));
    assert_eq!(refused(LayoutSlotBought, &["0x2"]), "");
    assert!(refused(LayoutSlotBought, &["0x0"]).contains("not a slot"));
    assert!(refused(LayoutSlotBought, &["0x3"]).contains("not a slot"));
}
