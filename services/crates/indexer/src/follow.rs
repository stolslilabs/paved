//! The follow loop (#1225), ported from `@paved/indexer`'s `indexer.ts` (D-130; SPK-11 section 4, rules R1 and R6), whose
//! header says each rule at length. Each step:
//! 1. reads the node's tip, then checks the stored tip against the node's block at that height, by hash AND
//!    commitments. If they differ the state is `rewinding`: the fork point is the highest stored block the node still
//!    has, and every table goes back to it in one transaction;
//! 2. checks the stored blocks not checked since they were applied, and, every `recheck_every`, the last
//!    `recheck_depth` blocks below the tip again; the highest checked block is the served one (state `ok`); then forgets
//!    the history below the kept depth, counted from the checked tip;
//! 3. applies the next blocks, up to a batch, each in one transaction, block N+1 only if N is still the node's when read
//!    again AFTER N+1's header and events (devnet gives a replacement the replaced block's hash). With `concurrency`
//!    above 1, a window of blocks is read in parallel and applied in order with the same checks. In the final zone
//!    (`Depth::L1`, at or below the last L1-accepted block) the blocks are read by range (`catch_up`).
//!
//! It halts (`halted`, for good) on an event it cannot route, a contradiction of the store, or a node that went back
//! below the kept history. A halt found while applying is permanent only if the block and its parent are still the
//! node's when read again; otherwise the step ends and the next one rewinds.

use std::collections::{BTreeSet, HashMap, VecDeque};
use std::fmt;
use std::sync::Arc;
use std::time::{Duration, Instant};

use paved_chain::Source;
use paved_chain::events::route;
use paved_chain::reader::{Chain, Header, RawEvent};
use paved_chain::rpc::BLOCK_NOT_FOUND;
use tokio::sync::watch;

use crate::decode;
use crate::store::{self, Applied, Config, Store};

/// The default widest range of a catch-up step (blocks).
pub const RANGE_SPAN: u64 = 10_000;
/// The rewinds kept in memory, the last ones.
pub const REWINDS_KEPT: usize = 20;
/// The codes of a range refusal that name another cause than the page size: never answered by a smaller page.
const NOT_A_PAGE_SIZE: [i64; 3] = [BLOCK_NOT_FOUND, -32603, -32005];
const DAY_SECONDS: u64 = 86_400;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Loading,
    Ok,
    Rewinding,
    Halted,
}

impl Status {
    pub fn name(self) -> &'static str {
        match self {
            Status::Loading => "loading",
            Status::Ok => "ok",
            Status::Rewinding => "rewinding",
            Status::Halted => "halted",
        }
    }
}

/// How much history is kept: a number of blocks below the checked tip, or down to the last L1-accepted block.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Depth {
    Blocks(u64),
    L1,
}

#[derive(Debug, Clone, Copy)]
pub struct Options {
    pub depth: Depth,
    /// Blocks applied in one step before the tip is checked again (at least 1).
    pub batch: u64,
    /// Blocks read at once above the final zone; 1 reads one block after the other.
    pub concurrency: u64,
    /// The widest range read in one step in the final zone (`Depth::L1` only); 0 reads block by block everywhere.
    pub range: u64,
    pub recheck_depth: u64,
    pub recheck_every: Duration,
}

impl Default for Options {
    fn default() -> Self {
        Options {
            depth: Depth::L1,
            batch: 100,
            concurrency: 8,
            range: RANGE_SPAN,
            recheck_depth: 10,
            recheck_every: Duration::from_secs(10),
        }
    }
}

/// Why a step stopped: a halt (permanent), or a read or a write that failed (the step is tried again).
#[derive(Debug)]
pub enum StepError {
    Halt(String),
    Chain(paved_chain::Error),
    Store(store::Error),
}

impl fmt::Display for StepError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StepError::Halt(reason) => f.write_str(reason),
            StepError::Chain(error) => error.fmt(f),
            StepError::Store(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for StepError {}

impl From<paved_chain::Error> for StepError {
    fn from(error: paved_chain::Error) -> Self {
        StepError::Chain(error)
    }
}

impl From<store::Error> for StepError {
    fn from(error: store::Error) -> Self {
        match error {
            store::Error::Halt(reason) => StepError::Halt(reason),
            other => StepError::Store(other),
        }
    }
}

type Step = Result<bool, StepError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rewind {
    pub from: i64,
    pub to: i64,
    pub duration: Duration,
}

fn short(hash: &str) -> String {
    format!("{}…", hash.get(..10).unwrap_or(hash))
}

fn day_of(header: &Header) -> u64 {
    header.timestamp / DAY_SECONDS
}

fn signed(number: u64) -> i64 {
    i64::try_from(number).unwrap_or(i64::MAX)
}

/// What the read API answers from (`api`): the state, its reason, the served block, the node's tip, and the count of
/// rewinds (an answer kept for a block is dropped at a rewind). The follow loop publishes it at every change.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Serving {
    pub status: Status,
    pub reason: String,
    pub served: Option<Header>,
    pub chain_tip: Option<u64>,
    pub rewinds: u64,
}

pub struct Indexer {
    pub status: Status,
    pub reason: String,
    /// The block every answer is read at (R6): the highest block checked after it was applied.
    pub served: Option<Header>,
    pub chain_tip: Option<u64>,
    pub blocks_applied: u64,
    pub events_applied: u64,
    pub rewind_count: u64,
    /// The last `REWINDS_KEPT` rewinds, oldest first.
    pub rewinds: VecDeque<Rewind>,
    chain: Arc<Chain>,
    store: Store,
    /// The first block read: the deployment's, or 0 with the key history.
    from: u64,
    options: Options,
    /// The widest range to read (0: never by range); `span` is the current one, halved on a refusal, doubled back.
    range: u64,
    span: u64,
    last_recheck: Option<Instant>,
    serving: watch::Sender<Serving>,
}

impl Indexer {
    /// The indexer of `store`, configured for `config` (a database built for another one is refused).
    pub fn new(chain: Chain, mut store: Store, config: &Config, options: Options) -> store::Result<Self> {
        store.configure(config)?;
        let halted = store.halted()?;
        let range = if options.depth == Depth::L1 { options.range } else { 0 };
        let status = if halted.is_some() {
            Status::Halted
        } else {
            Status::Loading
        };
        let reason = halted.unwrap_or_default();
        let (serving, _) = watch::channel(Serving {
            status,
            reason: reason.clone(),
            served: None,
            chain_tip: None,
            rewinds: 0,
        });
        Ok(Indexer {
            status,
            reason,
            served: None,
            chain_tip: None,
            blocks_applied: 0,
            events_applied: 0,
            rewind_count: 0,
            rewinds: VecDeque::new(),
            chain: Arc::new(chain),
            store,
            // The key history starts at the chain's first block: an account deployed before the game keeps its first key
            // (#1230, part 3). The game's contracts have no event before their deployment, so nothing else changes.
            from: if config.addresses.key_history { 0 } else { config.from },
            options: Options {
                batch: options.batch.max(1),
                concurrency: options.concurrency.max(1),
                ..options
            },
            range,
            span: range,
            last_recheck: None,
            serving,
        })
    }

    /// The serving state, as the follow loop changes it.
    pub fn serving(&self) -> watch::Receiver<Serving> {
        self.serving.subscribe()
    }

    fn publish(&self) {
        self.serving.send_if_modified(|serving| {
            let now = Serving {
                status: self.status,
                reason: self.reason.clone(),
                served: self.served.clone(),
                chain_tip: self.chain_tip,
                rewinds: self.rewind_count,
            };
            let changed = *serving != now;
            *serving = now;
            changed
        });
    }

    pub fn store(&self) -> &Store {
        &self.store
    }

    pub fn chain(&self) -> &Chain {
        &self.chain
    }

    fn set_status(&mut self, status: Status, reason: &str) {
        if self.status == status && self.reason == reason {
            return;
        }
        self.status = status;
        self.reason = reason.to_owned();
        self.publish();
        tracing::info!(status = status.name(), reason, "status");
    }

    /// Stops following for good: every answer is `halted`, with the reason. The halt is kept in the database, so a
    /// restart stays halted, whatever the node says then, until a human rebuilds it (`Store::open` with `rebuild`).
    pub fn halt(&mut self, reason: &str) {
        if let Err(error) = self.store.set_halted(reason) {
            tracing::error!(%error, "the halt could not be kept in the database");
        }
        self.set_status(Status::Halted, reason);
    }

    /// True when the node still has `block` (hash and commitments).
    async fn still(&self, block: &Header) -> Result<bool, StepError> {
        Ok(self
            .chain
            .header(block.number)
            .await?
            .is_some_and(|now| now.same_block(block)))
    }

    /// The highest stored block at or below `start` that the node still has, or the start's parent.
    async fn fork_point(&self, start: i64) -> Result<i64, StepError> {
        let mut number = start;
        while let Some(stored) = self.store.block(number)? {
            if self.still(&stored).await? {
                return Ok(number);
            }
            number -= 1;
        }
        match self.store.lowest()? {
            Some(lowest) if lowest.number > self.from => Err(StepError::Halt(format!(
                "the node went back below the kept history: block {} {} is not the node's",
                lowest.number,
                short(&lowest.hash)
            ))),
            _ => Ok(signed(self.from) - 1),
        }
    }

    async fn rewind(&mut self, divergent: &Header, why: String) -> Result<(), StepError> {
        self.served = None;
        self.set_status(Status::Rewinding, &why);
        self.publish();
        let fork = self.fork_point(signed(divergent.number) - 1).await?;
        let tip = self.store.tip()?.map_or(fork, |tip| signed(tip.number));
        let started = Instant::now();
        self.store.rewind(fork)?;
        let duration = started.elapsed();
        self.rewind_count += 1;
        self.publish();
        self.rewinds.push_back(Rewind {
            from: tip,
            to: fork,
            duration,
        });
        if self.rewinds.len() > REWINDS_KEPT {
            self.rewinds.pop_front();
        }
        tracing::info!(from = tip, to = fork, why, ms = duration.as_secs_f64() * 1e3, "rewind");
        Ok(())
    }

    fn gone(block: &Header) -> String {
        format!("block {} {} is no longer the node's", block.number, short(&block.hash))
    }

    /// One step; true when there is more to do right away.
    pub async fn step(&mut self) -> Step {
        if self.status == Status::Halted {
            return Ok(false);
        }
        let (tip, _) = self.chain.tip().await?;
        self.chain_tip = Some(tip);
        self.publish();
        let stored = self.store.tip()?;
        if let Some(stored) = &stored {
            if !self.still(stored).await? {
                self.rewind(stored, Self::gone(stored)).await?;
                return Ok(true);
            }
            let lowest = self.store.lowest()?.map_or(stored.number, |lowest| lowest.number);
            let mut first = self.store.checked()? + 1;
            if self
                .last_recheck
                .is_none_or(|last| last.elapsed() >= self.options.recheck_every)
            {
                first = first.min(signed(stored.number) - signed(self.options.recheck_depth));
                self.last_recheck = Some(Instant::now());
            }
            for number in first.max(signed(lowest))..signed(stored.number) {
                let Some(block) = self.store.block(number)? else {
                    continue;
                };
                if !self.still(&block).await? {
                    self.rewind(&block, Self::gone(&block)).await?;
                    return Ok(true);
                }
            }
            let advanced = self.store.checked()? < signed(stored.number);
            if advanced {
                self.store.set_checked(signed(stored.number))?;
            }
            if !self.served.as_ref().is_some_and(|served| served.same_block(stored)) {
                self.served = Some(stored.clone());
                self.set_status(Status::Ok, "");
                self.publish();
            }
            if advanced {
                self.prune(None).await?;
            }
        }
        let next = stored.as_ref().map_or(self.from, |stored| stored.number + 1);
        if next > tip {
            return Ok(false);
        }
        if self.range > 0
            && let Some(last_final) = self.chain.l1_accepted().await?
            && next <= last_final.min(tip)
        {
            return self.catch_up(stored, next, last_final.min(tip)).await;
        }
        let last = tip.min(next + self.options.batch - 1);
        if self.options.concurrency > 1 {
            return self.ahead(next, last).await;
        }
        for number in next..=last {
            let Some(block) = self.chain.header(number).await? else {
                break;
            };
            let below = self.store.tip()?;
            if below.as_ref().is_some_and(|below| block.parent != below.hash) {
                break; // the next step's checks rewind
            }
            let raws = self.chain.events(&block).await?;
            // Read after the block and its events: the parent is still the stored one.
            if let Some(below) = &below {
                if !self.still(below).await? {
                    break;
                }
                if self.store.checked()? < signed(below.number) {
                    self.store.set_checked(signed(below.number))?;
                }
            }
            if !self.apply(&block, below.as_ref(), &raws).await? {
                break;
            }
        }
        Ok(true)
    }

    /// Applies `block` on `below`; false when a halt was found but the block or its parent changed meanwhile (the next
    /// step checks again); the halt itself when both are still the node's.
    async fn apply(&mut self, block: &Header, below: Option<&Header>, raws: &[RawEvent]) -> Result<bool, StepError> {
        let outcome = match decoded(block, raws) {
            Ok(events) => self
                .store
                .apply(block, &events)
                .map(|()| events.len())
                .map_err(StepError::from),
            Err(halt) => Err(halt),
        };
        match outcome {
            Ok(count) => {
                self.blocks_applied += 1;
                self.events_applied += count as u64;
                Ok(true)
            }
            Err(StepError::Halt(reason)) => {
                let consistent = self.still(block).await?
                    && match below {
                        Some(below) => self.still(below).await?,
                        None => true,
                    };
                if consistent {
                    return Err(StepError::Halt(reason));
                }
                tracing::info!(
                    block = block.number,
                    reason,
                    "the block changed while it was applied; checking again"
                );
                Ok(false)
            }
            Err(other) => Err(other),
        }
    }

    /// Blocks `next` to `last`, `concurrency` at a time: each window's headers and events are read in parallel, then the
    /// stored tip and every block of the window but the last are read again, in parallel, after every read of the window
    /// ended; then the blocks are applied in ascending order, each only if its parent is the stored tip and was still
    /// the node's. The first block that fails a check ends the step. A read that failed is returned once the blocks
    /// before it are applied.
    async fn ahead(&mut self, mut next: u64, last: u64) -> Step {
        while next <= last {
            let end = last.min(next + self.options.concurrency - 1);
            let reads = parallel((next..=end).map(|number| {
                let chain = Arc::clone(&self.chain);
                async move {
                    match chain.header(number).await? {
                        Some(block) => {
                            let raws = chain.events(&block).await?;
                            Ok(Some((block, raws)))
                        }
                        None => Ok(None),
                    }
                }
            }))
            .await;
            // The blocks read, up to the first missing or failed one.
            let mut read = Vec::new();
            let mut failure = None;
            for result in reads {
                match result {
                    Ok(Some(entry)) => read.push(entry),
                    Ok(None) => break,
                    Err(error) => {
                        failure = Some(error);
                        break;
                    }
                }
            }
            let complete = failure.is_none() && read.len() as u64 == end - next + 1;
            // Each block's parent, read again after every read above ended: the stored tip, then the window's blocks.
            let tip = self.store.tip()?;
            let parents: Vec<Option<Header>> = std::iter::once(tip)
                .chain(
                    read.iter()
                        .take(read.len().saturating_sub(1))
                        .map(|(block, _)| Some(block.clone())),
                )
                .collect();
            let still = parallel(parents.into_iter().map(|parent| {
                let chain = Arc::clone(&self.chain);
                async move {
                    match parent {
                        Some(parent) => Ok(chain
                            .header(parent.number)
                            .await?
                            .is_some_and(|now| now.same_block(&parent))),
                        None => Ok::<_, paved_chain::Error>(true),
                    }
                }
            }))
            .await;
            for ((block, raws), still) in read.iter().zip(still) {
                let below = self.store.tip()?;
                if let Some(below) = &below {
                    if block.parent != below.hash || !still? {
                        return Ok(true); // the next step's checks rewind
                    }
                    if self.store.checked()? < signed(below.number) {
                        self.store.set_checked(signed(below.number))?;
                    }
                }
                if !self.apply(block, below.as_ref(), raws).await? {
                    return Ok(true);
                }
            }
            if let Some(error) = failure {
                return Err(error.into());
            }
            if !complete {
                return Ok(true); // a block the node does not have (yet, or any more)
            }
            next = end + 1;
        }
        Ok(true)
    }

    /// One step of the catch-up by range, in the final zone (`indexer.ts`'s `catchUp` says each rule): the events of
    /// `next` to at most `last_final` read by contract over the range, and only these blocks applied, in order: those
    /// that hold an event, the first block of a new database, the two blocks around each UTC day's end (found by a
    /// binary search on headers by time), and the range's last block. A refused range is halved at the next step and
    /// doubled back after a read that succeeds; at one block, the page size is halved instead. A halt here is permanent.
    async fn catch_up(&mut self, stored: Option<Header>, next: u64, last_final: u64) -> Step {
        let end = last_final.min(next + self.span - 1);
        let raws = match self.chain.range_events(next, end).await {
            Ok(raws) => raws,
            Err(error @ paved_chain::Error::Rpc { code, .. }) => {
                let chain = &self.chain;
                if end == next {
                    if chain.range_chunk_size() <= 1 || NOT_A_PAGE_SIZE.contains(&code) {
                        return Err(error.into());
                    }
                    chain.set_range_chunk_size(chain.range_chunk_size() / 2);
                    tracing::info!(
                        block = next,
                        code,
                        size = chain.range_chunk_size(),
                        "a range refused; smaller pages"
                    );
                    return Ok(true);
                }
                self.span = (end - next).div_ceil(2).max(1); // half of the end - next + 1 blocks, rounded down
                tracing::info!(
                    from = next,
                    to = end,
                    code,
                    span = self.span,
                    "a range refused; a narrower one"
                );
                return Ok(true);
            }
            Err(error) => return Err(error.into()),
        };
        self.span = self.range.min(self.span * 2);
        let size = self.chain.range_chunk_size().saturating_mul(2);
        self.chain.set_range_chunk_size(size);
        let mut headers = Headers {
            chain: &self.chain,
            read: HashMap::new(),
        };
        let mut wanted: BTreeSet<u64> = raws.iter().map(|raw| raw.block).collect();
        wanted.insert(end);
        let first = match &stored {
            Some(stored) => stored.clone(),
            None => {
                wanted.insert(next);
                headers.get(next).await?
            }
        };
        let edge = headers.get(end).await?;
        // The day boundaries in (first, edge]: each is the first block whose day is past its predecessor's.
        let mut low = first;
        while day_of(&low) < day_of(&edge) {
            let mut high = edge.clone();
            while high.number - low.number > 1 {
                let middle = headers.get((low.number + high.number) / 2).await?;
                if middle.timestamp < low.timestamp || middle.timestamp > high.timestamp {
                    return Err(bad(format!(
                        "block {}'s time is out of order with blocks {} and {}",
                        middle.number, low.number, high.number
                    )));
                }
                if day_of(&middle) > day_of(&low) {
                    high = middle;
                } else {
                    low = middle;
                }
            }
            wanted.insert(low.number);
            wanted.insert(high.number);
            low = high;
        }
        let mut by_block: HashMap<u64, Vec<RawEvent>> = HashMap::new();
        for raw in raws {
            by_block.entry(raw.block).or_default().push(raw);
        }
        let mut previous = stored.clone();
        for number in wanted {
            if stored.as_ref().is_some_and(|stored| number <= stored.number) {
                continue; // the stored tip, as a boundary's predecessor
            }
            let block = headers.get(number).await?;
            if let Some(previous) = &previous
                && block.timestamp < previous.timestamp
            {
                return Err(bad(format!(
                    "block {number}'s time is before block {}'s",
                    previous.number
                )));
            }
            let raws = by_block.remove(&number).unwrap_or_default();
            if raws.iter().any(|raw| raw.block_hash != block.hash) {
                return Err(bad(format!(
                    "an event of block {number} names another hash than the block's"
                )));
            }
            let events = decoded(&block, &raws)?;
            self.store.apply(&block, &events)?;
            self.events_applied += events.len() as u64;
            previous = Some(block);
        }
        self.blocks_applied += end - next + 1;
        // Final blocks need no check: the edge is the stored tip, checked, and the headers below it are forgotten.
        self.store.set_checked(signed(end))?;
        self.prune(Some(last_final)).await?;
        Ok(true)
    }

    /// Forgets the history below the floor: `depth` blocks below the indexer's own checked tip (never the node's), or,
    /// at `Depth::L1`, the last L1-accepted block (`last_final` when the step has just read it); never above the checked
    /// blocks.
    async fn prune(&mut self, last_final: Option<u64>) -> Result<(), StepError> {
        let (Some(stored), Some(lowest)) = (self.store.tip()?, self.store.lowest()?) else {
            return Ok(());
        };
        let checked = self.store.checked()?;
        let floor = match self.options.depth {
            Depth::L1 => match last_final {
                Some(n) => Some(signed(n)),
                None => self.chain.l1_accepted().await?.map(signed),
            },
            Depth::Blocks(depth) => Some(checked - signed(depth)),
        };
        // Nothing final yet: everything is kept.
        let Some(floor) = floor else { return Ok(()) };
        let floor = floor.min(signed(stored.number)).min(checked);
        if floor > signed(lowest.number) {
            self.store.prune(floor)?;
        }
        Ok(())
    }

    /// Steps until halted or `stop` turns true; waits `poll` when idle or after a failed step.
    pub async fn run(&mut self, poll: Duration, mut stop: watch::Receiver<bool>) {
        while !*stop.borrow() && self.status != Status::Halted {
            let more = match self.step().await {
                Ok(more) => more,
                Err(StepError::Halt(reason)) => {
                    self.halt(&reason);
                    break;
                }
                Err(error) => {
                    tracing::warn!(%error, "step failed");
                    false
                }
            };
            if !more {
                tokio::select! {
                    () = tokio::time::sleep(poll.max(Duration::from_millis(1))) => {}
                    _ = stop.wait_for(|stop| *stop) => {}
                }
            }
        }
    }

    /// Steps until idle or halted, as `run` does with no wait: the tests' and the differential harness's loop. An error
    /// other than a halt is returned.
    pub async fn settle(&mut self) -> Result<(), StepError> {
        loop {
            match self.step().await {
                Ok(true) => {}
                Ok(false) => return Ok(()),
                Err(StepError::Halt(reason)) => {
                    self.halt(&reason);
                    return Ok(());
                }
                Err(error) => return Err(error),
            }
        }
    }
}

fn bad(text: String) -> StepError {
    StepError::Chain(paved_chain::Error::BadAnswer(text))
}

/// The events of `raws` that a table reads, routed; a halt for one that cannot be.
fn decoded(block: &Header, raws: &[RawEvent]) -> Result<Vec<Applied>, StepError> {
    let mut events = Vec::with_capacity(raws.len());
    for raw in raws {
        let routed = route(raw.source, raw.keys.first().map(String::as_str)).map_err(|error| error.to_string());
        let checked = routed.and_then(|event| match event {
            Some(event) => decode::check(event, &raw.keys, &raw.data)
                .map(|indexed| indexed.then_some(event))
                .map_err(|error| error.to_string()),
            None => Ok(None), // known, not indexed (or a Tutorial token's mint)
        });
        match checked {
            Ok(Some(event)) => events.push(Applied {
                raw: raw.clone(),
                event,
            }),
            Ok(None) => {}
            // Any contract may emit an event of these names: one not of OpenZeppelin's shape is not an account's key.
            Err(_) if raw.source == Source::Accounts => {}
            Err(error) => {
                return Err(StepError::Halt(format!(
                    "undecodable event of {} in block {} (transaction {}, event {}): {error}",
                    raw.source.name(),
                    block.number,
                    raw.transaction_index,
                    raw.event_index
                )));
            }
        }
    }
    Ok(events)
}

/// The headers of a catch-up step, each read once; a final block the node does not have is a bad answer.
struct Headers<'a> {
    chain: &'a Chain,
    read: HashMap<u64, Header>,
}

impl Headers<'_> {
    async fn get(&mut self, number: u64) -> Result<Header, StepError> {
        if let Some(found) = self.read.get(&number) {
            return Ok(found.clone());
        }
        let found = self
            .chain
            .header(number)
            .await?
            .ok_or_else(|| bad(format!("the final block {number} is not the node's")))?;
        self.read.insert(number, found.clone());
        Ok(found)
    }
}

/// Runs the futures at once (each on the runtime) and gives their outcomes in their order, every one awaited.
async fn parallel<T, F>(futures: impl Iterator<Item = F>) -> Vec<Result<T, paved_chain::Error>>
where
    T: Send + 'static,
    F: Future<Output = Result<T, paved_chain::Error>> + Send + 'static,
{
    let handles: Vec<_> = futures.map(tokio::spawn).collect();
    let mut outcomes = Vec::with_capacity(handles.len());
    for handle in handles {
        outcomes.push(handle.await.unwrap_or_else(|_| {
            Err(paved_chain::Error::Transport {
                method: "a parallel read",
                kind: "task",
            })
        }));
    }
    outcomes
}
