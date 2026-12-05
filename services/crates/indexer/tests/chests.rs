//! The chests (#1228, part 2): Account's chest events through the fake node, the store's checks (each a halt), a reorg
//! that undoes a claim, a chest's Cobbles in the balance, the decoder's ranges and the route `/v1/players/{id}/chests`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{PlayerChestsAnswer, PlayerCobblesAnswer};
use serde_json::{Value, json};

const ID: &str = "0x00000000000000000000000000000000000000000000000000000000000000a1";

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        let _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{}{suffix}", self.0)));
    }
}

/// The indexer of a node that mined `blocks` (each one transaction), on a new database file, settled.
async fn followed(name: &str, blocks: Vec<Vec<FakeEvent>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    node.with(|n| blocks.into_iter().for_each(|block| _ = n.mine(vec![block])));
    let path = std::env::temp_dir().join(format!("paved-chests-{}-{name}", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000}});
    let (chain, store) = (common::chain(&node, &s), Store::open(&file.0, true).unwrap());
    let mut indexer = Indexer::new(chain, store, &common::config(&s), common::options(&s)).unwrap();
    indexer.settle().await.unwrap();
    (indexer, node, file)
}

/// The player's route `sub` at the served block, which parses as its generated wire type (`wire.ts`) beside an envelope.
fn answer(indexer: &Indexer, file: &File, sub: &str) -> Value {
    let parts = ["", "v1", "players", ID, sub];
    let read = paved_indexer::players::route(&parts, "").unwrap().unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let a: Value = serde_json::from_str(&read(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(a.as_object().unwrap().clone());
    let typed = match sub {
        "chests" => serde_json::to_value(serde_json::from_value::<PlayerChestsAnswer>(whole.clone()).unwrap()),
        "cobbles" => serde_json::to_value(serde_json::from_value::<PlayerCobblesAnswer>(whole.clone()).unwrap()),
        _ => Ok(whole.clone()),
    };
    assert_eq!(typed.unwrap(), whole, "{sub}");
    a
}

fn account(name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Account, name, &[0xa1], data)
}
fn granted(rank: u64, origin: u64, index: u64) -> FakeEvent {
    account("ChestGranted", &[rank, 5, origin, index])
}
fn opened(rank: u64, origin: u64, plans: u64, cobbles: u64) -> FakeEvent {
    account("ChestOpened", &[rank, origin, plans, cobbles])
}
fn claimed(plan: u64, copies: u64) -> FakeEvent {
    account("ChestClaimed", &[plan, copies])
}

/// A PvP rare chest and a Story basic one (blocks from 1, block `n` at 1,000,000 + `n` s); the rare opened (plans 7 and
/// 9, 10 Cobbles) and its plan 9 claimed; then the 10 Cobbles spent (the ledger's balance after it: 0).
fn blocks() -> Vec<Vec<FakeEvent>> {
    let spent = account("CobblesSpent", &[0x2222, 0x1, 10, 0]);
    vec![
        vec![granted(2, 0, 0), granted(1, 1, 1)],
        vec![opened(2, 0, 0x0907, 10)],
        vec![claimed(9, 1)],
        vec![spent],
    ]
}

#[tokio::test]
async fn the_route_follows_the_chests_and_a_reorg_undoes_them() {
    let (mut indexer, node, file) = followed("route", blocks()).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let story = json!({"rank": 1, "league": 5, "origin": 1, "block": 1, "time": 1_000_001});
    let chests = json!({"player_id": ID, "today": 1, "opened": 1, "pending": [story], "open": null, "dropped": 0});
    assert_eq!(answer(&indexer, &file, "chests"), chests);
    let plan = json!([{"plan": 9, "count": 1}]);
    assert_eq!(answer(&indexer, &file, "estate")["inventory"], plan);
    // The chest's 10 Cobbles, spent.
    assert_eq!(answer(&indexer, &file, "cobbles")["cobbles"], 0);
    // The claim and the spend replaced by empty blocks: the rare chest is open again, its Cobbles in the balance.
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    let open = json!({"rank": 2, "origin": 0, "plans": [7, 9], "cobbles": 10, "block": 2, "time": 1_000_002});
    assert_eq!(answer(&indexer, &file, "chests")["open"], open);
    assert_eq!(answer(&indexer, &file, "estate")["inventory"], json!([]));
    assert_eq!(answer(&indexer, &file, "cobbles")["cobbles"], 10);
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let then = |last: FakeEvent| [blocks()[..2].to_vec(), vec![vec![last]]].concat();
    let (four, drop) = (
        (0..4).map(|k| granted(1, 0, k)).collect(),
        account("ChestDropped", &[1, 0, 1]),
    );
    let pair = vec![vec![granted(1, 1, 0)], vec![opened(2, 0, 0x0907, 0)]];
    let cases = [
        ("index", vec![vec![granted(1, 0, 1)]], "0 chests are pending"),
        ("cap", vec![four], "3 PvP chests today"),
        ("drop", vec![vec![drop]], "reason 1, 0 PvP today, 0 pending"),
        ("none", vec![vec![opened(1, 0, 7, 0)]], "the oldest pending chest: None"),
        ("twice", then(opened(1, 1, 7, 0)), "a chest is open already"),
        ("oldest", pair, "chest: Some([1, 0, 0, 1, 1, 0])"),
        ("closed", vec![vec![claimed(7, 1)]], "plan 7, not one of an open chest"),
        ("shown", then(claimed(8, 1)), "plan 8, not one of an open chest"),
        ("copies", then(claimed(9, 2)), "2 copies, the inventory gives 1"),
    ];
    for (name, blocks, why) in cases {
        let (indexer, _, _file) = followed(name, blocks).await;
        let reason = &indexer.reason;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(reason.contains(why) && reason.contains(ID), "{name}: {reason}");
    }
}

#[test]
fn the_decoder_bounds_the_fields_and_the_rules_are_the_fixtures() {
    // Each case an event's initial and its data (decimal or hex); then a rank, a league, an origin, an index, a Story
    // drop for the cap, plans, Cobbles, a plan and copies past the rules.
    let good = "G 3 22 1 7, D 1 1 2, O 3 0 0x130201 10, O 2 0 0x0107 0, C 1 1";
    let bad = "G 4 0 0 0, G 1 23 0 0, G 1 0 2 0, G 1 0 0 8, D 1 1 1, O 2 0 0x070107 0, O 1 0 0x14 0, O 1 0 7 5, C 0 1, C 1 4096";
    let passes = |case: &str| {
        let mut words = case.split(' ');
        let event = match words.next() {
            Some("G") => Indexed::ChestGranted,
            Some("D") => Indexed::ChestDropped,
            Some("O") => Indexed::ChestOpened,
            _ => Indexed::ChestClaimed,
        };
        let number = |w: &str| {
            w.strip_prefix("0x")
                .map_or_else(|| w.parse(), |h| u64::from_str_radix(h, 16))
        };
        let data: Vec<String> = words.map(|w| format!("{:#x}", number(w).unwrap())).collect();
        let keys = vec![paved_chain::selector(event.name()), "0xa1".into()];
        paved_indexer::decode::check(event, &keys, &data).is_ok()
    };
    assert!(good.split(", ").all(passes), "{good}");
    assert!(!bad.split(", ").any(passes), "{bad}");
    let fixture: Value = serde_json::from_str(include_str!("../../../../contracts/fixtures/chests.json")).unwrap();
    use paved_indexer::chests::{BASE_PLANS, COBBLES, PVP_PER_DAY, TOP_LEAGUE};
    let copies = fixture["copies"].as_array().unwrap().len();
    let theirs = json!([fixture["per_day"], fixture["cobbles"], fixture["top_league"], copies]);
    assert_eq!(json!([PVP_PER_DAY, COBBLES, TOP_LEAGUE, BASE_PLANS]), theirs);
}
