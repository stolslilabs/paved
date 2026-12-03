//! The differential test of the two indexers (#1225): each scenario of `tests/differential/` is a scripted chain,
//! replayed here through this indexer and the fake node of #1223; the status, the served block and the dump of the
//! tables this crate fills must equal the scenario's `.dump.json`, which `@paved/indexer` writes and checks against
//! itself (`packages/indexer/src/differential.test.ts`). The scenarios' format is that file's `Scenario`.
//!
//! `PORTED` grows with each family of tables; the dump's other tables are compared once their family is ported.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::path::{Path, PathBuf};
use std::time::Duration;

use paved_chain::Source;
use paved_chain::deployment::Addresses;
use paved_chain::fake::{self, FakeEvent, FakeNode, Transaction};
use paved_chain::reader::Chain;
use paved_chain::rpc::HttpRpc;
use paved_chain::selector;
use paved_chain::throttle::{Options as ThrottleOptions, Throttle};
use paved_indexer::follow::{Depth, Indexer, Options};
use paved_indexer::store::{Config, Store, TABLES};
use serde_json::Value;

/// The tables this crate fills: the block log.
const PORTED: &[&str] = &["blocks", "events", "day_closes"];

fn dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/differential")
}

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
    }
}

/// `testing/setup.ts`'s CONFIG: the fake node's contracts, from block 1.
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

fn source(name: &str) -> Source {
    Source::ALL
        .into_iter()
        .find(|source| source.name() == name)
        .unwrap_or_else(|| panic!("no source {name}"))
}

fn text(value: &Value) -> String {
    value.as_str().unwrap().to_owned()
}

/// A block of a scenario: its transactions, each a list of events `{source, name, keys, data}`.
fn transactions(block: &Value) -> Vec<Transaction> {
    let event = |event: &Value| FakeEvent {
        source: source(event["source"].as_str().unwrap()),
        keys: std::iter::once(selector(event["name"].as_str().unwrap()))
            .chain(event["keys"].as_array().unwrap().iter().map(text))
            .collect(),
        data: event["data"].as_array().unwrap().iter().map(text).collect(),
    };
    let list = |value: &Value| value.as_array().unwrap().iter().map(event).collect();
    block.as_array().unwrap().iter().map(list).collect()
}

fn options(scenario: &Value) -> Options {
    let options = &scenario["options"];
    let number = |key: &str, default: u64| options[key].as_u64().unwrap_or(default);
    Options {
        depth: match &options["depth"] {
            Value::String(l1) if l1 == "l1" => Depth::L1,
            depth => Depth::Blocks(depth.as_u64().unwrap()),
        },
        range: number("range", 0),
        concurrency: number("concurrency", 1),
        batch: number("batch", 100),
        recheck_depth: number("recheck", 10),
        // Every step checks the window again: no clock in the outcome.
        recheck_every: Duration::ZERO,
    }
}

async fn replay(scenario: &Value) -> Value {
    let node = FakeNode::start(1).await;
    let store = Store::open(":memory:", false).unwrap();
    let mut indexer = Indexer::new(chain(&node), store, &config(), options(scenario)).unwrap();
    for step in scenario["steps"].as_array().unwrap() {
        let (kind, value) = step.as_object().unwrap().iter().next().unwrap();
        match kind.as_str() {
            "mine" => node.with(|n| {
                for block in value.as_array().unwrap() {
                    n.mine(transactions(block));
                }
            }),
            "empty" => node.with(|n| n.mine_empty(value.as_u64().unwrap() as usize)),
            "interval" => node.with(|n| n.interval = value.as_u64().unwrap()),
            "l1" => node.with(|n| n.l1_accepted = value.as_u64()),
            "reorg" => node.with(|n| {
                let blocks = value["blocks"].as_array().unwrap().iter().map(transactions).collect();
                let same_hash = value["same_hash"].as_bool().unwrap_or(false);
                n.reorg(value["depth"].as_u64().unwrap() as usize, blocks, same_hash);
            }),
            "settle" => indexer.settle().await.unwrap(),
            other => panic!("no step {other}"),
        }
    }
    let status = indexer.status.name();
    let served = indexer.served.as_ref().map(|served| served.number);
    serde_json::json!({ "status": status, "served": served, "tables": indexer.store().dump().unwrap() })
}

fn scenarios() -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir())
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            let name = path.file_name().unwrap().to_str().unwrap();
            name.ends_with(".json") && !name.ends_with(".dump.json")
        })
        .collect();
    files.sort();
    files
}

#[tokio::test]
async fn every_scenario_gives_the_typescript_indexers_tables() {
    let files = scenarios();
    assert!(!files.is_empty(), "no scenario in {}", dir().display());
    for file in files {
        let scenario: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        let expected: Value =
            serde_json::from_str(&std::fs::read_to_string(file.with_extension("dump.json")).unwrap()).unwrap();
        let outcome = replay(&scenario).await;
        let name = file.file_name().unwrap().to_string_lossy();
        assert_eq!(outcome["status"], expected["status"], "{name}: the status");
        assert_eq!(outcome["served"], expected["served"], "{name}: the served block");
        // Every table of the TypeScript dump is one of this store's, and the reverse.
        let mut theirs: Vec<&String> = expected["tables"].as_object().unwrap().keys().collect();
        let mut ours: Vec<&str> = TABLES.iter().map(|(table, _)| *table).collect();
        theirs.sort();
        ours.sort_unstable();
        assert_eq!(theirs, ours, "{name}: the tables");
        for table in PORTED {
            assert_eq!(
                outcome["tables"][table], expected["tables"][table],
                "{name}: the table {table}"
            );
        }
    }
}

/// The schema is the TypeScript store's, table for table and column for column (comments and spaces aside).
#[test]
fn the_schema_is_the_typescript_stores() {
    let normal = |sql: &str| -> String {
        sql.lines()
            .map(|line| line.split("--").next().unwrap_or_default())
            .collect::<Vec<_>>()
            .join(" ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    };
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let typescript = std::fs::read_to_string(root.join("packages/indexer/src/store.ts")).unwrap();
    let start = typescript.find("const SCHEMA = `").unwrap() + "const SCHEMA = `".len();
    let end = start + typescript[start..].find('`').unwrap();
    let rust = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("src/schema.sql")).unwrap();
    assert_eq!(normal(&rust), normal(&typescript[start..end]));
}
