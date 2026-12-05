//! The chests (#1228, part 2): Account's chest events through the fake node, the store's checks (each a halt), a reorg
//! that undoes a claim, the Cobbles of a chest in the ledger, the decoder's ranges and the route `/v1/players/{id}/chests`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{PlayerChestsAnswer, PlayerEstateAnswer};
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
    let path = std::env::temp_dir().join(format!("paved-chests-{}-{name}", std::process::id()));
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

/// The answer of the player's route `sub` (with `query`) at the served block.
fn answer(indexer: &Indexer, file: &File, sub: &str, query: &str) -> Value {
    let read = paved_indexer::players::route(&["", "v1", "players", ID, sub], query)
        .unwrap()
        .unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let a: Value = serde_json::from_str(&read(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    // Each answer is its generated wire type's (packages/chain/src/wire.ts), field for field, beside an envelope.
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(a.as_object().unwrap().clone());
    let typed = match sub {
        "chests" => serde_json::to_value(serde_json::from_value::<PlayerChestsAnswer>(whole.clone()).unwrap()),
        "estate" => serde_json::to_value(serde_json::from_value::<PlayerEstateAnswer>(whole.clone()).unwrap()),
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

/// A PvP rare chest and a Story basic one; the rare opened (plans 7 and 9, 10 Cobbles) and its plan 9 claimed.
fn chests() -> Vec<Vec<FakeEvent>> {
    vec![
        vec![granted(2, 0, 0), granted(1, 1, 1)],
        vec![opened(2, 0, 0x0907, 10)],
        vec![claimed(9, 1)],
    ]
}

#[tokio::test]
async fn the_route_follows_the_chests_and_a_reorg_undoes_them() {
    // The chest's 10 Cobbles are spent: the ledger's balance after it is 0.
    let blocks = [chests(), vec![vec![account("CobblesSpent", &[0x2222, 0x1, 10, 0])]]].concat();
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let story = json!({"rank": 1, "league": 5, "origin": 1, "block": 1, "time": 1_000_001});
    let rare = json!({"rank": 2, "origin": 0, "plan": 9, "cobbles": 10, "block": 3, "time": 1_000_003});
    let a = answer(&indexer, &file, "chests", "");
    let expected = json!({"player_id": ID, "today": 1, "opened": 1, "pending": [story], "open": null,
        "claimed": [rare], "dropped": 0});
    assert_eq!(a, expected);
    let estate = answer(&indexer, &file, "estate", "");
    assert_eq!(estate["inventory"], json!([{"plan": 9, "count": 1}]));
    assert_eq!(
        answer(&indexer, &file, "cobbles", "")["cobbles"],
        0,
        "the chest's 10 Cobbles, spent"
    );
    // The claim and the spend replaced by empty blocks: the rare chest is open again, the inventory empty.
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    let a = answer(&indexer, &file, "chests", "limit=5");
    let open = json!({"rank": 2, "origin": 0, "plans": [7, 9], "cobbles": 10, "block": 2, "time": 1_000_002});
    assert_eq!((&a["open"], &a["claimed"]), (&open, &json!([])));
    assert_eq!(answer(&indexer, &file, "estate", "")["inventory"], json!([]));
    assert_eq!(
        answer(&indexer, &file, "cobbles", "")["cobbles"],
        10,
        "the opened chest's Cobbles"
    );
}

/// The indexer halts on `blocks`, with a reason that holds `why` and the player.
async fn halts(name: &str, blocks: Vec<Vec<FakeEvent>>, why: &str) {
    let (indexer, _, _file) = followed(name, blocks).await;
    assert_eq!(indexer.status, Status::Halted, "{name}");
    assert!(
        indexer.reason.contains(why) && indexer.reason.contains(ID),
        "{name}: {}",
        indexer.reason
    );
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let base = chests();
    halts("index", vec![vec![granted(1, 0, 1)]], "index 1, 0 chests are pending").await;
    let four = (0..4).map(|k| granted(1, 0, k)).collect();
    halts("cap", vec![four], "3 PvP chests are granted already that day").await;
    let drop = account("ChestDropped", &[1, 0, 1]);
    halts(
        "drop",
        vec![vec![drop]],
        "reason 1, with 0 PvP chests that day and 0 pending",
    )
    .await;
    halts("none", vec![vec![opened(1, 0, 7, 0)]], "no chest is pending").await;
    halts(
        "twice",
        [&base[..2], &[vec![opened(1, 1, 7, 0)]]].concat(),
        "a chest is open already",
    )
    .await;
    let other = vec![vec![granted(1, 1, 0)], vec![opened(2, 0, 0x0907, 0)]];
    halts("oldest", other, "rank 2 of origin 0, the oldest chest is 1 of 1").await;
    halts("closed", vec![vec![claimed(7, 1)]], "no chest is open").await;
    halts(
        "shown",
        [&base[..2], &[vec![claimed(8, 1)]]].concat(),
        "plan 8, the open chest shows [7, 9]",
    )
    .await;
    halts(
        "copies",
        [&base[..2], &[vec![claimed(9, 2)]]].concat(),
        "2 copies, the inventory gives 1",
    )
    .await;
}

fn refused(event: Indexed, data: &[u64]) -> String {
    let keys = vec![paved_chain::selector(event.name()), "0xa1".into()];
    let data: Vec<String> = data.iter().map(|d| format!("{d:#x}")).collect();
    let checked = paved_indexer::decode::check(event, &keys, &data);
    checked.err().map_or(String::new(), |e| e.0)
}

#[test]
fn the_decoder_bounds_the_fields_and_the_rules_are_the_fixtures() {
    use Indexed::{ChestClaimed, ChestDropped, ChestGranted, ChestOpened};
    assert_eq!(refused(ChestGranted, &[3, 22, 1, 7]), "");
    assert!(refused(ChestGranted, &[4, 0, 0, 0]).contains("rank 4"));
    assert!(refused(ChestGranted, &[1, 23, 0, 0]).contains("league 23"));
    assert!(refused(ChestGranted, &[1, 0, 0, 8]).contains("index 8"));
    assert_eq!(refused(ChestDropped, &[1, 1, 2]), "");
    assert!(refused(ChestDropped, &[1, 1, 1]).contains("reason 1 for origin 1"));
    assert_eq!(refused(ChestOpened, &[3, 0, 0x130201, 10]), "");
    assert_eq!(refused(ChestOpened, &[2, 0, 0x0107, 0]), "");
    assert!(refused(ChestOpened, &[2, 0, 0x070107, 0]).contains("not 2 base plans"));
    assert!(refused(ChestOpened, &[1, 0, 0x14, 0]).contains("not 1 base plans"));
    assert!(refused(ChestOpened, &[1, 0, 0x7, 5]).contains("cobbles 5"));
    assert!(refused(ChestClaimed, &[0, 1]).contains("plan 0"));
    assert!(refused(ChestClaimed, &[1, 0x1000]).contains("copies 4096"));
    // The chests' constants are contracts/fixtures/chests.json's.
    let fixture: Value = serde_json::from_str(include_str!("../../../../contracts/fixtures/chests.json")).unwrap();
    use paved_indexer::chests::{BASE_PLANS, COBBLES, PVP_PER_DAY, TOP_LEAGUE};
    let ours = json!([PVP_PER_DAY, COBBLES, TOP_LEAGUE, BASE_PLANS]);
    let copies = fixture["copies"].as_array().unwrap().len();
    assert_eq!(
        ours,
        json!([fixture["per_day"], fixture["cobbles"], fixture["top_league"], copies])
    );
}
