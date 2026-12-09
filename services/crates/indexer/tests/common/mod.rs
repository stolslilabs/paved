//! The scripted chains of `tests/differential/` (#1225), replayed through this indexer and the fake node of #1223: the
//! differential test compares the tables they leave, the API's golden test (#1226) what the server answers. The
//! scenarios' format is `packages/indexer/src/testing/scenario.ts`'s `Scenario`.

#![allow(clippy::expect_used, clippy::unwrap_used, dead_code)]

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use paved_chain::Source;
use paved_chain::deployment::Addresses;
use paved_chain::fake::{self, FakeEvent, FakeNode, Transaction};
use paved_chain::reader::Chain;
use paved_chain::rpc::HttpRpc;
use paved_chain::selector;
use paved_chain::throttle::{Options as ThrottleOptions, Throttle};
use paved_indexer::follow::{Depth, Indexer, Options, StepError};
use paved_indexer::store::{Config, Store};
use serde_json::Value;

/// The fake node's contracts: the five (Account and Missions one Setup with `options.setup`, no Collection with
/// `options.collection` false), and the optional ones a scenario names (`options.contracts`).
fn addresses(scenario: &Value) -> Addresses {
    let named = |name: &str, address: &str| {
        scenario["options"]["contracts"]
            .as_array()
            .is_some_and(|names| names.iter().any(|n| n == name))
            .then(|| address.into())
    };
    let setup = scenario["options"]["setup"].as_bool().unwrap_or(false);
    let (account, missions) = if setup {
        (fake::SETUP, fake::SETUP)
    } else {
        (fake::ACCOUNT, fake::MISSIONS)
    };
    let collection = scenario["options"]["collection"].as_bool().unwrap_or(true);
    Addresses {
        challenge: fake::CHALLENGE.into(),
        account: account.into(),
        missions: missions.into(),
        economy: fake::ECONOMY.into(),
        collection: collection.then(|| fake::COLLECTION.into()),
        arena: named("arena", fake::ARENA),
        vault: named("vault", fake::VAULT),
        avatar: named("avatar", fake::AVATAR),
        guild: named("guild", fake::GUILD),
        matchmaker: named("matchmaker", fake::MATCHMAKER),
        village: named("village", fake::VILLAGE),
        trial: named("trial", fake::TRIAL),
        tournament: named("tournament", fake::TOURNAMENT),
        voyage: named("voyage", fake::VOYAGE),
        masterpiece: named("masterpiece", fake::MASTERPIECE),
        colossus: named("colossus", fake::COLOSSUS),
        key_history: scenario["options"]["contracts"]
            .as_array()
            .is_some_and(|n| n.iter().any(|n| n == "accounts")),
    }
}

/// `testing/setup.ts`'s CONFIG: the fake node's contracts, from block 1 (with the scenario's optional ones).
pub fn config(scenario: &Value) -> Config {
    Config {
        addresses: addresses(scenario),
        from: scenario["options"]["from"].as_u64().unwrap_or(1),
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

/// A block of a scenario: its transactions, each a list of events `{source, name, keys, data}` (or, recorded from a test,
/// a raw `selector` in place of the name, null for none).
fn transactions(block: &Value) -> Vec<Transaction> {
    let event = |event: &Value| FakeEvent {
        source: source(event["source"].as_str().unwrap()),
        keys: match event["name"].as_str() {
            Some(name) => Some(selector(name)),
            None => event["selector"].as_str().map(str::to_owned),
        }
        .into_iter()
        .chain(event["keys"].as_array().unwrap().iter().map(text))
        .collect(),
        data: event["data"].as_array().unwrap().iter().map(text).collect(),
        account: event["account"].as_str().map(str::to_owned),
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

/// A change of the chain, applied to the node.
fn apply(n: &mut fake::Node, kind: &str, value: &Value) {
    match kind {
        "mine" => {
            for block in value.as_array().unwrap() {
                n.mine(transactions(block));
            }
        }
        "empty" => n.mine_empty(value.as_u64().unwrap() as usize),
        "interval" => n.interval = value.as_u64().unwrap(),
        "l1" => n.l1_accepted = value.as_u64(),
        "time" => n.time = value.as_u64().unwrap(),
        "max_chunk" => n.max_chunk = value.as_u64().unwrap(),
        "max_span" => n.max_span = value.as_u64(),
        "reorg" => {
            let blocks = value["blocks"].as_array().unwrap().iter().map(transactions).collect();
            let same_hash = value["same_hash"].as_bool().unwrap_or(false);
            n.reorg(value["depth"].as_u64().unwrap() as usize, blocks, same_hash);
        }
        other => panic!("no step {other}"),
    }
}

fn apply_all(n: &mut fake::Node, steps: &Value) {
    for step in steps.as_array().unwrap() {
        let (kind, value) = step.as_object().unwrap().iter().next().unwrap();
        apply(n, kind, value);
    }
}

/// The changes an `on_call` names, waiting for their call in the current read.
type Queue = Arc<Mutex<VecDeque<Value>>>;

/// The indexer after the scenario's steps, its store at `db` (`:memory:` for one in memory), and its node.
pub async fn replay(scenario: &Value, db: &str) -> (Indexer, FakeNode) {
    let (indexer, node, _) = replay_counted(scenario, db).await;
    (indexer, node)
}

/// `replay`, with the count of the changes an `on_call` named that the indexer's reads did not reach (made after the
/// read instead). An `on_call` waits for the next read (`settle` or `step`): its steps are made at the `nth` call of its
/// method, counted from the read's start or from the change before it (`scenario.ts`'s replay does the same).
pub async fn replay_counted(scenario: &Value, db: &str) -> (Indexer, FakeNode, usize) {
    let node = FakeNode::start(scenario["options"]["start"].as_u64().unwrap_or(1) as usize).await;
    let store = Store::open(db, false).unwrap();
    let mut indexer = Indexer::new(chain(&node, scenario), store, &config(scenario), options(scenario)).unwrap();
    let mut pending: VecDeque<Value> = VecDeque::new();
    let mut late = 0;
    for step in scenario["steps"].as_array().unwrap() {
        let (kind, value) = step.as_object().unwrap().iter().next().unwrap();
        match kind.as_str() {
            "on_call" => pending.push_back(value.clone()),
            "settle" | "step" => {
                let queue: Queue = Arc::new(Mutex::new(std::mem::take(&mut pending)));
                let hook = Arc::clone(&queue);
                let mut calls: HashMap<String, u64> = HashMap::new();
                node.with(|n| {
                    n.before_call = Some(Box::new(move |n, method, _params| {
                        let nth = calls.entry(method.to_owned()).or_insert(0);
                        *nth += 1;
                        let mut queue = hook.lock().unwrap();
                        let due = queue
                            .front()
                            .is_some_and(|next| next["method"] == method && next["nth"].as_u64() == Some(*nth));
                        if due {
                            let next = queue.pop_front().unwrap();
                            calls.clear();
                            apply_all(n, &next["steps"]);
                        }
                    }));
                });
                if kind == "settle" {
                    indexer.settle().await.unwrap();
                } else if let Err(StepError::Halt(reason)) = indexer.step().await {
                    // One step, as a test's own loop makes it: another failure is the test's to retry.
                    indexer.halt(&reason);
                }
                node.with(|n| n.before_call = None);
                let left: Vec<Value> = queue.lock().unwrap().drain(..).collect();
                late += left.len();
                node.with(|n| left.iter().for_each(|change| apply_all(n, &change["steps"])));
            }
            _ => node.with(|n| apply(n, kind, value)),
        }
    }
    late += pending.len();
    node.with(|n| pending.iter().for_each(|change| apply_all(n, &change["steps"])));
    (indexer, node, late)
}
