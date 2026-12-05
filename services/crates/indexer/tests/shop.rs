//! The daily shop (#1228, part 2): Account's `TileBought` through the fake node, the store's checks (each a halt), a
//! reorg that undoes a purchase, the decoder's ranges and the route `/v1/players/{id}/shop`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{PlayerEstateAnswer, PlayerShopAnswer};
use serde_json::{Value, json};

const ID: &str = "0x00000000000000000000000000000000000000000000000000000000000000a1";
/// The fake node's blocks are 1 and on, block `n` at 1,000,000 + `n` s: chain day 11.
const DAY: u64 = 11;

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

/// The indexer of a node that mined 100 Cobbles for the player, then `blocks` (each one transaction), settled.
async fn followed(name: &str, blocks: Vec<Vec<FakeEvent>>) -> (Indexer, FakeNode, File) {
    let node = FakeNode::start(1).await;
    let claim = event(Source::Missions, "CobblesClaimed", &[0xa1], &[6, 1, 1, 100, 100]);
    node.with(|n| {
        [vec![claim]]
            .into_iter()
            .chain(blocks)
            .for_each(|block| _ = n.mine(vec![block]))
    });
    let path = std::env::temp_dir().join(format!("paved-shop-{}-{name}", std::process::id()));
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
        "shop" => serde_json::to_value(serde_json::from_value::<PlayerShopAnswer>(whole.clone()).unwrap()),
        "estate" => serde_json::to_value(serde_json::from_value::<PlayerEstateAnswer>(whole.clone()).unwrap()),
        _ => Ok(whole.clone()),
    };
    assert_eq!(typed.unwrap(), whole, "{sub}");
    a
}

fn tile(player: u64, data: &[u64]) -> FakeEvent {
    event(Source::Account, "TileBought", &[player], data)
}

/// Account's `CobblesSpent` 'SHOP_TILE' of `price`, then the `TileBought` it pays for.
fn bought(day: u64, slot: u64, plan: u64, price: u64, balance: u64) -> Vec<FakeEvent> {
    let mut spent = event(Source::Account, "CobblesSpent", &[0xa1], &[0x2222, 0, price, balance]);
    spent.data[1] = format!(
        "0x{}",
        b"SHOP_TILE".iter().map(|b| format!("{b:02x}")).collect::<String>()
    );
    vec![spent, tile(0xa1, &[day, slot, plan, price])]
}

#[tokio::test]
async fn the_route_follows_the_purchases_and_a_reorg_undoes_them() {
    // Plan 7 (common: 10) in slot 0, then plan 16 (uncommon: 20) in slot 2.
    let blocks = vec![bought(DAY, 0, 7, 10, 90), bought(DAY, 2, 16, 20, 70)];
    let (mut indexer, node, file) = followed("route", blocks).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let first = json!({"slot": 0, "plan": 7, "price": 10, "block": 2, "time": 1_000_002});
    let second = json!({"slot": 2, "plan": 16, "price": 20, "block": 3, "time": 1_000_003});
    let expected = json!({"player_id": ID, "day": DAY, "bought": 5, "purchases": [first, second]});
    assert_eq!(answer(&indexer, &file, "shop", &format!("day={DAY}")), expected);
    assert_eq!(answer(&indexer, &file, "shop", ""), expected, "today's by default");
    assert_eq!(answer(&indexer, &file, "shop", "day=10")["purchases"], json!([]));
    let held = json!([{"plan": 7, "count": 1}, {"plan": 16, "count": 1}]);
    assert_eq!(answer(&indexer, &file, "estate", "")["inventory"], held);
    // The second purchase replaced by an empty block.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(answer(&indexer, &file, "shop", "")["bought"], 1);
    assert_eq!(
        answer(&indexer, &file, "estate", "")["inventory"],
        json!([{"plan": 7, "count": 1}])
    );
}

#[tokio::test]
async fn the_stores_checks_halt() {
    let cases = [
        ("day", vec![bought(DAY + 1, 0, 7, 10, 90)], "day 12, the block's is 11"),
        (
            "unpaid",
            vec![vec![tile(0xa1, &[DAY, 0, 7, 10])]],
            "no CobblesSpent 'SHOP_TILE' of 10 before it",
        ),
        (
            "again",
            vec![bought(DAY, 0, 7, 10, 90), bought(DAY, 0, 7, 10, 80)],
            "slot 0 of day 11 is bought already",
        ),
        // One spend for two purchases in a transaction: a spend pays for one event.
        (
            "reused",
            vec![{
                let mut both = bought(DAY, 0, 7, 10, 90);
                both.push(tile(0xa1, &[DAY, 1, 10, 10]));
                both
            }],
            "no CobblesSpent 'SHOP_TILE' of 10 before it",
        ),
        // Another player's purchase of the same offer: the offers are everyone's.
        (
            "offer",
            vec![bought(DAY, 0, 7, 10, 90), vec![tile(0xb2, &[DAY, 0, 13, 10])]],
            "plan 13, slot 0 offers 7",
        ),
    ];
    for (name, blocks, why) in cases {
        let (indexer, _, _file) = followed(name, blocks).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(why), "{name}: {}", indexer.reason);
    }
}

#[tokio::test]
async fn each_purchase_of_a_transaction_has_its_spend() {
    let both = [bought(DAY, 0, 7, 10, 90), bought(DAY, 1, 10, 10, 80)].concat();
    let (indexer, _, file) = followed("paired", vec![both]).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(answer(&indexer, &file, "shop", "")["bought"], 3);
}

#[test]
fn the_decoder_bounds_the_fields() {
    let refused = |data: &[u64]| {
        let keys = vec![paved_chain::selector("TileBought"), "0xa1".into()];
        let data: Vec<String> = data.iter().map(|d| format!("{d:#x}")).collect();
        let checked = paved_indexer::decode::check(Indexed::TileBought, &keys, &data);
        checked.err().map_or(String::new(), |e| e.0)
    };
    assert_eq!(refused(&[DAY, 2, 1, 50]), "");
    assert!(refused(&[DAY, 3, 1, 50]).contains("slot 3"));
    assert!(refused(&[DAY, 0, 1, 10]).contains("plan 1 at 10, the rules give Some(50)"));
    assert!(refused(&[DAY, 0, 20, 10]).contains("plan 20 at 10, the rules give None"));
}
