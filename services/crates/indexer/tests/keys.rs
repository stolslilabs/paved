//! The accounts' key history (#1230, part 3): OpenZeppelin's `OwnerAdded` and `OwnerRemoved` of any account, read with no
//! address through the fake node when the deployment asks for it, and `/v1/accounts/{address}/keys`, each answer its
//! generated wire type's; a rotation with its block, undone by a reorg; a stranger's event of the same name skipped.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::fake::{FakeNode, account_event, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::AccountKeysAnswer;
use serde_json::{Value, json};

const ALICE: u64 = 0xa1;
const BOB: u64 = 0xb0b;
const STRANGER: u64 = 0x5e;

fn id(value: u64) -> String {
    format!("0x{value:064x}")
}

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

async fn followed(node: &FakeNode, name: &str, contracts: &[&str]) -> (Indexer, File) {
    let path = std::env::temp_dir().join(format!("paved-keys-{}-{name}", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000, "contracts": contracts}});
    let store = Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(common::chain(node, &s), store, &common::config(&s), common::options(&s)).unwrap();
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    (indexer, file)
}

/// The answer of `path` at the served block, with its envelope, checked as an `AccountKeysAnswer` field for field (Err:
/// a refused path).
fn get(indexer: &Indexer, file: &File, path: &str) -> Result<Value, String> {
    let parts: Vec<&str> = path.split('/').collect();
    let read = paved_indexer::keys::route(&parts, "").map_err(|e| e.0)?.unwrap();
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let rows = read(&db, indexer.served.as_ref().unwrap(), None).map_err(|_| "failed".to_owned())?;
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(
        serde_json::from_str::<Value>(&rows)
            .unwrap()
            .as_object()
            .unwrap()
            .clone(),
    );
    let typed: AccountKeysAnswer = serde_json::from_value(whole.clone()).unwrap();
    assert_eq!(serde_json::to_value(typed).unwrap(), whole);
    Ok(whole)
}

/// An account's keys, `key added..removed` (the key as its last hex digits, `-` for none), then `| current`.
fn keys(indexer: &Indexer, file: &File, account: u64) -> String {
    let a = get(indexer, file, &format!("/v1/accounts/{}/keys", id(account))).unwrap();
    assert_eq!(a["account"], id(account));
    let short = |v: &Value| {
        v.as_str().map_or("-".into(), |k| {
            k.trim_start_matches("0x").trim_start_matches('0').to_owned()
        })
    };
    let mut out = Vec::new();
    for k in a["keys"].as_array().unwrap() {
        let removed = k["removed_block"].as_u64().map_or("-".into(), |b| b.to_string());
        out.push(format!("{} {}..{removed}", short(&k["key"]), k["added_block"]));
    }
    format!("{} | {}", out.join(", "), short(&a["current"]))
}

#[tokio::test]
async fn a_rotation_is_in_the_history_with_its_block_and_a_reorg_undoes_it() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        // Two deployments, and a contract that emits an `OwnerAdded` of another shape (a key and a datum).
        n.mine(vec![
            vec![account_event(ALICE, "OwnerAdded", &[0x11])],
            vec![account_event(BOB, "OwnerAdded", &[0x22])],
            vec![account_event(STRANGER, "OwnerAdded", &[0x33, 0x44])],
        ]);
        // Alice rotates: the old key removed, the new one added, in one transaction.
        n.mine(vec![vec![
            account_event(ALICE, "OwnerRemoved", &[0x11]),
            account_event(ALICE, "OwnerAdded", &[0x12]),
        ]]);
    });
    let (mut indexer, file) = followed(&node, "rotation", &["accounts"]).await;
    assert_eq!(keys(&indexer, &file, ALICE), "11 1..2, 12 2..- | 12");
    assert_eq!(keys(&indexer, &file, BOB), "22 1..- | 22");
    assert_eq!(keys(&indexer, &file, STRANGER), " | -");
    // A second rotation, back to the first key: a new range of it.
    node.with(|n| {
        n.mine(vec![vec![
            account_event(ALICE, "OwnerRemoved", &[0x12]),
            account_event(ALICE, "OwnerAdded", &[0x11]),
        ]])
    });
    indexer.settle().await.unwrap();
    assert_eq!(keys(&indexer, &file, ALICE), "11 1..2, 12 2..3, 11 3..- | 11");
    // A reorg drops both rotations' blocks: Alice's first key is hers again.
    node.with(|n| n.reorg(2, vec![vec![], vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(keys(&indexer, &file, ALICE), "11 1..- | 11");
    // Not a felt of 64 hex digits: refused.
    let refused = get(&indexer, &file, "/v1/accounts/0xa1/keys").unwrap_err();
    assert_eq!(refused, "address must be 0x and 64 hex digits, a felt");
}

#[tokio::test]
async fn an_account_deployed_before_the_game_keeps_its_first_key() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![account_event(ALICE, "OwnerAdded", &[0x11])]]);
        n.mine_empty(2);
    });
    // The game is deployed at block 3: the history is read from the chain's first block all the same.
    let path = std::env::temp_dir().join(format!("paved-keys-{}-before", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000, "contracts": ["accounts"], "from": 3}});
    let store = Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(
        common::chain(&node, &s),
        store,
        &common::config(&s),
        common::options(&s),
    )
    .unwrap();
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(keys(&indexer, &file, ALICE), "11 1..- | 11");
}

#[tokio::test]
async fn without_the_key_history_in_the_deployment_no_account_is_read() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        let xp = event(Source::Account, "XpGained", &[BOB], &[3, 100, 100, 2]);
        n.mine(vec![vec![account_event(ALICE, "OwnerAdded", &[0x11]), xp]]);
    });
    // Every filter names a contract.
    let unnamed = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let seen = unnamed.clone();
    node.with(|n| {
        n.before_call = Some(Box::new(move |_, method, params| {
            if method == "starknet_getEvents" && params["filter"]["address"].is_null() {
                seen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            }
        }))
    });
    let (indexer, file) = followed(&node, "off", &[]).await;
    assert_eq!(keys(&indexer, &file, ALICE), " | -");
    assert_eq!(unnamed.load(std::sync::atomic::Ordering::Relaxed), 0);
    assert!(node.with(|n| n.calls.iter().any(|c| c == "starknet_getEvents")));
}
