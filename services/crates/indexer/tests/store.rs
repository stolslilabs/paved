//! The store and the loop over a database file (#1225): a restart goes on from the tip, `rebuild` gives the database of
//! a first run, a halt happens again after a restart, and a database of another schema or deployment is refused.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::path::PathBuf;
use std::time::Duration;

use paved_chain::Source;
use paved_chain::deployment::Addresses;
use paved_chain::fake::{self, FakeNode, event};
use paved_chain::reader::Chain;
use paved_chain::rpc::HttpRpc;
use paved_chain::throttle::{Options as ThrottleOptions, Throttle};
use paved_indexer::follow::{Depth, Indexer, Options, Status};
use paved_indexer::store::{Applied, Config, Error, SCHEMA_VERSION, Store};

fn addresses() -> Addresses {
    Addresses {
        challenge: fake::CHALLENGE.into(),
        account: fake::ACCOUNT.into(),
        missions: fake::MISSIONS.into(),
        economy: fake::ECONOMY.into(),
        collection: Some(fake::COLLECTION.into()),
        arena: None,
        vault: None,
        avatar: None,
        guild: None,
        matchmaker: None,
        village: None,
        trial: None,
        tournament: None,
        voyage: None,
        masterpiece: None,
        colossus: None,
        key_history: false,
    }
}

fn config() -> Config {
    Config {
        addresses: addresses(),
        from: 1,
        chain_id: fake::CHAIN_ID.into(),
    }
}

fn chain(node: &FakeNode) -> Chain {
    let rpc = HttpRpc::new(node.url(), Duration::from_secs(5)).unwrap();
    let options = ThrottleOptions {
        base_wait: Duration::from_millis(1),
        max_wait: Duration::from_millis(5),
        ..ThrottleOptions::new(8)
    };
    Chain::new(rpc, &addresses(), Throttle::new(options))
}

fn options() -> Options {
    Options {
        depth: Depth::Blocks(1000),
        recheck_every: Duration::ZERO,
        ..Options::default()
    }
}

/// A database file of its own, under the temporary folder, removed with its WAL files when dropped.
struct File(PathBuf);

impl File {
    fn new(name: &str) -> File {
        let path = std::env::temp_dir().join(format!("paved-indexer-{}-{name}.sqlite", std::process::id()));
        let file = File(path);
        file.remove();
        file
    }

    fn remove(&self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0.display()));
        }
    }
}

impl Drop for File {
    fn drop(&mut self) {
        self.remove();
    }
}

fn spawned(game: u64, day_seconds_later: u64) -> fake::FakeEvent {
    event(
        Source::Challenge,
        "GameSpawned",
        &[game, 0xa1],
        &[1, 11, 1_000_000 + day_seconds_later, 0],
    )
}

/// A chain over three days, with events in a few blocks.
async fn played() -> FakeNode {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.interval = 40_000;
        n.mine(vec![vec![spawned(1, 0)]]);
        n.mine_empty(2);
        n.mine(vec![vec![spawned(2, 5)], vec![spawned(3, 9)]]);
        n.mine_empty(3);
    });
    node
}

fn indexer(node: &FakeNode, file: &File, rebuild: bool) -> Indexer {
    let store = Store::open(&file.0, rebuild).unwrap();
    Indexer::new(chain(node), store, &config(), options()).unwrap()
}

#[tokio::test]
async fn a_restart_goes_on_and_a_rebuild_gives_the_first_runs_database() {
    let node = played().await;
    let file = File::new("restart");
    let mut first = indexer(&node, &file, false);
    first.settle().await.unwrap();
    assert_eq!(first.status, Status::Ok);
    let whole = first.store().dump().unwrap();
    drop(first);

    // Stopped halfway: the restart applies only what came since.
    node.with(|n| n.mine(vec![vec![spawned(4, 1)]]));
    let mut again = indexer(&node, &file, false);
    again.settle().await.unwrap();
    assert_eq!(again.served.as_ref().map(|b| b.number), Some(node.with(|n| n.tip())));
    assert_eq!(again.blocks_applied, 1);
    let after = again.store().dump().unwrap();
    assert_ne!(after, whole);
    drop(again);

    let mut rebuilt = indexer(&node, &file, true);
    assert!(
        rebuilt.store().tip().unwrap().is_none(),
        "rebuild starts from an empty database"
    );
    rebuilt.settle().await.unwrap();
    assert_eq!(rebuilt.store().dump().unwrap(), after);
}

#[tokio::test]
async fn a_halt_happens_again_after_a_restart() {
    let node = played().await;
    node.with(|n| n.mine(vec![vec![event(Source::Challenge, "NotAnEvent", &[1], &[])]]));
    let file = File::new("halt");
    let mut first = indexer(&node, &file, false);
    first.settle().await.unwrap();
    assert_eq!(first.status, Status::Halted);
    assert!(first.reason.contains("unknown event of challenge"), "{}", first.reason);
    let held = first.store().dump().unwrap();
    drop(first);

    let mut again = indexer(&node, &file, false);
    again.settle().await.unwrap();
    assert_eq!(again.status, Status::Halted);
    assert_eq!(again.store().dump().unwrap(), held, "a halted block is never applied");
}

#[tokio::test]
async fn a_block_applied_twice_changes_nothing_and_another_at_its_height_halts() {
    let node = played().await;
    let file = File::new("twice");
    let mut indexer = indexer(&node, &file, false);
    indexer.settle().await.unwrap();
    let before = indexer.store().dump().unwrap();
    let block = indexer.store().block(4).unwrap().unwrap();
    let raws = indexer.chain().events(&block).await.unwrap();
    assert_eq!(raws.len(), 2);
    let events: Vec<Applied> = raws
        .into_iter()
        .map(|raw| {
            let event = paved_chain::events::route(raw.source, raw.keys.first().map(String::as_str))
                .unwrap()
                .unwrap();
            Applied { raw, event }
        })
        .collect();
    let mut store = Store::open(&file.0, false).unwrap();
    store.apply(&block, &events).unwrap();
    assert_eq!(store.dump().unwrap(), before);

    let other = paved_chain::reader::Header {
        commitments: "0xdead".into(),
        ..block
    };
    match store.apply(&other, &[]) {
        Err(Error::Halt(reason)) => assert_eq!(reason, "block 4 is already stored with another hash"),
        other => panic!("expected a halt, got {other:?}"),
    }
    assert_eq!(store.dump().unwrap(), before, "a halt leaves the tables as they were");
}

#[test]
fn another_schema_or_deployment_is_refused() {
    let file = File::new("refused");
    let mut store = Store::open(&file.0, false).unwrap();
    store.configure(&config()).unwrap();
    assert_eq!(store.meta("schema").unwrap().as_deref(), Some(SCHEMA_VERSION));
    assert_eq!(store.meta("from_block").unwrap().as_deref(), Some("1"));
    store.configure(&config()).unwrap();

    let mut moved = config();
    moved.from = 2;
    assert!(matches!(store.configure(&moved), Err(Error::Config(_))));
    let mut redeployed = config();
    redeployed.addresses.vault = Some(fake::VAULT.into());
    assert!(matches!(store.configure(&redeployed), Err(Error::Config(_))));
    drop(store);

    // The TypeScript indexer's schema (22) is refused, and the reverse holds there (it refuses the `r` series).
    rusqlite::Connection::open(&file.0)
        .unwrap()
        .execute("UPDATE meta SET value = '22' WHERE key = 'schema'", [])
        .unwrap();
    assert!(matches!(Store::open(&file.0, false), Err(Error::Schema(_))));
    let mut rebuilt = Store::open(&file.0, true).unwrap();
    rebuilt.configure(&moved).unwrap();
    assert_eq!(rebuilt.meta("schema").unwrap().as_deref(), Some(SCHEMA_VERSION));
}

/// A halt is kept in the database: a restart stays halted even when the node has since replaced the block it halted
/// on, until a rebuild.
#[tokio::test]
async fn a_halt_survives_a_restart_on_a_changed_chain_until_a_rebuild() {
    let node = played().await;
    node.with(|n| n.mine(vec![vec![event(Source::Challenge, "NotAnEvent", &[1], &[])]]));
    let file = File::new("kept-halt");
    let mut first = indexer(&node, &file, false);
    first.settle().await.unwrap();
    assert_eq!(first.status, Status::Halted);
    let reason = first.reason.clone();
    drop(first);

    node.with(|n| n.reorg(1, vec![vec![]], false));
    let mut again = indexer(&node, &file, false);
    assert_eq!(again.status, Status::Halted, "halted from the start");
    assert_eq!(again.reason, reason);
    again.settle().await.unwrap();
    assert_eq!(again.status, Status::Halted);
    assert_eq!(again.blocks_applied, 0);
    drop(again);

    let mut rebuilt = indexer(&node, &file, true);
    assert_eq!(rebuilt.status, Status::Loading);
    rebuilt.settle().await.unwrap();
    assert_eq!(rebuilt.status, Status::Ok);
    assert_eq!(rebuilt.served.as_ref().map(|b| b.number), Some(node.with(|n| n.tip())));
}

/// A known event whose payload is not its members' halts before anything of its block is stored.
#[tokio::test]
async fn a_malformed_known_event_halts() {
    let node = FakeNode::start(1).await;
    node.with(|n| n.mine(vec![vec![event(Source::Challenge, "GameSpawned", &[], &[])]]));
    let file = File::new("malformed");
    let mut indexer = indexer(&node, &file, false);
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Halted);
    assert!(
        indexer.reason.contains("GameSpawned: game_id is missing"),
        "{}",
        indexer.reason
    );
    assert!(indexer.served.is_none());
    assert!(indexer.store().tip().unwrap().is_none());
    assert_eq!(indexer.store().dump().unwrap()["events"], serde_json::json!([]));
}

/// A known event whose fields break a rule beyond their types (a task id 0, as `events.ts` refuses it) halts the same.
#[tokio::test]
async fn a_task_id_0_halts() {
    let node = FakeNode::start(1).await;
    node.with(|n| n.mine(vec![vec![event(Source::Missions, "QuestProgressed", &[0xa1, 0], &[1])]]));
    let file = File::new("task-0");
    let mut indexer = indexer(&node, &file, false);
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Halted);
    assert!(
        indexer.reason.contains("QuestProgressed: task id 0"),
        "{}",
        indexer.reason
    );
    assert_eq!(indexer.store().dump().unwrap()["events"], serde_json::json!([]));
}
