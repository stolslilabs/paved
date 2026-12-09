//! The reader: JSON-RPC 0.10's `starknet_chainId`, `starknet_blockHashAndNumber`, `starknet_getBlockWithTxHashes` and
//! `starknet_getEvents`, counted by method, every call through the throttle. The node is one node the indexer trusts,
//! never several mixed within a step; what it answers is checked, and an answer the reader cannot place is a BadAnswer.

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};

use serde_json::{Value, json};

use crate::deployment::Addresses;
use crate::rpc::{BLOCK_NOT_FOUND, HttpRpc};
use crate::throttle::Throttle;
use crate::{Error, Source, canonical, selector};

/// Events asked per page of a block's `starknet_getEvents`.
pub const CHUNK_SIZE: u32 = 100;
/// Events asked per page of a range read: the public Sepolia node's maximum (2026-10-14; code 31 above it).
pub const RANGE_CHUNK_SIZE: u32 = 1024;

/// A block, known by its hash AND its commitments: devnet gives a replacement block the hash of the block it replaces,
/// so a hash alone does not identify it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Header {
    pub number: u64,
    pub hash: String,
    pub parent: String,
    /// The four commitments (transaction, event, receipt, state diff), canonical, joined by commas.
    pub commitments: String,
    /// The block's time (seconds, as the node reports it): the only clock of the rules.
    pub timestamp: u64,
}

impl Header {
    pub fn same_block(&self, other: &Header) -> bool {
        self.hash == other.hash && self.commitments == other.commitments
    }
}

/// An event of one of the contracts read, with its block and its position in it. Keys and data are as the node wrote
/// them: decoding is #1224's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawEvent {
    pub source: Source,
    /// The emitter, canonical: the source's address, or the account of a `Source::Accounts` event.
    pub address: String,
    pub keys: Vec<String>,
    pub data: Vec<String>,
    pub transaction: String,
    pub transaction_index: u64,
    pub event_index: u64,
    pub block: u64,
    pub block_hash: String,
}

fn bad<T>(text: impl Into<String>) -> Result<T, Error> {
    Err(Error::BadAnswer(text.into()))
}

/// A felt of an answer, canonical; None when absent or not a felt.
fn felt(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).and_then(canonical)
}

fn strings(value: Option<&Value>, what: &str) -> Result<Vec<String>, Error> {
    let items = value
        .and_then(Value::as_array)
        .map(|items| items.iter().map(|item| item.as_str().map(str::to_string)));
    match items.map(|items| items.collect::<Option<Vec<_>>>()) {
        Some(Some(items)) => Ok(items),
        _ => bad(format!("an event whose {what} are not a list of felts")),
    }
}

/// Where a page of events must come from: one block, or a range of final blocks.
enum Span<'a> {
    Block(&'a Header),
    Range(u64, u64),
}

pub struct Chain {
    rpc: HttpRpc,
    throttle: Throttle,
    /// Each source read, with its address (None: any, `Source::Accounts`).
    sources: Vec<(Source, Option<String>)>,
    calls: Mutex<BTreeMap<&'static str, u64>>,
    range_chunk_size: AtomicU32,
    range_chunk_ceiling: AtomicU32,
}

impl Chain {
    pub fn new(rpc: HttpRpc, addresses: &Addresses, throttle: Throttle) -> Self {
        // A deployment written before #1182 names the one Setup as both Account and Missions: read once, as `setup`.
        let merged = addresses.account == addresses.missions;
        let address = |source| match source {
            Source::Challenge => Some(&addresses.challenge),
            Source::Account | Source::Missions if merged => None,
            Source::Account => Some(&addresses.account),
            Source::Missions => Some(&addresses.missions),
            Source::Setup => merged.then_some(&addresses.account),
            Source::Economy => Some(&addresses.economy),
            Source::Collection => addresses.collection.as_ref(),
            Source::Arena => addresses.arena.as_ref(),
            Source::Vault => addresses.vault.as_ref(),
            Source::Avatar => addresses.avatar.as_ref(),
            Source::Guild => addresses.guild.as_ref(),
            Source::Matchmaker => addresses.matchmaker.as_ref(),
            Source::Village => addresses.village.as_ref(),
            Source::Trial => addresses.trial.as_ref(),
            Source::Tournament => addresses.tournament.as_ref(),
            Source::Voyage => addresses.voyage.as_ref(),
            Source::Masterpiece => addresses.masterpiece.as_ref(),
            Source::Colossus => addresses.colossus.as_ref(),
            Source::Accounts => None,
        };
        let mut sources: Vec<_> = Source::ALL
            .into_iter()
            .filter_map(|source| Some((source, Some(address(source)?.clone()))))
            .collect();
        if addresses.key_history {
            sources.push((Source::Accounts, None));
        }
        Chain {
            rpc,
            throttle,
            sources,
            calls: Mutex::new(BTreeMap::new()),
            range_chunk_size: AtomicU32::new(RANGE_CHUNK_SIZE),
            range_chunk_ceiling: AtomicU32::new(RANGE_CHUNK_SIZE),
        }
    }

    pub fn throttle(&self) -> &Throttle {
        &self.throttle
    }

    /// The calls sent of `method`: a retry after a rate limit counts again.
    pub fn calls(&self, method: &str) -> u64 {
        self.calls
            .lock()
            .map_or(0, |calls| calls.get(method).copied().unwrap_or(0))
    }

    async fn call(&self, method: &'static str, params: Value) -> Result<Value, Error> {
        self.throttle
            .run(|| {
                if let Ok(mut calls) = self.calls.lock() {
                    *calls.entry(method).or_default() += 1;
                }
                self.rpc.call(method, params.clone())
            })
            .await
    }

    /// The chain id the node reports, canonical.
    pub async fn chain_id(&self) -> Result<String, Error> {
        let result = self.call("starknet_chainId", json!([])).await?;
        felt(Some(&result)).map_or_else(|| bad("the node has no chain id"), Ok)
    }

    /// Refuses a node of another chain than `expected` (the deployment file's), before anything else is read of it.
    pub async fn check_chain_id(&self, expected: &str) -> Result<(), Error> {
        let found = self.chain_id().await?;
        let expected = canonical(expected).unwrap_or_else(|| expected.to_string());
        if found == expected {
            Ok(())
        } else {
            Err(Error::WrongChain { found, expected })
        }
    }

    /// The node's latest accepted block, by number and hash (never a pre-confirmed one).
    pub async fn tip(&self) -> Result<(u64, String), Error> {
        let result = self.call("starknet_blockHashAndNumber", json!([])).await?;
        match (
            result.get("block_number").and_then(Value::as_u64),
            felt(result.get("block_hash")),
        ) {
            (Some(number), Some(hash)) => Ok((number, hash)),
            _ => bad("the node's tip has no number or hash"),
        }
    }

    /// The header of an accepted block asked at `number`; None for a pre-confirmed or hash-less block, which is never
    /// indexed. A block of another height, or an accepted block without its parent, its four commitments or its time,
    /// is a BadAnswer: its identity (or its time) is unknown.
    pub fn header_of(block: &Value, number: u64) -> Result<Option<Header>, Error> {
        if block.get("status").and_then(Value::as_str) == Some("PRE_CONFIRMED") {
            return Ok(None);
        }
        let Some(hash) = block.get("block_hash").filter(|hash| !hash.is_null()) else {
            return Ok(None);
        };
        let answered = block.get("block_number").and_then(Value::as_u64);
        if answered != Some(number) {
            let answered = answered.map_or("none".into(), |n| n.to_string());
            return bad(format!("the node answered block {answered} for block {number}"));
        }
        let fields = [
            "transaction_commitment",
            "event_commitment",
            "receipt_commitment",
            "state_diff_commitment",
        ];
        let commitments = fields
            .iter()
            .map(|field| felt(block.get(*field)))
            .collect::<Option<Vec<_>>>();
        let (Some(hash), Some(parent), Some(commitments)) =
            (felt(Some(hash)), felt(block.get("parent_hash")), commitments)
        else {
            return bad(format!(
                "block {number} has no parent or no commitments: its identity is unknown"
            ));
        };
        let Some(timestamp) = block.get("timestamp").and_then(Value::as_u64) else {
            return bad(format!("block {number} has no timestamp: its time is unknown"));
        };
        Ok(Some(Header {
            number,
            hash,
            parent,
            commitments: commitments.join(","),
            timestamp,
        }))
    }

    /// The block at `number`, or None when the node has none there (or only a pre-confirmed one).
    pub async fn header(&self, number: u64) -> Result<Option<Header>, Error> {
        let params = json!({ "block_id": { "block_number": number } });
        match self.call("starknet_getBlockWithTxHashes", params).await {
            Ok(block) => Self::header_of(&block, number),
            Err(Error::Rpc {
                code: BLOCK_NOT_FOUND, ..
            }) => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// The number of the last block accepted on L1, or None when there is none yet.
    pub async fn l1_accepted(&self) -> Result<Option<u64>, Error> {
        match self
            .call("starknet_getBlockWithTxHashes", json!({ "block_id": "l1_accepted" }))
            .await
        {
            Ok(block) => Ok(block.get("block_number").and_then(Value::as_u64)),
            Err(Error::Rpc {
                code: BLOCK_NOT_FOUND, ..
            }) => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// The events of the contracts in `block`, fetched by the block's hash, in block order (transaction index, then
    /// event index); of a filtered source, only the events asked.
    pub async fn events(&self, block: &Header) -> Result<Vec<RawEvent>, Error> {
        let id = json!({ "block_hash": block.hash });
        self.read(&id, &id, CHUNK_SIZE, Span::Block(block)).await
    }

    /// The page size of `range_events`. A refusal known as a page size halves it and its ceiling, for good; the caller
    /// may cut it below the ceiling (a refusal at one block it cannot name) and raise it back, never above the ceiling.
    pub fn range_chunk_size(&self) -> u32 {
        self.range_chunk_size.load(Ordering::Relaxed)
    }

    /// The largest page size not refused as too big.
    pub fn range_chunk_ceiling(&self) -> u32 {
        self.range_chunk_ceiling.load(Ordering::Relaxed)
    }

    pub fn set_range_chunk_size(&self, size: u32) {
        self.range_chunk_size
            .store(size.clamp(1, self.range_chunk_ceiling()), Ordering::Relaxed);
    }

    /// The events of the contracts in blocks `from` to `to` (by number), one filter per contract followed through its
    /// continuation tokens (a node may answer an empty page with a token), merged in chain order: block, transaction
    /// index, event index. For final blocks only: a number names one block there. A page size the node refuses as too
    /// big is halved and the read starts again; any other refusal is returned (the caller halves the range).
    pub async fn range_events(&self, from: u64, to: u64) -> Result<Vec<RawEvent>, Error> {
        loop {
            let size = self.range_chunk_size();
            let (from_id, to_id) = (json!({ "block_number": from }), json!({ "block_number": to }));
            match self.read(&from_id, &to_id, size, Span::Range(from, to)).await {
                Err(Error::Rpc {
                    page_size_too_big: true,
                    ..
                }) if size > 1 => {
                    let halved = size / 2;
                    self.range_chunk_ceiling.fetch_min(halved, Ordering::Relaxed);
                    self.range_chunk_size.store(halved, Ordering::Relaxed);
                }
                outcome => return outcome,
            }
        }
    }

    async fn read(&self, from: &Value, to: &Value, chunk: u32, span: Span<'_>) -> Result<Vec<RawEvent>, Error> {
        let mut events = Vec::new();
        for (source, address) in &self.sources {
            let asked: Option<Vec<String>> = source
                .filtered()
                .map(|names| names.iter().map(|n| selector(n)).collect());
            let mut token: Option<String> = None;
            loop {
                let mut filter = json!({ "from_block": from, "to_block": to, "chunk_size": chunk });
                if let Some(address) = address {
                    filter["address"] = json!(address);
                }
                if let Some(asked) = &asked {
                    filter["keys"] = json!([asked]);
                }
                if let Some(token) = &token {
                    filter["continuation_token"] = json!(token);
                }
                let page = self.call("starknet_getEvents", json!({ "filter": filter })).await?;
                let Some(list) = page.get("events").and_then(Value::as_array) else {
                    return bad(format!("a page of events without its list for {}", source.name()));
                };
                for event in list {
                    events.push(Self::event(
                        event,
                        *source,
                        address.as_deref(),
                        asked.as_deref(),
                        &span,
                    )?);
                }
                // Absent, null or empty: the last page. A token that is not a string would end the read early and
                // return part of the events as all of them: a BadAnswer.
                token = match page.get("continuation_token") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(token)) if token.is_empty() => None,
                    Some(Value::String(token)) => Some(token.clone()),
                    Some(_) => {
                        return bad(format!(
                            "a continuation token that is not a string for {}",
                            source.name()
                        ));
                    }
                };
                if token.is_none() {
                    break;
                }
            }
        }
        // Stable: one contract's events keep the node's order where two positions would tie (they never do on a node).
        events.sort_by_key(|event| (event.block, event.transaction_index, event.event_index));
        Ok(events)
    }

    /// One event of a page, checked: of the span asked, of the contract asked (any for None), of a selector asked, with its
    /// position.
    fn event(
        event: &Value,
        source: Source,
        address: Option<&str>,
        asked: Option<&[String]>,
        span: &Span<'_>,
    ) -> Result<RawEvent, Error> {
        let name = source.name();
        let block = event.get("block_number").and_then(Value::as_u64);
        let block_hash = felt(event.get("block_hash"));
        let placed = match (span, block, &block_hash) {
            (Span::Block(header), Some(number), Some(hash)) => number == header.number && *hash == header.hash,
            (Span::Range(from, to), Some(number), Some(_)) => (*from..=*to).contains(&number),
            _ => false,
        };
        let (Some(block), Some(block_hash), true) = (block, block_hash, placed) else {
            let shown = block.map_or("none".into(), |n| n.to_string());
            return bad(match span {
                Span::Block(header) => format!("an event of block {shown} in the answer for block {}", header.number),
                Span::Range(from, to) => format!("an event of block {shown} in the answer for blocks {from} to {to}"),
            });
        };
        let emitter = felt(event.get("from_address"));
        let Some(emitter) = emitter.filter(|emitter| address.is_none_or(|address| address == emitter)) else {
            return bad(format!("an event of another contract in the answer for {name}"));
        };
        let keys = strings(event.get("keys"), "keys")?;
        let data = strings(event.get("data"), "data")?;
        // A node that does not honour `keys` would pass the filtered source's other events to the decoder.
        if let Some(asked) = asked {
            let first = keys.first().and_then(|key| canonical(key));
            if !first.is_some_and(|first| asked.contains(&first)) {
                return bad(format!("an event of a selector not asked in the answer for {name}"));
            }
        }
        let position = |field: &str| event.get(field).and_then(Value::as_u64);
        let (Some(transaction_index), Some(event_index)) = (position("transaction_index"), position("event_index"))
        else {
            return bad("an event without its position (JSON-RPC 0.10 is needed)");
        };
        let Some(transaction) = felt(event.get("transaction_hash")) else {
            return bad(format!("an event without its transaction in the answer for {name}"));
        };
        Ok(RawEvent {
            source,
            address: emitter,
            keys,
            data,
            transaction,
            transaction_index,
            event_index,
            block,
            block_hash,
        })
    }
}
