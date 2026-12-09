//! A fake Starknet node for the tests (feature `fake-node`), ported from `@paved/indexer`'s `src/testing/fake-node.ts`:
//! no network but a local socket, so the reader's real HTTP path is the one tested. It answers the four read methods
//! (JSON-RPC 0.10 shapes, as starknet-devnet 0.10.0 answers them; `tests/fixtures/` holds a few real ones) from blocks
//! held in memory, and a test scripts it: it mines, reorganises (with devnet's quirk: a replacement block may keep the
//! replaced block's hash, its commitments differ), moves the last L1-accepted block, refuses pages above a size or ranges
//! above a span, serves short pages, refuses requests (an HTTP 429 storm, a status, a body cut short), delays them, and
//! rewrites its answers. It counts the requests in flight at once.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use serde_json::{Value, json};

use crate::{Source, canonical, selector};

pub const CHALLENGE: &str = "0x1111";
pub const ACCOUNT: &str = "0x2222";
pub const MISSIONS: &str = "0x3333";
/// The one Setup of a deployment before #1182, named as both Account and Missions.
pub const SETUP: &str = "0x9999";
pub const ECONOMY: &str = "0x4444";
pub const COLLECTION: &str = "0x5555";
pub const ARENA: &str = "0x6666";
pub const VAULT: &str = "0x7777";
pub const AVATAR: &str = "0x8888";
pub const GUILD: &str = "0xaaaa";
pub const MATCHMAKER: &str = "0xbbbb";
pub const VILLAGE: &str = "0xcccc";
pub const TRIAL: &str = "0xdddd";
pub const TOURNAMENT: &str = "0xeeee";
pub const VOYAGE: &str = "0xffff";
pub const MASTERPIECE: &str = "0x1212";
pub const COLOSSUS: &str = "0x1313";
/// `SN_SEPOLIA`.
pub const CHAIN_ID: &str = "0x534e5f5345504f4c4941";

pub fn address(source: Source) -> &'static str {
    match source {
        Source::Challenge => CHALLENGE,
        Source::Account => ACCOUNT,
        Source::Missions => MISSIONS,
        Source::Setup => SETUP,
        Source::Economy => ECONOMY,
        Source::Collection => COLLECTION,
        Source::Arena => ARENA,
        Source::Vault => VAULT,
        Source::Avatar => AVATAR,
        Source::Guild => GUILD,
        Source::Matchmaker => MATCHMAKER,
        Source::Village => VILLAGE,
        Source::Trial => TRIAL,
        Source::Tournament => TOURNAMENT,
        Source::Voyage => VOYAGE,
        Source::Masterpiece => MASTERPIECE,
        Source::Colossus => COLOSSUS,
        Source::Accounts => "",
    }
}

fn hex(value: u64) -> String {
    format!("0x{value:x}")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FakeEvent {
    pub source: Source,
    pub keys: Vec<String>,
    pub data: Vec<String>,
    /// The emitter of a `Source::Accounts` event (the source's address otherwise).
    pub account: Option<String>,
}

/// An event of `source` named `name`: its selector, then `keys`; its `data`.
pub fn event(source: Source, name: &str, keys: &[u64], data: &[u64]) -> FakeEvent {
    let mut all = vec![selector(name)];
    all.extend(keys.iter().copied().map(hex));
    FakeEvent {
        source,
        keys: all,
        data: data.iter().copied().map(hex).collect(),
        account: None,
    }
}

/// An event `name` of the account `account`, its `keys` after the selector (OpenZeppelin's key events have no data).
pub fn account_event(account: u64, name: &str, keys: &[u64]) -> FakeEvent {
    FakeEvent {
        account: Some(hex(account)),
        ..event(Source::Accounts, name, keys, &[])
    }
}

/// A transaction: its events, in order.
pub type Transaction = Vec<FakeEvent>;

#[derive(Debug, Clone)]
pub struct Block {
    pub number: u64,
    pub hash: String,
    pub parent: String,
    pub commitment: String,
    pub timestamp: u64,
    pub transactions: Vec<(String, Transaction)>,
}

/// A request refused before the node reads it.
#[derive(Debug, Clone)]
pub enum Refusal {
    /// HTTP 429 (the public node's rate limit), with no Retry-After.
    TooMany,
    /// JSON-RPC -32011 (the public Sepolia node's rate limit), under HTTP 200.
    RateLimit,
    /// Any status, with a Retry-After when given, and this body.
    Status(u16, Option<String>, String),
    /// HTTP 200 and a body cut short.
    Short,
}

/// A method's answer: its result, or a JSON-RPC error (code, message).
pub type Answer = Result<Value, (i64, String)>;
type Tamper = Box<dyn FnMut(&str, &Value, Answer) -> Answer + Send>;
type BeforeCall = Box<dyn FnMut(&mut Node, &str, &Value) + Send>;
type Refuse = Box<dyn FnMut(u64) -> Option<Refusal> + Send>;

pub struct Node {
    pub blocks: Vec<Block>,
    pub l1_accepted: Option<u64>,
    pub chain_id: String,
    /// The methods answered, in order (a refused request is not answered).
    pub calls: Vec<String>,
    /// Requests received, refused ones included.
    pub requests: u64,
    pub in_flight: usize,
    /// The most requests in flight at once.
    pub max_in_flight: usize,
    /// How long each request is held before its answer.
    pub delay: Duration,
    /// The time of the next block mined (seconds), advanced by `interval` at each block.
    pub time: u64,
    pub interval: u64,
    /// The largest page `starknet_getEvents` serves (`page_refusal` above it).
    pub max_chunk: u64,
    pub page_refusal: (i64, String),
    /// The widest block range `starknet_getEvents` serves, None for any (-32005 above it).
    pub max_span: Option<u64>,
    /// The most events a page holds whatever its size: a node that bounds its own scan.
    pub page_cap: Option<usize>,
    /// Called with the request's number (from 1): a refusal, or None to answer.
    pub refuse: Option<Refuse>,
    /// Called before each answer: a test injects a reorg between two calls of a step.
    pub before_call: Option<BeforeCall>,
    /// Rewrites an answer: a test makes the node answer wrongly.
    pub tamper: Option<Tamper>,
    salt: u64,
}

impl Node {
    pub fn tip(&self) -> u64 {
        self.blocks.len().saturating_sub(1) as u64
    }

    /// Mines one block holding these transactions; its number.
    pub fn mine(&mut self, transactions: Vec<Transaction>) -> u64 {
        let number = self.blocks.len() as u64;
        let parent = self.blocks.last().map_or("0x0".into(), |block| block.hash.clone());
        self.salt += 1;
        let salt = self.salt;
        let transactions = transactions
            .into_iter()
            .enumerate()
            .map(|(index, events)| (hex(0x700_0000 + salt * 0x100 + index as u64), events))
            .collect();
        let hash = hex(0xb00_0000 + number * 0x1000 + salt);
        let commitment = hex(0xc00_0000 + salt);
        self.blocks.push(Block {
            number,
            hash,
            parent,
            commitment,
            timestamp: self.time,
            transactions,
        });
        self.time += self.interval;
        number
    }

    /// Mines `count` empty blocks.
    pub fn mine_empty(&mut self, count: usize) {
        for _ in 0..count {
            self.mine(Vec::new());
        }
    }

    /// Aborts the last `depth` blocks and mines `replacements` (one list of transactions per block). `same_hash`:
    /// devnet's quirk, each replacement at a height keeps the aborted block's hash.
    pub fn reorg(&mut self, depth: usize, replacements: Vec<Vec<Transaction>>, same_hash: bool) {
        let aborted = self.blocks.split_off(self.blocks.len().saturating_sub(depth));
        for (index, transactions) in replacements.into_iter().enumerate() {
            let number = self.mine(transactions) as usize;
            if let (true, Some(old)) = (same_hash, aborted.get(index)) {
                let parent = number
                    .checked_sub(1)
                    .and_then(|n| self.blocks.get(n))
                    .map(|b| b.hash.clone());
                if let Some(block) = self.blocks.last_mut() {
                    block.hash = old.hash.clone();
                    block.parent = parent.unwrap_or_else(|| "0x0".into());
                }
            }
        }
    }

    fn header(block: &Block) -> Value {
        json!({
            "status": "ACCEPTED_ON_L2",
            "block_hash": block.hash,
            "parent_hash": block.parent,
            "block_number": block.number,
            "timestamp": block.timestamp,
            "transaction_commitment": block.commitment,
            "event_commitment": block.commitment,
            "receipt_commitment": block.commitment,
            "state_diff_commitment": block.commitment,
            "transactions": block.transactions.iter().map(|(hash, _)| hash).collect::<Vec<_>>(),
        })
    }

    fn answer(&self, method: &str, params: &Value) -> Answer {
        let not_found = || Err((24, "Block not found".to_string()));
        match method {
            "starknet_chainId" => Ok(json!(self.chain_id)),
            "starknet_blockHashAndNumber" => match self.blocks.last() {
                Some(block) => Ok(json!({ "block_hash": block.hash, "block_number": block.number })),
                None => Err((32, "There are no blocks".into())),
            },
            "starknet_getBlockWithTxHashes" => {
                let id = &params["block_id"];
                if id == "l1_accepted" {
                    return self
                        .l1_accepted
                        .and_then(|n| self.blocks.get(n as usize))
                        .map_or_else(not_found, |b| Ok(Self::header(b)));
                }
                if id == "pre_confirmed" {
                    return Ok(json!({ "block_number": self.tip() + 1, "transactions": [] }));
                }
                let block = id["block_number"].as_u64().and_then(|n| self.blocks.get(n as usize));
                block.map_or_else(not_found, |block| Ok(Self::header(block)))
            }
            "starknet_getEvents" => self.events(&params["filter"]),
            _ => Err((-32601, "Method not found".into())),
        }
    }

    fn events(&self, filter: &Value) -> Answer {
        let chunk = filter["chunk_size"].as_u64().unwrap_or(0);
        if chunk > self.max_chunk {
            return Err(self.page_refusal.clone());
        }
        // By hash, as devnet: the highest block with that hash (a replacement shares it). By number: the blocks in range.
        let find = |id: &Value| match id["block_hash"].as_str() {
            Some(hash) => self
                .blocks
                .iter()
                .rev()
                .find(|block| block.hash == hash)
                .map(|block| block.number),
            None => id["block_number"]
                .as_u64()
                .filter(|n| (*n as usize) < self.blocks.len()),
        };
        let (Some(from), Some(to)) = (find(&filter["from_block"]), find(&filter["to_block"])) else {
            return Err((24, "Block not found".into()));
        };
        if self.max_span.is_some_and(|span| to + 1 > from + span) {
            return Err((-32005, "Too many blocks in range".into()));
        }
        // No address: every account's events.
        let source = match filter["address"].as_str() {
            None => Some(Source::Accounts),
            Some(asked) => Source::ALL
                .into_iter()
                .find(|s| canonical(address(*s)) == canonical(asked)),
        };
        let Some(source) = source else {
            return Err((-1, "unknown address".into()));
        };
        // `keys[i]`: the alternatives of the event's key i, any when empty; an event with fewer keys does not match.
        let keys: Vec<Vec<Option<String>>> = filter["keys"].as_array().map_or_else(Vec::new, |keys| {
            let alternatives = |list: &Value| list.as_array().map_or_else(Vec::new, |l| l.iter().map(felt).collect());
            keys.iter().map(alternatives).collect()
        });
        let matches = |event: &FakeEvent| {
            keys.iter().enumerate().all(|(i, alternatives)| {
                alternatives.is_empty()
                    || event
                        .keys
                        .get(i)
                        .is_some_and(|key| alternatives.contains(&canonical(key)))
            })
        };
        let mut all = Vec::new();
        for block in self.blocks.iter().filter(|block| (from..=to).contains(&block.number)) {
            for (transaction_index, (hash, events)) in block.transactions.iter().enumerate() {
                for (event_index, event) in events.iter().enumerate() {
                    if event.source == source && matches(event) {
                        all.push(json!({
                            "transaction_hash": hash,
                            "transaction_index": transaction_index,
                            "event_index": event_index,
                            "block_hash": block.hash,
                            "block_number": block.number,
                            "from_address": event.account.as_deref().unwrap_or(address(source)),
                            "keys": event.keys,
                            "data": event.data,
                        }));
                    }
                }
            }
        }
        let start = filter["continuation_token"]
            .as_str()
            .and_then(|t| t.parse::<usize>().ok())
            .unwrap_or(0);
        let size = self.page_cap.map_or(chunk as usize, |cap| cap.min(chunk as usize));
        let end = (start + size).min(all.len());
        let mut page = json!({ "events": all.get(start..end).unwrap_or_default() });
        if end < all.len() {
            page["continuation_token"] = json!(end.to_string());
        }
        Ok(page)
    }
}

fn felt(value: &Value) -> Option<String> {
    value.as_str().and_then(canonical)
}

type Shared = Arc<Mutex<Node>>;

fn lock(node: &Shared) -> MutexGuard<'_, Node> {
    node.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The node, served on 127.0.0.1 at a free port until dropped.
pub struct FakeNode {
    node: Shared,
    url: String,
    server: tokio::task::JoinHandle<()>,
}

impl FakeNode {
    /// A node with `empty_blocks` empty blocks mined. Panics if no local port can be bound (tests only).
    pub async fn start(empty_blocks: usize) -> FakeNode {
        let mut node = Node {
            blocks: Vec::new(),
            l1_accepted: None,
            chain_id: CHAIN_ID.into(),
            calls: Vec::new(),
            requests: 0,
            in_flight: 0,
            max_in_flight: 0,
            delay: Duration::ZERO,
            time: 1_000_000,
            interval: 1,
            max_chunk: 1024,
            page_refusal: (31, "Requested page size is too big".into()),
            max_span: None,
            page_cap: None,
            refuse: None,
            before_call: None,
            tamper: None,
            salt: 0,
        };
        node.mine_empty(empty_blocks);
        let node = Arc::new(Mutex::new(node));
        #[allow(clippy::expect_used)]
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("a local port for the fake node");
        #[allow(clippy::expect_used)]
        let url = format!("http://{}/", listener.local_addr().expect("the fake node's address"));
        let app = Router::new().route("/", post(serve)).with_state(node.clone());
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        FakeNode { node, url, server }
    }

    pub fn url(&self) -> &str {
        &self.url
    }

    /// Runs `change` on the node: a test mines, reorganises, scripts it, or reads what it saw.
    pub fn with<R>(&self, change: impl FnOnce(&mut Node) -> R) -> R {
        change(&mut lock(&self.node))
    }

    /// Refuses the next requests with these refusals, one each, then answers.
    pub fn script(&self, refusals: Vec<Refusal>) {
        let mut queue = VecDeque::from(refusals);
        self.with(|node| node.refuse = Some(Box::new(move |_| queue.pop_front())));
    }
}

impl Drop for FakeNode {
    fn drop(&mut self) {
        self.server.abort();
    }
}

async fn serve(State(node): State<Shared>, body: Bytes) -> Response {
    let request: Value = serde_json::from_slice(&body).unwrap_or_default();
    let method = request["method"].as_str().unwrap_or_default().to_string();
    let (refusal, delay) = {
        let mut node = lock(&node);
        node.requests += 1;
        node.in_flight += 1;
        node.max_in_flight = node.max_in_flight.max(node.in_flight);
        let count = node.requests;
        (node.refuse.as_mut().and_then(|refuse| refuse(count)), node.delay)
    };
    if !delay.is_zero() {
        tokio::time::sleep(delay).await;
    }
    let mut node = lock(&node);
    node.in_flight -= 1;
    let json = |status: StatusCode, body: String| (status, [(header::CONTENT_TYPE, "application/json")], body);
    let rpc_error = |code: i64, message: &str| json!({ "jsonrpc": "2.0", "id": request["id"], "error": { "code": code, "message": message } });
    match refusal {
        Some(Refusal::TooMany) => return json(StatusCode::TOO_MANY_REQUESTS, "{}".into()).into_response(),
        Some(Refusal::RateLimit) => {
            return json(StatusCode::OK, rpc_error(-32011, "Rate limit").to_string()).into_response();
        }
        Some(Refusal::Status(status, retry_after, body)) => {
            let status = StatusCode::from_u16(status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
            let mut response = json(status, body).into_response();
            if let Some(value) = retry_after.and_then(|value| value.parse().ok()) {
                response.headers_mut().insert(header::RETRY_AFTER, value);
            }
            return response;
        }
        Some(Refusal::Short) => return json(StatusCode::OK, r#"{"jsonrpc":"2.0","id":1,"resu"#.into()).into_response(),
        None => {}
    }
    node.calls.push(method.clone());
    let params = request["params"].clone();
    if let Some(mut before) = node.before_call.take() {
        before(&mut node, &method, &params);
        node.before_call.get_or_insert(before);
    }
    let mut answer = node.answer(&method, &params);
    if let Some(tamper) = node.tamper.as_mut() {
        answer = tamper(&method, &params, answer);
    }
    let body = match answer {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": request["id"], "result": result }),
        Err((code, message)) => rpc_error(code, &message),
    };
    json(StatusCode::OK, body.to_string()).into_response()
}
