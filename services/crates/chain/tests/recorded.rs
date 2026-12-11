//! Real answers of a node (`fixtures/devnet-0.10.0.json`, recorded from starknet-devnet 0.10.0), served through the
//! fake node's socket: the reader reads a node's JSON, not the shapes of memory. The fake node's own answers are checked
//! against them too: every field it writes is one the real node writes, of the same JSON type.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::time::Duration;

use paved_chain::deployment::Addresses;
use paved_chain::fake::{FakeNode, Node, event};
use paved_chain::reader::{Chain, Header};
use paved_chain::rpc::HttpRpc;
use paved_chain::throttle::{Options, Throttle};
use paved_chain::{Source, selector};
use serde_json::{Value, json};

/// The STRK fee token of devnet, whose events the recording holds (its `Transfer`s of three mints).
const STRK: &str = "0x4718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d";

fn recorded() -> Value {
    serde_json::from_str(include_str!("fixtures/devnet-0.10.0.json")).unwrap()
}

/// The recorded answer to a request, as the fake node's answer (result, or error).
fn replay(recording: &Value, method: &str, params: &Value) -> Result<Value, (i64, String)> {
    let filter = &params["filter"];
    let name = match method {
        "starknet_getBlockWithTxHashes" => match &params["block_id"] {
            Value::String(tag) => format!("{method} {tag}"),
            id => format!("{method} block_number {}", id["block_number"]),
        },
        "starknet_getEvents" if filter["address"] != STRK => return Ok(json!({ "events": [] })),
        "starknet_getEvents" if filter["from_block"].get("block_hash").is_some() => {
            format!("{method} block_hash of block 1, chunk_size {}", filter["chunk_size"])
        }
        "starknet_getEvents" => match filter["continuation_token"].as_str() {
            Some(token) => format!("{method} blocks 1 to 3, chunk_size 2, continuation_token {token}"),
            None => format!("{method} blocks 1 to 3, chunk_size {}", filter["chunk_size"]),
        },
        _ => method.to_string(),
    };
    let answer = &recording[name.as_str()];
    assert!(!answer.is_null(), "no recorded answer for {name}");
    match answer.get("error") {
        Some(error) => Err((
            error["code"].as_i64().unwrap(),
            error["message"].as_str().unwrap().into(),
        )),
        None => Ok(answer["result"].clone()),
    }
}

async fn replaying() -> (FakeNode, Chain) {
    let node = FakeNode::start(1).await;
    let recording = recorded();
    node.with(|n| n.tamper = Some(Box::new(move |method, params, _| replay(&recording, method, params))));
    let addresses = Addresses {
        challenge: STRK.into(),
        account: "0x2".into(),
        missions: "0x3".into(),
        economy: "0x4".into(),
        collection: None,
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
    };
    let rpc = HttpRpc::new(node.url(), Duration::from_secs(5)).unwrap();
    let chain = Chain::new(rpc, &addresses, Throttle::new(Options::new(8)));
    (node, chain)
}

#[tokio::test]
async fn the_reader_reads_a_real_node_answers() {
    let (_node, chain) = replaying().await;
    chain.check_chain_id("0x534e5f5345504f4c4941").await.unwrap();
    assert_eq!(
        chain.tip().await.unwrap(),
        (
            3,
            "0x272c0c44bdf9438b02fe329e539cad4001c7d946bdcf4f240463e0753ddbc5c".into()
        )
    );
    let block = chain.header(1).await.unwrap().unwrap();
    assert_eq!(
        block,
        Header {
            number: 1,
            hash: "0x1071880ec66c2e537184a8fa9304574a578007bf1e4afc4939ef9b05f855b88".into(),
            parent: "0x4a10c2fd222f725e3db93d83feb166cc5385e1ffca6a231d0efbec699038f30".into(),
            commitments: [
                "0x73ea56160c5f6042fa7192b485a7c76fd3479cc25e5a80155ffef84675a54d5",
                "0x245fdf8ee132da0ba7d4caf54e14759cf9aae280e67328cd43ca123b4489d04",
                "0x6f0e6f5de48a44f404b03859d5b0e3306eefea5067c57b298a257a12fc93265",
                "0x30d1e345ae666c19eb21dbd7f5be76ff407c124cbb43d454f3813d1635796d",
            ]
            .join(","),
            timestamp: 1_796_291_733,
        }
    );
    assert_eq!(chain.header(99).await.unwrap(), None);
    assert_eq!(chain.l1_accepted().await.unwrap(), None);
    let pre_confirmed = &recorded()["starknet_getBlockWithTxHashes pre_confirmed"]["result"];
    assert_eq!(Chain::header_of(pre_confirmed, 4).unwrap(), None);

    let events = chain.events(&block).await.unwrap();
    assert_eq!(events.len(), 2);
    assert!(
        events
            .iter()
            .all(|e| e.source == Source::Challenge && e.block == 1 && e.block_hash == block.hash)
    );
    // The selector of the recorded `Transfer` is the one `selector` computes.
    assert_eq!(events[0].keys[0], selector("Transfer"));
    assert_eq!(events[0].data, ["0x5", "0x0"]);

    // A range read through two continuation tokens: the three mints' six events, in chain order.
    chain.set_range_chunk_size(2);
    let ranged = chain.range_events(1, 3).await.unwrap();
    let order: Vec<_> = ranged
        .iter()
        .map(|e| (e.block, e.transaction_index, e.event_index))
        .collect();
    assert_eq!(
        order,
        [(1, 0, 0), (1, 0, 1), (2, 0, 0), (2, 0, 1), (3, 0, 0), (3, 0, 1)]
    );
    assert_eq!(ranged[..2], events[..]);
}

/// Every field of `fake` is in `real`, of the same JSON type (recursively for objects, by the first item for lists).
fn same_shape(fake: &Value, real: &Value, path: &str) {
    match (fake, real) {
        (Value::Object(fake), Value::Object(real)) => {
            for (key, value) in fake {
                let Some(other) = real.get(key) else {
                    panic!("{path}.{key}: not in the node's answer")
                };
                same_shape(value, other, &format!("{path}.{key}"));
            }
        }
        (Value::Array(fake), Value::Array(real)) => {
            if let (Some(fake), Some(real)) = (fake.first(), real.first()) {
                same_shape(fake, real, &format!("{path}[0]"));
            }
        }
        (Value::Number(a), Value::Number(b)) => assert_eq!(a.is_u64(), b.is_u64(), "{path}"),
        (fake, real) => assert_eq!(std::mem::discriminant(fake), std::mem::discriminant(real), "{path}"),
    }
}

#[tokio::test]
async fn the_fake_node_answers_in_a_real_node_shapes() {
    let node = FakeNode::start(1).await;
    node.with(|n: &mut Node| n.mine(vec![vec![event(Source::Challenge, "Transfer", &[0, 1], &[5, 0])]; 2]));
    let rpc = HttpRpc::new(node.url(), Duration::from_secs(5)).unwrap();
    let recording = recorded();
    let real = |name: &str| recording[name]["result"].clone();
    let fake = |method: &'static str, params: Value| {
        let rpc = &rpc;
        async move { rpc.call(method, params).await.unwrap() }
    };
    same_shape(
        &fake("starknet_chainId", json!([])).await,
        &real("starknet_chainId"),
        "chainId",
    );
    same_shape(
        &fake("starknet_blockHashAndNumber", json!([])).await,
        &real("starknet_blockHashAndNumber"),
        "tip",
    );
    let block = fake(
        "starknet_getBlockWithTxHashes",
        json!({ "block_id": { "block_number": 1 } }),
    )
    .await;
    same_shape(&block, &real("starknet_getBlockWithTxHashes block_number 1"), "block");
    let filter = json!({ "from_block": { "block_number": 1 }, "to_block": { "block_number": 1 }, "address": "0x1111", "chunk_size": 1 });
    let page = fake("starknet_getEvents", json!({ "filter": filter })).await;
    same_shape(&page, &real("starknet_getEvents blocks 1 to 3, chunk_size 2"), "page");
    assert_eq!(page["continuation_token"], "1");
}
