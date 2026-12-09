//! The transport's refusals (`chain.test.ts`) and the throttle (`concurrent.test.ts`, "the node's rate limits"): the
//! waits on tokio's paused clock, the 429 storm over the fake node's socket.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use paved_chain::deployment::Addresses;
use paved_chain::fake::{CHALLENGE, ECONOMY, FakeNode, MISSIONS, Refusal};
use paved_chain::reader::Chain;
use paved_chain::rpc::{HttpRpc, page_size_too_big, retry_after};
use paved_chain::throttle::{MAX_WAIT, Options, Throttle};
use paved_chain::{Error, fake};
use serde_json::json;
use tokio::time::Instant;

fn limited(retry_after: Option<Duration>) -> Error {
    Error::RateLimited {
        method: "starknet_getEvents",
        cause: "HTTP 429",
        retry_after,
    }
}

#[tokio::test]
async fn http_429_and_json_rpc_32011_are_rate_limited_with_their_retry_after_the_provider_text_is_never_kept() {
    let node = FakeNode::start(1).await;
    let body = |value: serde_json::Value| value.to_string();
    node.script(vec![
        Refusal::Status(429, Some("2".into()), body(json!({ "error": { "code": 429, "message": "slow down, key abc" } }))),
        Refusal::Status(200, None, body(json!({ "jsonrpc": "2.0", "id": 2, "error": { "code": -32011, "message": "rate limit, key abc" } }))),
        Refusal::Status(503, Some("7".into()), body(json!({ "jsonrpc": "2.0", "id": 3, "error": { "code": -32011 } }))),
        Refusal::Status(200, None, body(json!({ "jsonrpc": "2.0", "id": 4, "error": { "code": 31, "message": "Requested page size is too big" } }))),
        Refusal::Status(500, None, body(json!({ "error": "boom" }))),
        Refusal::Short,
        Refusal::Status(502, None, "<html>bad gateway</html>".into()),
    ]);
    let rpc = HttpRpc::new(node.url(), Duration::from_secs(5)).unwrap();
    let call = || rpc.call("starknet_getEvents", json!({}));
    let first = call().await.unwrap_err();
    assert_eq!(first, limited(Some(Duration::from_secs(2))));
    assert_eq!(first.to_string(), "starknet_getEvents: rate limited (HTTP 429)");
    let second = call().await.unwrap_err();
    assert_eq!(
        second,
        Error::RateLimited {
            method: "starknet_getEvents",
            cause: "JSON-RPC -32011",
            retry_after: None
        }
    );
    assert!(!format!("{second} {second:?}").contains("abc"));
    let third = call().await.unwrap_err();
    assert!(matches!(third, Error::RateLimited { retry_after: Some(wait), .. } if wait == Duration::from_secs(7)));
    let page = call().await.unwrap_err();
    assert_eq!(
        page,
        Error::Rpc {
            method: "starknet_getEvents",
            code: 31,
            page_size_too_big: true
        }
    );
    assert_eq!(page.to_string(), "starknet_getEvents: JSON-RPC error 31");
    assert_eq!(call().await.unwrap_err().to_string(), "starknet_getEvents: HTTP 500");
    assert_eq!(
        call().await.unwrap_err(),
        Error::NotJson {
            method: "starknet_getEvents"
        }
    );
    assert_eq!(
        call().await.unwrap_err(),
        Error::Http {
            method: "starknet_getEvents",
            status: 502
        }
    );
    // The script is spent: the node answers.
    assert_eq!(rpc.call("starknet_chainId", json!([])).await, Ok(json!(fake::CHAIN_ID)));
}

#[tokio::test]
async fn no_answer_is_a_transport_error_that_names_no_url() {
    let node = FakeNode::start(1).await;
    node.with(|n| n.delay = Duration::from_millis(300));
    let slow = HttpRpc::new(node.url(), Duration::from_millis(50)).unwrap();
    assert_eq!(
        slow.call("starknet_chainId", json!([])).await,
        Err(Error::Transport {
            method: "starknet_chainId",
            kind: "timeout"
        })
    );
    let url = node.url().to_string();
    drop(node);
    tokio::task::yield_now().await;
    let gone = HttpRpc::new(&url, Duration::from_secs(1)).unwrap();
    let error = gone.call("starknet_chainId", json!([])).await.unwrap_err();
    assert!(
        matches!(
            error,
            Error::Transport {
                kind: "connect" | "request",
                ..
            }
        ),
        "{error:?}"
    );
    assert!(!error.to_string().contains("127.0.0.1"));
}

#[test]
fn a_page_refusal_is_known_by_code_31_or_by_a_text_that_says_so() {
    assert!(page_size_too_big(31, ""));
    assert!(page_size_too_big(
        -32602,
        "Invalid params: chunk_size exceeds the maximum of 1024"
    ));
    assert!(page_size_too_big(-32602, "Page size too large"));
    assert!(!page_size_too_big(-32602, "Invalid block id"));
    assert!(!page_size_too_big(-32005, "Too many blocks in range"));
}

#[test]
fn retry_after_seconds_or_an_http_date() {
    let now = UNIX_EPOCH + Duration::from_secs(4);
    assert_eq!(retry_after(Some("3"), now), Some(Duration::from_secs(3)));
    assert_eq!(retry_after(Some(" 0 "), now), Some(Duration::ZERO));
    let date = httpdate::fmt_http_date(UNIX_EPOCH + Duration::from_secs(10));
    assert_eq!(retry_after(Some(&date), now), Some(Duration::from_secs(6)));
    assert_eq!(retry_after(Some(&date), SystemTime::now()), Some(Duration::ZERO));
    assert_eq!(retry_after(Some("soon"), now), None);
    assert_eq!(retry_after(None, now), None);
}

/// The waits between a call's attempts, on the paused clock.
fn gaps(times: &[Instant]) -> Vec<u64> {
    times.windows(2).map(|w| (w[1] - w[0]).as_millis() as u64).collect()
}

#[tokio::test(start_paused = true)]
async fn a_429_with_retry_after_is_waited_then_retried_with_the_same_result_and_the_limit_comes_back() {
    let throttle = Throttle::new(Options::new(8));
    let mut times = Vec::new();
    let result = throttle
        .run(|| {
            times.push(Instant::now());
            let first = times.len() == 1;
            async move {
                if first {
                    Err(limited(Some(Duration::from_secs(2))))
                } else {
                    Ok("read")
                }
            }
        })
        .await;
    assert_eq!(result, Ok("read"));
    assert_eq!(gaps(&times), [2_000]);
    assert_eq!((throttle.refusals(), throttle.limit()), (1, 4));
    for _ in 0..4 {
        throttle.run(|| async { Ok(()) }).await.unwrap();
    }
    assert_eq!(throttle.limit(), 5); // raised by one after `limit` successes in a row
}

#[tokio::test(start_paused = true)]
async fn a_call_refused_every_time_waits_longer_each_time_at_most_30_s_and_fails_after_its_attempts() {
    let throttle = Throttle::new(Options {
        attempts: 9,
        ..Options::new(4)
    });
    let mut times = Vec::new();
    let refused: Result<(), _> = throttle
        .run(|| {
            times.push(Instant::now());
            async { Err(limited(None)) }
        })
        .await;
    assert_eq!(refused, Err(limited(None)));
    assert_eq!(times.len(), 9);
    assert_eq!(gaps(&times), [500, 1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]);
    assert_eq!(throttle.limit(), 1);
    // A Retry-After above the cap waits the cap.
    let capped = Throttle::new(Options::new(1));
    let mut times = Vec::new();
    let read = capped
        .run(|| {
            times.push(Instant::now());
            let first = times.len() == 1;
            async move {
                if first {
                    Err(limited(Some(Duration::from_secs(120))))
                } else {
                    Ok("read")
                }
            }
        })
        .await;
    assert_eq!((read, gaps(&times)), (Ok("read"), vec![MAX_WAIT.as_millis() as u64]));
    // A Retry-After of 0 (or a date past) still waits the backoff: never retried at once.
    let zero = Throttle::new(Options {
        attempts: 3,
        ..Options::new(1)
    });
    let mut times = Vec::new();
    let refused: Result<(), _> = zero
        .run(|| {
            times.push(Instant::now());
            async { Err(limited(Some(Duration::ZERO))) }
        })
        .await;
    assert!(refused.is_err());
    assert_eq!(gaps(&times), [500, 1_000]);
}

#[tokio::test(start_paused = true)]
async fn another_error_is_not_retried() {
    let throttle = Throttle::new(Options::new(2));
    let mut sent = 0;
    let failed: Result<(), _> = throttle
        .run(|| {
            sent += 1;
            async {
                Err(Error::Http {
                    method: "starknet_getEvents",
                    status: 500,
                })
            }
        })
        .await;
    assert_eq!(failed.unwrap_err().to_string(), "starknet_getEvents: HTTP 500");
    assert_eq!(sent, 1);
}

#[tokio::test(start_paused = true)]
async fn repeated_refusals_lower_the_calls_in_flight_to_one_and_every_refusal_is_waited() {
    let throttle = Arc::new(Throttle::new(Options {
        attempts: 50,
        ..Options::new(8)
    }));
    let (calls, in_flight, most) = (
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
    );
    let lowest = Arc::new(AtomicUsize::new(8));
    let start = Instant::now();
    let mut tasks = tokio::task::JoinSet::new();
    for read in 0..200 {
        let (throttle, calls, in_flight, most, lowest) = (
            throttle.clone(),
            calls.clone(),
            in_flight.clone(),
            most.clone(),
            lowest.clone(),
        );
        tasks.spawn(async move {
            let limit = throttle.clone();
            throttle
                .run(|| {
                    let (calls, in_flight, most, lowest, limit) = (
                        calls.clone(),
                        in_flight.clone(),
                        most.clone(),
                        lowest.clone(),
                        limit.clone(),
                    );
                    async move {
                        lowest.fetch_min(limit.limit(), Ordering::SeqCst);
                        let count = calls.fetch_add(1, Ordering::SeqCst) + 1;
                        if count < 300 && count % 4 != 0 {
                            return Err(limited(None));
                        }
                        most.fetch_max(in_flight.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_millis(10)).await;
                        in_flight.fetch_sub(1, Ordering::SeqCst);
                        Ok(read)
                    }
                })
                .await
        });
    }
    let mut reads: Vec<_> = tasks.join_all().await.into_iter().map(Result::unwrap).collect();
    reads.sort();
    assert_eq!(reads, (0..200).collect::<Vec<_>>()); // nothing lost, nothing twice
    let sent = calls.load(Ordering::SeqCst);
    assert_eq!(sent, 200 + throttle.refusals() as usize);
    assert_eq!(throttle.refusals(), 299 - 299 / 4); // three calls in four refused until the 300th
    assert_eq!(lowest.load(Ordering::SeqCst), 1);
    assert!(most.load(Ordering::SeqCst) <= 8);
    // Every refusal waited at least the first backoff: no hot loop.
    assert!(start.elapsed() >= Duration::from_millis(500) * 2);
}

/// Acceptance (#1223): under a scripted 429 storm the reader backs off, never exceeds its in-flight limit (as the node
/// counts the requests it holds), and every read comes back right.
#[tokio::test]
async fn under_a_429_storm_the_reader_backs_off_and_never_exceeds_its_limit() {
    let node = FakeNode::start(24).await;
    node.with(|n| {
        n.delay = Duration::from_millis(5);
        n.refuse = Some(Box::new(|request| {
            (request < 200 && request % 3 == 0).then_some(Refusal::TooMany)
        }));
    });
    let addresses = Addresses {
        challenge: CHALLENGE.into(),
        account: fake::ACCOUNT.into(),
        missions: MISSIONS.into(),
        economy: ECONOMY.into(),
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
    let options = Options {
        base_wait: Duration::from_millis(2),
        max_wait: Duration::from_millis(20),
        attempts: 50,
        max: 4,
    };
    let chain = Arc::new(Chain::new(rpc, &addresses, Throttle::new(options)));
    let mut tasks = tokio::task::JoinSet::new();
    for number in 0..24 {
        let chain = chain.clone();
        tasks.spawn(async move { (number, chain.header(number).await) });
    }
    for (number, header) in tasks.join_all().await {
        assert_eq!(header.unwrap().unwrap().number, number);
    }
    let (requests, most, answered) = node.with(|n| (n.requests, n.max_in_flight, n.calls.len() as u64));
    assert!(chain.throttle().refusals() >= 8, "{}", chain.throttle().refusals());
    assert_eq!(requests, answered + chain.throttle().refusals());
    assert!(most <= 4, "{most} requests in flight at once");
    assert_eq!(chain.calls("starknet_getBlockWithTxHashes"), requests);
}
