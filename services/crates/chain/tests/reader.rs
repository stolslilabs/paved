//! The reader against the fake node, over a local socket: `chain.test.ts`'s scenarios, ported one for one, and those of
//! `catchup.test.ts` that are the reader's alone (pages, page refusals, continuation tokens).

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::sync::{Arc, Mutex};
use std::time::Duration;

use paved_chain::deployment::Addresses;
use paved_chain::fake::{self, ACCOUNT, CHALLENGE, COLLECTION, ECONOMY, FakeNode, MISSIONS, SETUP, VAULT, event};
use paved_chain::reader::{CHUNK_SIZE, Chain, RawEvent};
use paved_chain::rpc::{HttpRpc, parse_rpc_url, redact};
use paved_chain::throttle::{Options, Throttle};
use paved_chain::{Error, Source, selector};
use serde_json::{Value, json};

fn addresses(vault: Option<&str>) -> Addresses {
    Addresses {
        challenge: CHALLENGE.into(),
        account: ACCOUNT.into(),
        missions: MISSIONS.into(),
        economy: ECONOMY.into(),
        collection: Some(COLLECTION.into()),
        arena: None,
        vault: vault.map(Into::into),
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

fn chain_with(node: &FakeNode, addresses: &Addresses) -> Chain {
    let rpc = HttpRpc::new(node.url(), Duration::from_secs(5)).unwrap();
    let options = Options {
        base_wait: Duration::from_millis(1),
        max_wait: Duration::from_millis(5),
        ..Options::new(8)
    };
    Chain::new(rpc, addresses, Throttle::new(options))
}

fn chain_of(node: &FakeNode) -> Chain {
    chain_with(node, &addresses(None))
}

fn spawned(id: u64) -> fake::FakeEvent {
    event(Source::Challenge, "GameSpawned", &[id, 0xa1], &[1, 100, 1_000_000, 5])
}

fn position(event: &RawEvent) -> (Source, u64, u64) {
    (event.source, event.transaction_index, event.event_index)
}

fn bad(outcome: Result<impl std::fmt::Debug, Error>) -> String {
    match outcome {
        Err(Error::BadAnswer(text)) => text,
        other => panic!("expected a BadAnswer, got {other:?}"),
    }
}

/// Rewrites every event of the node's `getEvents` pages.
fn tamper_events(node: &FakeNode, change: impl Fn(&mut serde_json::Map<String, Value>) + Send + 'static) {
    node.with(|n| {
        n.tamper = Some(Box::new(move |method, _params, answer| {
            let mut page = answer?;
            if method == "starknet_getEvents" {
                for event in page["events"].as_array_mut().into_iter().flatten() {
                    event.as_object_mut().into_iter().for_each(&change);
                }
            }
            Ok(page)
        }))
    });
}

#[test]
fn the_url_only_http_and_a_log_never_holds_any_part_of_it() {
    assert!(parse_rpc_url("https://rpc.example.com/key").is_some());
    assert!(parse_rpc_url("ws://x").is_none());
    assert!(parse_rpc_url("nope").is_none());
    let text = redact("https://secret-key.rpc.example.com/v1/secret");
    assert!(text.len() == 12 && text.starts_with("rpc ") && text[4..].bytes().all(|b| b.is_ascii_hexdigit()));
    assert!(!text.contains("secret"));
    let error = HttpRpc::new("ftp://secret-key@example.com/", Duration::from_secs(1)).unwrap_err();
    assert!(!error.contains("secret"));
    let rpc = HttpRpc::new("https://secret-key.rpc.example.com/v1/secret", Duration::from_secs(1)).unwrap();
    assert!(!format!("{rpc:?}").contains("secret"));
}

#[tokio::test]
async fn the_tip_the_headers_the_chain_id_and_the_l1_block() {
    let node = FakeNode::start(3).await;
    let chain = chain_of(&node);
    assert_eq!(chain.tip().await.unwrap().0, 2);
    let first = chain.header(0).await.unwrap().unwrap();
    assert_eq!(chain.header(1).await.unwrap().unwrap().parent, first.hash);
    assert_eq!(chain.header(9).await.unwrap(), None);
    assert_eq!(chain.chain_id().await.unwrap(), "0x534e5f5345504f4c4941");
    assert_eq!(chain.l1_accepted().await.unwrap(), None);
    node.with(|n| n.l1_accepted = Some(1));
    assert_eq!(chain.l1_accepted().await.unwrap(), Some(1));
}

#[tokio::test]
async fn a_node_of_another_chain_is_refused_before_any_read() {
    let node = FakeNode::start(2).await;
    node.with(|n| n.chain_id = "0x534e5f4d41494e".into());
    let chain = chain_of(&node);
    let refused = chain.check_chain_id("0x0534e5f5345504f4c4941").await;
    assert_eq!(
        refused,
        Err(Error::WrongChain {
            found: "0x534e5f4d41494e".into(),
            expected: "0x534e5f5345504f4c4941".into()
        })
    );
    assert_eq!(node.with(|n| n.calls.clone()), ["starknet_chainId"]);
    node.with(|n| n.chain_id = fake::CHAIN_ID.into());
    assert_eq!(chain.check_chain_id(fake::CHAIN_ID).await, Ok(()));
}

#[tokio::test]
async fn an_accepted_block_without_its_commitments_its_parent_or_its_time_is_a_bad_answer() {
    let node = FakeNode::start(2).await;
    let chain = chain_of(&node);
    let rewrite = |field: &'static str, value: Value| {
        node.with(|n| {
            n.tamper = Some(Box::new(move |method, _, answer| {
                let mut block = answer?;
                if method == "starknet_getBlockWithTxHashes" {
                    block[field] = value.clone();
                }
                Ok(block)
            }))
        })
    };
    for field in ["transaction_commitment", "parent_hash", "timestamp"] {
        rewrite(field, Value::Null);
        bad(chain.header(1).await);
    }
    rewrite("block_number", json!(7));
    assert_eq!(bad(chain.header(1).await), "the node answered block 7 for block 1");
    rewrite("status", json!("PRE_CONFIRMED"));
    assert_eq!(chain.header(1).await.unwrap(), None);
}

#[tokio::test]
async fn events_of_the_contracts_in_block_order_across_pages() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        let many = (0..CHUNK_SIZE as u64 + 5).map(|i| spawned(i + 1)).collect();
        n.mine(vec![
            many,
            vec![event(Source::Challenge, "EconomySet", &[], &[0x4444])],
            vec![
                event(Source::Missions, "QuestProgressed", &[1, 3], &[1]),
                event(Source::Missions, "AchievementProgressed", &[1, 10], &[1]),
            ],
            vec![
                spawned(999),
                event(Source::Economy, "Purchased", &[999, 1], &[]),
                event(Source::Collection, "Transfer", &[0, 1, 999, 0], &[]),
            ],
        ]);
    });
    let chain = chain_of(&node);
    let events = chain.events(&chain.header(1).await.unwrap().unwrap()).await.unwrap();
    assert_eq!(events.len(), CHUNK_SIZE as usize + 5 + 1 + 2 + 3);
    let tail: Vec<_> = events[CHUNK_SIZE as usize + 5..].iter().map(position).collect();
    assert_eq!(
        tail,
        [
            (Source::Challenge, 1, 0),
            (Source::Missions, 2, 0),
            (Source::Missions, 2, 1),
            (Source::Challenge, 3, 0),
            (Source::Economy, 3, 1),
            (Source::Collection, 3, 2),
        ]
    );
    // Challenge's two pages, then one per other contract.
    assert_eq!(chain.calls("starknet_getEvents"), 2 + 1 + 1 + 1 + 1);
    assert!(events.iter().all(|e| e.block == 1 && e.keys[0].starts_with("0x")));
}

#[tokio::test]
async fn an_event_of_another_block_of_another_contract_or_without_its_position_is_a_bad_answer() {
    let node = FakeNode::start(1).await;
    node.with(|n| n.mine(vec![vec![spawned(1)]]));
    let chain = chain_of(&node);
    let block = chain.header(1).await.unwrap().unwrap();
    tamper_events(&node, |event| {
        event.insert("block_number".into(), json!(9));
    });
    assert_eq!(
        bad(chain.events(&block).await),
        "an event of block 9 in the answer for block 1"
    );
    tamper_events(&node, |event| {
        event.insert("from_address".into(), json!("0x9999"));
    });
    assert_eq!(
        bad(chain.events(&block).await),
        "an event of another contract in the answer for challenge"
    );
    tamper_events(&node, |event| {
        event.remove("event_index");
    });
    assert_eq!(
        bad(chain.events(&block).await),
        "an event without its position (JSON-RPC 0.10 is needed)"
    );
    tamper_events(&node, |event| {
        event.insert("block_number".into(), json!(5));
    });
    assert_eq!(
        bad(chain.range_events(0, 1).await),
        "an event of block 5 in the answer for blocks 0 to 1"
    );
}

#[tokio::test]
async fn the_vault_filter_asks_for_its_claims_only_the_other_filters_carry_no_keys() {
    let node = FakeNode::start(1).await;
    let (claimed, collected) = (selector("Claimed"), selector("Collected"));
    // One transaction of a claim among the Vault's other events, as `claim` and a purchase write them; then a collect.
    node.with(|n| {
        n.mine(vec![
            vec![
                event(Source::Vault, "Paid", &[0xe], &[600_000, 0]),
                event(Source::Vault, "Transfer", &[0xa1, 0xb2], &[1, 0]),
                event(Source::Vault, "Claimed", &[0xa1], &[1_500_000, 0]),
            ],
            vec![
                spawned(1),
                event(Source::Collection, "Transfer", &[0, 0xa1, 1, 0], &[]),
                event(Source::Vault, "Collected", &[0xc3, 0xe], &[250_000, 0]),
            ],
        ])
    });
    let filters = Arc::new(Mutex::new(Vec::new()));
    let seen = filters.clone();
    node.with(|n| {
        n.before_call = Some(Box::new(move |_, method, params| {
            if method == "starknet_getEvents" {
                seen.lock().unwrap().push(params["filter"].clone());
            }
        }))
    });
    let chain = chain_with(&node, &addresses(Some(VAULT)));
    let vault_of = |events: &[RawEvent]| -> Vec<(String, u64, u64)> {
        let vault = events.iter().filter(|e| e.source == Source::Vault);
        vault
            .map(|e| (e.keys[0].clone(), e.transaction_index, e.event_index))
            .collect()
    };
    // The positions are the node's: the events the filter left out still count in the transaction.
    let expected = vec![(claimed.clone(), 0, 2), (collected.clone(), 1, 2)];
    let events = chain.events(&chain.header(1).await.unwrap().unwrap()).await.unwrap();
    assert_eq!(vault_of(&events), expected);
    // Collection's mint keeps its own Transfer: the Vault's never reaches the decoder.
    assert_eq!(events.iter().filter(|e| e.source == Source::Collection).count(), 1);
    assert_eq!(vault_of(&chain.range_events(1, 1).await.unwrap()), expected);
    let filters = filters.lock().unwrap();
    for filter in filters.iter() {
        if filter["address"] == VAULT {
            assert_eq!(filter["keys"], json!([[claimed, collected]]));
        } else {
            assert!(filter.get("keys").is_none(), "{filter}");
        }
    }
    assert_eq!(filters.iter().filter(|f| f["address"] == VAULT).count(), 2);
    assert_eq!(filters.len(), 2 * 6);
}

#[tokio::test]
async fn a_node_that_does_not_honour_the_vault_keys_is_a_bad_answer() {
    let node = FakeNode::start(1).await;
    node.with(|n| n.mine(vec![vec![event(Source::Vault, "Claimed", &[0xa1], &[1, 0])]]));
    let chain = chain_with(&node, &addresses(Some(VAULT)));
    let block = chain.header(1).await.unwrap().unwrap();
    // The node answers the Vault's other events too (here a `Paid`), or one with no key at all.
    for keys in [
        vec![selector("Paid"), "0x1".into()],
        vec![selector("Transfer"), "0x1".into(), "0x2".into()],
        vec![],
    ] {
        node.with(|n| {
            n.tamper = Some(Box::new(move |method, params, answer| {
                let mut page = answer?;
                if method == "starknet_getEvents" && params["filter"]["address"] == VAULT {
                    let events = page["events"].as_array_mut().unwrap();
                    let mut extra = events[0].clone();
                    extra["event_index"] = json!(1);
                    extra["keys"] = json!(keys);
                    events.push(extra);
                }
                Ok(page)
            }))
        });
        assert_eq!(
            bad(chain.events(&block).await),
            "an event of a selector not asked in the answer for vault"
        );
        bad(chain.range_events(1, 1).await);
    }
}

#[tokio::test]
async fn two_blocks_of_one_hash_differ_by_their_commitments() {
    let node = FakeNode::start(2).await;
    let chain = chain_of(&node);
    let before = chain.header(1).await.unwrap().unwrap();
    node.with(|n| n.reorg(1, vec![vec![]], true));
    let after = chain.header(1).await.unwrap().unwrap();
    assert_eq!(after.hash, before.hash);
    assert!(!before.same_block(&after));
    assert!(before.same_block(&before.clone()));
}

#[tokio::test]
async fn a_deployment_before_1182_reads_its_one_setup_once() {
    let node = FakeNode::start(1).await;
    node.with(|n| n.mine(vec![vec![event(Source::Setup, "QuestProgressed", &[1, 3], &[1])]]));
    let setup = Addresses {
        account: SETUP.into(),
        missions: SETUP.into(),
        ..addresses(None)
    };
    let chain = chain_with(&node, &setup);
    let events = chain.events(&chain.header(1).await.unwrap().unwrap()).await.unwrap();
    assert_eq!(events.iter().map(position).collect::<Vec<_>>(), [(Source::Setup, 0, 0)]);
    // Challenge, Setup, Economy, Collection.
    assert_eq!(chain.calls("starknet_getEvents"), 4);
}

/// Block 2: five events of Challenge across three transactions, interleaved with Economy's.
fn interleaved(node: &FakeNode) {
    let purchased = |id| event(Source::Economy, "Purchased", &[id, 0xa1], &[]);
    let over = |id| event(Source::Challenge, "GameOver", &[id, 0xa1, 100], &[]);
    node.with(|n| {
        n.mine_empty(1);
        n.mine(vec![
            vec![spawned(1), purchased(1), spawned(2)],
            vec![purchased(2), spawned(3), purchased(3)],
            vec![over(1), over(2)],
        ]);
        n.mine(vec![vec![spawned(4)]]);
        n.l1_accepted = Some(n.tip());
    });
}

#[tokio::test]
async fn a_page_boundary_inside_one_block_keeps_the_per_block_order() {
    let node = FakeNode::start(1).await;
    interleaved(&node);
    let chain = chain_of(&node);
    chain.set_range_chunk_size(2);
    let ranged: Vec<_> = chain
        .range_events(0, 3)
        .await
        .unwrap()
        .into_iter()
        .filter(|e| e.block == 2)
        .collect();
    let blockwise = chain.events(&chain.header(2).await.unwrap().unwrap()).await.unwrap();
    assert_eq!(
        ranged.iter().map(position).collect::<Vec<_>>(),
        blockwise.iter().map(position).collect::<Vec<_>>()
    );
    assert_eq!(ranged.iter().filter(|e| e.source == Source::Challenge).count(), 5);
    // Challenge's 6 in 3 pages, Economy's 3 in 2, one page each for Account, Missions, Collection; then the block's.
    assert_eq!(chain.calls("starknet_getEvents"), 3 + 1 + 1 + 2 + 1 + 5);
}

#[tokio::test]
async fn a_continuation_token_and_a_node_that_bounds_its_own_pages() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        for id in 1..=9 {
            n.mine(vec![
                vec![spawned(id)],
                vec![event(Source::Economy, "Purchased", &[id, 0xa1], &[])],
            ]);
        }
    });
    let chain = chain_of(&node);
    chain.set_range_chunk_size(2);
    let all = chain.range_events(0, 9).await.unwrap();
    assert_eq!(all.len(), 18);
    // Challenge's and Economy's 9 events in 5 pages each, one page each for Account, Missions and Collection.
    assert_eq!(chain.calls("starknet_getEvents"), 5 + 1 + 1 + 5 + 1);
    // A node that answers fewer than asked, and an empty page with a token: followed to the end, the same events.
    node.with(|n| n.page_cap = Some(1));
    let first_empty = Arc::new(Mutex::new(true));
    node.with(|n| {
        n.tamper = Some(Box::new(move |method, params, answer| {
            let mut first = first_empty.lock().unwrap();
            if method != "starknet_getEvents" || !*first || params["filter"].get("continuation_token").is_some() {
                return answer;
            }
            *first = false;
            Ok(json!({ "events": [], "continuation_token": "0" }))
        }))
    });
    chain.set_range_chunk_size(1024);
    assert_eq!(chain.range_events(0, 9).await.unwrap(), all);
}

#[tokio::test]
async fn a_page_refusal_is_known_by_its_code_or_its_text_and_halves_the_page_for_good() {
    for refusal in [
        (31, "Requested page size is too big"),
        (
            -32602,
            "Invalid params: requested page size is too big, the maximum is 100",
        ),
    ] {
        let node = FakeNode::start(1).await;
        interleaved(&node);
        node.with(|n| {
            n.max_chunk = 100;
            n.page_refusal = (refusal.0, refusal.1.into());
        });
        let chain = chain_of(&node);
        assert_eq!(chain.range_events(0, 3).await.unwrap().len(), 9);
        assert_eq!((chain.range_chunk_size(), chain.range_chunk_ceiling()), (64, 64));
        chain.set_range_chunk_size(1024);
        assert_eq!(chain.range_chunk_size(), 64);
    }
}

#[tokio::test]
async fn a_refusal_that_names_another_cause_never_cuts_the_page() {
    for (code, message) in [
        (-32603, "Internal error"),
        (24, "Block not found"),
        (-32005, "Too many blocks in range"),
        (-32000, "Server error"),
    ] {
        let node = FakeNode::start(1).await;
        interleaved(&node);
        node.with(|n| {
            n.max_chunk = 100;
            n.page_refusal = (code, message.into());
        });
        let chain = chain_of(&node);
        let refused = chain.range_events(0, 3).await;
        assert!(
            matches!(refused, Err(Error::Rpc { code: c, page_size_too_big: false, .. }) if c == code),
            "{refused:?}"
        );
        assert_eq!(chain.range_chunk_size(), 1024);
    }
    // A range too wide is the caller's to halve.
    let node = FakeNode::start(8).await;
    node.with(|n| n.max_span = Some(6));
    let chain = chain_of(&node);
    assert!(matches!(
        chain.range_events(0, 7).await,
        Err(Error::Rpc { code: -32005, .. })
    ));
    assert_eq!(chain.range_events(0, 5).await, Ok(vec![]));
}

#[tokio::test]
async fn a_continuation_token_that_is_not_a_string_is_a_bad_answer_not_a_short_read() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![spawned(1), spawned(2)]]);
        n.page_cap = Some(1);
    });
    let chain = chain_of(&node);
    let block = chain.header(1).await.unwrap().unwrap();
    assert_eq!(chain.events(&block).await.unwrap().len(), 2);
    for token in [json!(1), json!(true), json!(["1"]), json!({ "page": 1 })] {
        node.with(|n| {
            n.tamper = Some(Box::new(move |method, _, answer| {
                let mut page = answer?;
                if method == "starknet_getEvents" && page.get("continuation_token").is_some() {
                    page["continuation_token"] = token.clone();
                }
                Ok(page)
            }))
        });
        assert_eq!(
            bad(chain.events(&block).await),
            "a continuation token that is not a string for challenge"
        );
        bad(chain.range_events(0, 1).await);
    }
}
