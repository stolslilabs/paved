//! Players' display names (N1), ported from `@paved/indexer`'s `names.ts`. A Cartridge Controller account has a
//! username, which a public read-only lookup returns. The indexer looks addresses up in the background, keeps the answers
//! in its database (the `names` table) and adds them to the player rows from that cache only: null until resolved. A
//! name is display data: never an identity, never read on the rewind or decode path, and a rebuild may drop it.
//!
//! The endpoint is undocumented: `POST <url>` with `{"addresses": [...]}`. Its answer is tolerated, not trusted
//! (`parse_lookup`). The resolver makes at most one request at a time, at most one every `min_interval`, of at most
//! `max_batch` addresses; a failure doubles the wait. Each batch it writes bumps `generation`: the API's answer cache
//! drops its answers then, so a name that arrives between two blocks is served at once, as the TypeScript server adds
//! names after its cache.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::Value;
use tokio::sync::watch;

use crate::api::Failure;

pub const DEFAULT_NAMES_URL: &str = "https://api.cartridge.gg/lookup";
/// The networks whose addresses may be sent to the lookup without `--names`.
pub const PUBLIC_NETWORKS: &[&str] = &["sepolia", "mainnet"];

/// The resolver's limits, in milliseconds (`names.ts`'s constants by default).
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    /// A found username stays this long before it is looked up again (it is shown meanwhile).
    pub ttl: i64,
    /// "No username" is remembered a shorter time: an account may be created after the first look.
    pub no_name_ttl: i64,
    /// At most this many addresses in one request.
    pub max_batch: usize,
    /// At most one request this often.
    pub min_interval: f64,
    /// A request that has not answered by then is abandoned.
    pub timeout: u64,
    /// After a failure the next request waits this long, doubled at each consecutive failure, at most `max_backoff`.
    pub backoff: f64,
    pub max_backoff: f64,
    /// Addresses waiting for a request, at most; past it new ones are not queued (the next read sees them again).
    pub max_pending: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Limits {
            ttl: 24 * 3600 * 1000,
            no_name_ttl: 3600 * 1000,
            max_batch: 50,
            min_interval: 5000.0,
            timeout: 5000,
            backoff: 30_000.0,
            max_backoff: 15.0 * 60.0 * 1000.0,
            max_pending: 2000,
        }
    }
}

/// A longer username is not a username (in UTF-16 units, as JavaScript counts).
const MAX_NAME_LENGTH: usize = 64;

thread_local! {
    /// The players `Resolver::read` was asked for on this thread, while `asked` records them.
    static ASKED: std::cell::RefCell<Option<Vec<String>>> = const { std::cell::RefCell::new(None) };
}

/// Runs `read` (a synchronous read of an answer), with the players whose cached names it asked the resolver for: an
/// answer kept in the cache asks for them again at each hit (`Resolver::touch`).
pub fn asked<T>(read: impl FnOnce() -> T) -> (T, Vec<String>) {
    let before = ASKED.with_borrow_mut(|asked| asked.replace(Vec::new()));
    let out = read();
    let asked = ASKED
        .with_borrow_mut(|asked| std::mem::replace(asked, before))
        .unwrap_or_default();
    (out, asked)
}

/// Whether the lookup runs: on for a known public network only (it fails closed), off with `--no-names`, forced on
/// with `--names`.
pub fn names_enabled(network: &str, no_names: bool, names: bool) -> bool {
    !no_names && (names || PUBLIC_NETWORKS.contains(&network))
}

/// An address in its padded form (`0x` and 64 lowercase hex digits), or None when it is not one.
fn address_of(value: &Value) -> Option<String> {
    let digits = value.as_str()?.strip_prefix("0x")?;
    if digits.is_empty() || digits.len() > 64 || !digits.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let digits = digits.trim_start_matches('0').to_ascii_lowercase();
    Some(format!("0x{digits:0>64}"))
}

fn name_of(value: Option<&Value>) -> Option<String> {
    let name: String = value?
        .as_str()?
        .chars()
        .filter(|c| !matches!(*c, '\u{0}'..='\u{1f}' | '\u{7f}'))
        .collect();
    let name = name.trim();
    (!name.is_empty() && name.encode_utf16().count() <= MAX_NAME_LENGTH).then(|| name.to_owned())
}

/// `a ?? b` of two keys of a JSON object: the first present and not null.
fn either<'a>(item: &'a Value, a: &str, b: &str) -> Option<&'a Value> {
    item.get(a).filter(|v| !v.is_null()).or_else(|| item.get(b))
}

/// Reads an answer of the lookup for `requested` (padded addresses). Accepted: `{results: [...]}` or a bare array; an
/// item is `{name}` or `{username}`, with its address in `address` (or `addr`, or a list `addresses`) when the service
/// says it, null or a non-object for "none". Without addresses the items map by position, which needs as many items as
/// addresses asked; an empty list means nobody was found. Anything else is refused: a name given to the wrong address is
/// worse than none.
pub fn parse_lookup(body: &Value, requested: &[String]) -> Result<HashMap<String, String>, String> {
    let results = match body {
        Value::Array(items) => items,
        Value::Object(object) => match object.get("results") {
            Some(Value::Array(items)) => items,
            _ => return Err("the answer has no results list".into()),
        },
        _ => return Err("the answer has no results list".into()),
    };
    let mut found = HashMap::new();
    if results.is_empty() {
        return Ok(found);
    }
    let asked: HashSet<&String> = requested.iter().collect();
    // An object, as JavaScript's `typeof item === "object"` (a list is one, with no such keys).
    let objects: Vec<Option<&Value>> = results
        .iter()
        .map(|item| matches!(item, Value::Object(_) | Value::Array(_)).then_some(item))
        .collect();
    let addressed = objects.iter().flatten().any(|item| {
        ["addresses", "address", "addr"]
            .iter()
            .any(|key| item.get(key).is_some())
    });
    if addressed {
        for item in objects.into_iter().flatten() {
            let Some(name) = name_of(either(item, "name", "username")) else {
                continue;
            };
            let addresses = match item.get("addresses") {
                Some(Value::Array(list)) => list.iter().collect(),
                _ => vec![either(item, "address", "addr").unwrap_or(&Value::Null)],
            };
            for address in addresses.into_iter().filter_map(address_of) {
                // An address that was not asked is ignored, never trusted.
                if asked.contains(&address) {
                    found.insert(address, name.clone());
                }
            }
        }
        return Ok(found);
    }
    if results.len() != requested.len() {
        return Err(format!(
            "{} results without addresses for {} addresses asked",
            results.len(),
            requested.len()
        ));
    }
    for (item, address) in objects.into_iter().zip(requested) {
        if let Some(name) = item.and_then(|item| name_of(either(item, "name", "username"))) {
            found.insert(address.clone(), name);
        }
    }
    Ok(found)
}

/// The found names by address of one request; an address missing from the map has no username.
pub type Found = Result<HashMap<String, String>, String>;
pub type Lookup = Arc<dyn Fn(Vec<String>) -> Pin<Box<dyn Future<Output = Found> + Send>> + Send + Sync>;

/// The real lookup: one POST to `url`, bounded by `timeout`.
pub fn cartridge_lookup(url: &str, timeout: Duration) -> Result<Lookup, String> {
    let url = reqwest::Url::parse(url)
        .ok()
        .filter(|u| matches!(u.scheme(), "http" | "https"))
        .ok_or("the names URL is not an http(s) URL")?;
    let client = reqwest::Client::builder()
        .timeout(timeout)
        .build()
        .map_err(|_| "the HTTP client could not be built".to_string())?;
    Ok(Arc::new(move |addresses: Vec<String>| {
        let (client, url) = (client.clone(), url.clone());
        Box::pin(async move {
            let body = serde_json::json!({ "addresses": addresses }).to_string();
            let response = client
                .post(url)
                .header(reqwest::header::CONTENT_TYPE, "application/json")
                .body(body)
                .send()
                .await
                .map_err(|e| if e.is_timeout() { "timeout" } else { "no answer" }.to_string())?;
            if !response.status().is_success() {
                return Err(format!("HTTP {}", response.status().as_u16()));
            }
            let bytes = response.bytes().await.map_err(|_| "the answer was cut".to_string())?;
            let body: Value = serde_json::from_slice(&bytes).map_err(|_| "the answer is not JSON".to_string())?;
            parse_lookup(&body, &addresses)
        })
    }))
}

struct State {
    /// The addresses waiting, in the order they were queued.
    pending: Vec<String>,
    queued: HashSet<String>,
    /// The addresses of the request in flight: a read does not queue them again before the answer lands.
    asking: HashSet<String>,
    in_flight: bool,
    next_at: f64,
    failures: u32,
}

/// The wall clock in milliseconds (the TTLs), and a monotonic one (the budget); a test sets its own.
pub struct Clocks {
    pub now: Box<dyn Fn() -> i64 + Send + Sync>,
    pub mono: Box<dyn Fn() -> f64 + Send + Sync>,
}

impl Default for Clocks {
    fn default() -> Self {
        let start = Instant::now();
        Clocks {
            now: Box::new(|| {
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
            }),
            mono: Box::new(move || start.elapsed().as_secs_f64() * 1e3),
        }
    }
}

/// The cache and the background lookup. `read` answers from the cache alone, never waits, and queues the addresses
/// unknown or stale; `flush` makes at most one request when the budget allows, and never fails.
pub struct Resolver {
    state: Mutex<State>,
    /// The connection the names are written with (the follow loop writes the chain's tables with its own).
    writer: Mutex<Connection>,
    lookup: Lookup,
    limits: Limits,
    clocks: Clocks,
    generation: AtomicU64,
    requests: AtomicU64,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Resolver {
    pub fn new(writer: Connection, lookup: Lookup, limits: Limits, clocks: Clocks) -> Resolver {
        Resolver {
            state: Mutex::new(State {
                pending: Vec::new(),
                queued: HashSet::new(),
                asking: HashSet::new(),
                in_flight: false,
                next_at: f64::NEG_INFINITY,
                failures: 0,
            }),
            writer: Mutex::new(writer),
            lookup,
            limits: Limits {
                max_batch: limits.max_batch.max(1),
                ..limits
            },
            clocks,
            generation: AtomicU64::new(0),
            requests: AtomicU64::new(0),
        }
    }

    /// The count of batches written: an answer kept from before the last one may lack a name.
    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }

    /// The requests made.
    pub fn requests(&self) -> u64 {
        self.requests.load(Ordering::SeqCst)
    }

    /// The addresses waiting for a request.
    pub fn queued(&self) -> usize {
        lock(&self.state).pending.len()
    }

    /// Asks for the cached names of `ids` again, for an answer kept with them: queues those unknown, stale, or whose
    /// lookup failed, as `read` does.
    pub fn touch(&self, db: &Connection, ids: &[String]) -> Result<(), Failure> {
        for id in ids {
            self.read(db, id)?;
        }
        Ok(())
    }

    /// The cached name of `id` (padded), read with `db`: a found name whatever its age (it is refreshed in the background
    /// once stale), else None. Queues it when unknown or stale. No network.
    pub fn read(&self, db: &Connection, id: &str) -> Result<Option<String>, Failure> {
        let row: Option<(Option<String>, i64)> = db
            .prepare_cached("SELECT name, checked_at FROM names WHERE address = ?")?
            .query_row([id], |row| Ok((row.get(0)?, row.get(1)?)))
            .optional()?;
        let stale = match &row {
            None => true,
            Some((name, checked_at)) => {
                let ttl = if name.is_some() {
                    self.limits.ttl
                } else {
                    self.limits.no_name_ttl
                };
                (self.clocks.now)().saturating_sub(*checked_at) >= ttl
            }
        };
        ASKED.with_borrow_mut(|asked| {
            if let Some(asked) = asked {
                asked.push(id.to_owned());
            }
        });
        let mut state = lock(&self.state);
        if stale
            && !state.asking.contains(id)
            && state.pending.len() < self.limits.max_pending
            && state.queued.insert(id.to_owned())
        {
            state.pending.push(id.to_owned());
        }
        Ok(row.and_then(|(name, _)| name))
    }

    /// Makes the next request if one is due and the budget allows; a failure, a timeout or an unreadable answer leaves
    /// the cache as it was and delays the next request.
    pub async fn flush(&self) {
        let batch = {
            let mut state = lock(&self.state);
            let mono = (self.clocks.mono)();
            if state.in_flight || state.pending.is_empty() || mono < state.next_at {
                return;
            }
            let take = state.pending.len().min(self.limits.max_batch);
            let batch: Vec<String> = state.pending.drain(..take).collect();
            for id in &batch {
                state.queued.remove(id);
                state.asking.insert(id.clone());
            }
            state.in_flight = true;
            state.next_at = mono + self.limits.min_interval;
            batch
        };
        self.requests.fetch_add(1, Ordering::SeqCst);
        let timeout = Duration::from_millis(self.limits.timeout);
        let outcome = match tokio::time::timeout(timeout, (self.lookup)(batch.clone())).await {
            Ok(Ok(found)) => self.write(&batch, &found),
            Ok(Err(error)) => Err(error),
            Err(_) => Err(format!("no answer in {} ms", self.limits.timeout)),
        };
        let mut state = lock(&self.state);
        match outcome {
            Ok(()) => {
                state.failures = 0;
                self.generation.fetch_add(1, Ordering::SeqCst);
            }
            Err(error) => {
                state.failures += 1;
                let wait = (self.limits.backoff * 2f64.powi(state.failures as i32 - 1)).min(self.limits.max_backoff);
                state.next_at = state.next_at.max((self.clocks.mono)() + wait);
                tracing::warn!(
                    "name lookup failed ({error}); next try in {} s",
                    (wait / 1000.0).round()
                );
            }
        }
        state.in_flight = false;
        state.asking.clear();
    }

    fn write(&self, batch: &[String], found: &HashMap<String, String>) -> Result<(), String> {
        let now = (self.clocks.now)();
        let mut db = lock(&self.writer);
        let write = |db: &mut Connection| -> rusqlite::Result<()> {
            let tx = db.transaction()?;
            {
                let mut put = tx.prepare_cached(
                    "INSERT INTO names (address, name, checked_at) VALUES (?, ?, ?)
                     ON CONFLICT (address) DO UPDATE SET name = excluded.name, checked_at = excluded.checked_at",
                )?;
                for id in batch {
                    put.execute(params![id, found.get(id), now])?;
                }
            }
            tx.commit()
        };
        write(&mut db).map_err(|e| e.to_string())
    }

    /// Flushes every second until `stop` turns true.
    pub async fn run(self: Arc<Self>, mut stop: watch::Receiver<bool>) {
        let mut every = tokio::time::interval(Duration::from_secs(1));
        loop {
            tokio::select! {
                _ = every.tick() => {}
                _ = stop.wait_for(|stop| *stop) => return,
            }
            self.flush().await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn id(n: u64) -> String {
        format!("0x{n:064x}")
    }

    fn parse(body: Value, asked: &[String]) -> Vec<(String, String)> {
        let mut found: Vec<_> = parse_lookup(&body, asked).unwrap().into_iter().collect();
        found.sort();
        found
    }

    #[test]
    fn an_answer_is_read_as_names_ts_reads_it() {
        let asked = [id(1), id(2)];
        // An empty list is nobody.
        assert!(parse(json!({ "results": [] }), &asked).is_empty());
        assert!(parse(json!([]), &asked).is_empty());
        // Items with addresses map by address, padded or not, in any order.
        let body =
            json!({ "results": [{ "address": "0x2", "username": "bob" }, { "address": id(1), "name": "alice" }] });
        assert_eq!(parse(body, &asked), [(id(1), "alice".into()), (id(2), "bob".into())]);
        // The observed hit: {username, addresses: [unpadded]}; only the addresses asked are taken.
        let body = json!({ "results": [{ "username": "x", "addresses": ["0x1", "0x9"] }] });
        assert_eq!(parse(body, &asked), [(id(1), "x".into())]);
        // An address that was not asked is ignored.
        assert!(parse(json!({ "results": [{ "address": id(9), "name": "m" }] }), &asked).is_empty());
        // Without addresses, by position when as many as asked; null is none.
        assert_eq!(
            parse(json!([{ "username": "alice" }, null]), &asked),
            [(id(1), "alice".into())]
        );
        assert!(parse_lookup(&json!({ "results": [{ "name": "alice" }] }), &asked).is_err());
        // No results list.
        assert!(parse_lookup(&json!({ "error": "x" }), &asked).is_err());
        assert!(parse_lookup(&json!("ok"), &asked).is_err());
        // Names are cleaned: control characters, blank, too long, not a text.
        let body = json!([{ "address": id(1), "name": " al\u{0}ice\n" }, { "address": id(2), "name": "x".repeat(65) }]);
        assert_eq!(parse(body, &asked), [(id(1), "alice".into())]);
        assert!(
            parse(
                json!([{ "address": id(1), "name": "  " }, { "address": id(2), "name": 7 }]),
                &asked
            )
            .is_empty()
        );
    }

    #[test]
    fn the_lookup_runs_on_public_networks_only_unless_told() {
        assert!(names_enabled("sepolia", false, false));
        assert!(names_enabled("mainnet", false, false));
        assert!(!names_enabled("devnet", false, false));
        assert!(!names_enabled("", false, false));
        assert!(names_enabled("", false, true));
        assert!(!names_enabled("sepolia", true, false));
        assert!(!names_enabled("devnet", true, true));
    }

    type Calls = Arc<Mutex<Vec<Vec<String>>>>;
    /// The test's clocks: wall and monotonic milliseconds.
    type Clock = Arc<Mutex<(i64, f64)>>;

    /// A resolver over a database in memory, a lookup that knows `known` (or fails) and clocks the test moves.
    fn setup(known: &[(String, &str)], fail: bool) -> (Arc<Resolver>, Connection, Calls, Clock) {
        let path = format!("file:names-{}?mode=memory&cache=shared", rand_name());
        let open = || Connection::open(&path).unwrap();
        let db = open();
        db.execute_batch("CREATE TABLE names (address TEXT PRIMARY KEY, name TEXT, checked_at INTEGER NOT NULL)")
            .unwrap();
        let calls: Calls = Arc::default();
        let known: HashMap<String, String> = known.iter().map(|(a, n)| (a.clone(), (*n).to_owned())).collect();
        let seen = calls.clone();
        let lookup: Lookup = Arc::new(move |addresses: Vec<String>| {
            lock(&seen).push(addresses.clone());
            let found = addresses
                .iter()
                .filter_map(|a| known.get(a).map(|n| (a.clone(), n.clone())))
                .collect();
            Box::pin(async move { if fail { Err("HTTP 500".into()) } else { Ok(found) } })
        });
        let clock = Arc::new(Mutex::new((1_000_000i64, 0f64)));
        let (wall, mono) = (clock.clone(), clock.clone());
        let clocks = Clocks {
            now: Box::new(move || lock(&wall).0),
            mono: Box::new(move || lock(&mono).1),
        };
        let resolver = Arc::new(Resolver::new(open(), lookup, Limits::default(), clocks));
        (resolver, db, calls, clock)
    }

    fn rand_name() -> u64 {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        NEXT.fetch_add(1, Ordering::SeqCst)
    }

    fn advance(clock: &Mutex<(i64, f64)>, ms: i64) {
        let mut c = lock(clock);
        c.0 += ms;
        c.1 += ms as f64;
    }

    #[tokio::test]
    async fn names_are_read_from_the_cache_and_looked_up_in_the_background() {
        let (resolver, db, calls, clock) = setup(&[(id(1), "alice")], false);
        // The cache only: null for the unknown, which it queues once; nothing is fetched.
        assert_eq!(resolver.read(&db, &id(1)).unwrap(), None);
        assert_eq!(resolver.read(&db, &id(1)).unwrap(), None);
        assert_eq!(resolver.read(&db, &id(2)).unwrap(), None);
        assert_eq!((resolver.queued(), lock(&calls).len()), (2, 0));
        // One batch, then the names are served; "no username" is cached too.
        resolver.flush().await;
        assert_eq!(*lock(&calls), [vec![id(1), id(2)]]);
        assert_eq!(resolver.generation(), 1);
        assert_eq!(resolver.read(&db, &id(1)).unwrap().as_deref(), Some("alice"));
        assert_eq!(resolver.read(&db, &id(2)).unwrap(), None);
        assert_eq!(resolver.queued(), 0);
        // "No username" is looked up again after its shorter TTL; a name is shown stale and looked up after its TTL.
        advance(&clock, 3600 * 1000);
        resolver.read(&db, &id(2)).unwrap();
        resolver.read(&db, &id(1)).unwrap();
        assert_eq!(resolver.queued(), 1);
        advance(&clock, 24 * 3600 * 1000);
        assert_eq!(resolver.read(&db, &id(1)).unwrap().as_deref(), Some("alice"));
        assert_eq!(resolver.queued(), 2);
    }

    #[tokio::test]
    async fn the_budget_is_one_batch_per_interval_and_a_failure_backs_off() {
        let (resolver, db, calls, clock) = setup(&[], false);
        for n in 0..60 {
            resolver.read(&db, &id(n)).unwrap();
        }
        resolver.flush().await;
        resolver.flush().await;
        assert_eq!(lock(&calls).len(), 1);
        assert_eq!(lock(&calls)[0].len(), 50);
        advance(&clock, 5000);
        resolver.flush().await;
        assert_eq!(lock(&calls).len(), 2);

        let (resolver, db, calls, clock) = setup(&[], true);
        resolver.read(&db, &id(1)).unwrap();
        resolver.flush().await;
        assert_eq!(resolver.generation(), 0);
        // The address goes back to the next read's queue; the next request waits 30 s, then 60 s.
        resolver.read(&db, &id(1)).unwrap();
        advance(&clock, 29_999);
        resolver.flush().await;
        assert_eq!(lock(&calls).len(), 1);
        advance(&clock, 1);
        resolver.flush().await;
        assert_eq!(lock(&calls).len(), 2);
        resolver.read(&db, &id(1)).unwrap();
        advance(&clock, 59_999);
        resolver.flush().await;
        assert_eq!(lock(&calls).len(), 2);
        advance(&clock, 1);
        resolver.flush().await;
        assert_eq!(lock(&calls).len(), 3);
    }
}
