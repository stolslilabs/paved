//! The scripted chains of `tests/differential/` (#1225), replayed through this indexer and the fake node of #1223: the
//! differential test compares the tables they leave, the API's golden test (#1226) what the server answers. The
//! scenarios' format is `packages/indexer/src/testing/scenario.ts`'s `Scenario`.

#![allow(clippy::expect_used, clippy::unwrap_used, dead_code)]

use std::time::Duration;

use paved_chain::Source;
use paved_chain::deployment::Addresses;
use paved_chain::fake::{self, FakeEvent, FakeNode, Transaction};
use paved_chain::reader::Chain;
use paved_chain::rpc::HttpRpc;
use paved_chain::selector;
use paved_chain::throttle::{Options as ThrottleOptions, Throttle};
use paved_indexer::follow::{Depth, Indexer, Options};
use paved_indexer::store::{Config, Store};
use rusqlite::types::Value as SqlValue;
use serde_json::Value;
use std::path::Path;

/// The fake node's contracts: the five, and the optional ones a scenario names (`options.contracts`).
/// The tables this crate fills: the block log. It grows with each family of tables the store ports; the differential test
/// compares these, and the API's golden test takes the others from the TypeScript dump.
pub const PORTED: &[&str] = &["blocks", "events", "day_closes"];

fn addresses(scenario: &Value) -> Addresses {
    let named = |name: &str, address: &str| {
        scenario["options"]["contracts"]
            .as_array()
            .is_some_and(|names| names.iter().any(|n| n == name))
            .then(|| address.into())
    };
    Addresses {
        challenge: fake::CHALLENGE.into(),
        account: fake::ACCOUNT.into(),
        missions: fake::MISSIONS.into(),
        economy: fake::ECONOMY.into(),
        collection: Some(fake::COLLECTION.into()),
        arena: named("arena", fake::ARENA),
        vault: named("vault", fake::VAULT),
        avatar: named("avatar", fake::AVATAR),
    }
}

/// `testing/setup.ts`'s CONFIG: the fake node's contracts, from block 1 (with the scenario's optional ones).
pub fn config(scenario: &Value) -> Config {
    Config {
        addresses: addresses(scenario),
        from: 1,
        chain_id: fake::CHAIN_ID.into(),
    }
}

pub fn chain(node: &FakeNode, scenario: &Value) -> Chain {
    let rpc = HttpRpc::new(node.url(), Duration::from_secs(5)).unwrap();
    let options = ThrottleOptions {
        base_wait: Duration::from_millis(1),
        max_wait: Duration::from_millis(5),
        ..ThrottleOptions::new(8)
    };
    Chain::new(rpc, &addresses(scenario), Throttle::new(options))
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

pub fn options(scenario: &Value) -> Options {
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

/// The tables of a scenario's TypeScript dump (`<scenario>.dump.json`) that this store does not fill yet, written into the
/// database at `db` in place of its own: the read API is then asked about the same rows as the TypeScript one.
pub fn load_unported(scenario: &Path, db: &str) {
    let dump = scenario.with_extension("dump.json");
    let dump: Value = serde_json::from_str(&std::fs::read_to_string(&dump).unwrap()).unwrap();
    let db = rusqlite::Connection::open(db).unwrap();
    for (table, rows) in dump["tables"].as_object().unwrap() {
        if PORTED.contains(&table.as_str()) {
            continue;
        }
        db.execute(&format!("DELETE FROM {table}"), []).unwrap();
        for row in rows.as_array().unwrap() {
            let row = row.as_object().unwrap();
            let columns: Vec<&str> = row.keys().map(String::as_str).collect();
            let marks = vec!["?"; columns.len()].join(", ");
            let values = row.values().map(|value| match value {
                Value::Null => SqlValue::Null,
                Value::Number(n) => n
                    .as_i64()
                    .map_or_else(|| SqlValue::Real(n.as_f64().unwrap()), SqlValue::Integer),
                Value::String(s) => SqlValue::Text(s.clone()),
                other => panic!("{table}: a value {other}"),
            });
            let sql = format!("INSERT INTO {table} ({}) VALUES ({marks})", columns.join(", "));
            db.execute(&sql, rusqlite::params_from_iter(values)).unwrap();
        }
    }
}

/// The indexer after the scenario's steps, its store at `db` (`:memory:` for one in memory), and its node.
pub async fn replay(scenario: &Value, db: &str) -> (Indexer, FakeNode) {
    let node = FakeNode::start(1).await;
    let store = Store::open(db, false).unwrap();
    let mut indexer = Indexer::new(chain(&node, scenario), store, &config(scenario), options(scenario)).unwrap();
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
    (indexer, node)
}
