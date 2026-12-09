//! The read API (#1226), ported from `@paved/indexer`'s `server.ts`, whose header states its rules (R1, R2, R6): `GET
//! /v1/...` only; in the states `loading`, `rewinding` and `halted` every route answers 503 with the state (and the
//! reason), never rows; every answer, errors included, carries `head`, the served block (null while none is); an answer
//! is kept for the served block only. Every parameter is checked before anything is read: an unknown route is 404, a
//! missing, unknown, repeated or malformed parameter 400. A target that is not a path is 400, a method other than GET
//! 405, a failure while answering 500. A request whose `Origin` is allowed is answered with
//! `access-control-allow-origin`; each client address has a token bucket (`ratelimit`).
//!
//! The bodies are written key by key in the TypeScript server's order, so both give the same bytes: the golden answers of
//! `tests/differential/api/` hold the TypeScript server's, and `tests/api.rs` asks this one the same.
//!
//! The routes: `GET /v1/head` here, the player's in `players`, the tournament, catalogue, definitions, names and game
//! routes in `routes`.

use std::collections::{HashMap, HashSet, VecDeque};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use axum::Router;
use axum::body::Body;
use axum::extract::{ConnectInfo, Request, State};
use axum::http::{HeaderMap, HeaderValue, Method, StatusCode, header};
use axum::response::Response;
use paved_chain::reader::Header;
use rusqlite::Connection;
use serde_json::json;
use tokio::sync::watch;

use crate::follow::{Serving, Status};
use crate::names::Resolver;
use crate::queries;
use crate::ratelimit::{RateLimiter, Verdict, client_address};

pub const API_VERSION: u32 = 1;

/// How the server is set up: the allowed origins, the rate limit (`rate` 0: none).
#[derive(Debug, Clone)]
pub struct Options {
    pub allowed_origins: Vec<String>,
    pub rate: f64,
    pub burst: f64,
}

/// An answer: its status and its JSON body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Answer {
    pub code: u16,
    pub body: String,
}

/// What a client sent wrong (400), in the TypeScript server's words.
#[derive(Debug)]
pub struct BadRequest(pub String);

/// What stops an answer: a failure while answering (500), or the one row a route names missing (404, never kept).
#[derive(Debug)]
pub enum Failure {
    Internal(String),
    NotFound(&'static str),
}

impl From<rusqlite::Error> for Failure {
    fn from(error: rusqlite::Error) -> Self {
        Failure::Internal(error.to_string())
    }
}

impl From<serde_json::Error> for Failure {
    fn from(error: serde_json::Error) -> Self {
        Failure::Internal(error.to_string())
    }
}

/// The served block as the API names it, or null.
fn head_of(served: Option<&Header>) -> String {
    match served {
        Some(h) => format!(
            r#"{{"number":{},"hash":{},"timestamp":{}}}"#,
            h.number,
            json!(h.hash),
            h.timestamp
        ),
        None => "null".into(),
    }
}

/// An error answer: `status` error, the error, the serving state and the served head.
fn refusal(serving: &Serving, code: u16, error: &str) -> Answer {
    Answer {
        code,
        body: format!(
            r#"{{"version":{API_VERSION},"status":"error","error":{},"state":"{}","head":{}}}"#,
            json!(error),
            serving.status.name(),
            head_of(serving.served.as_ref())
        ),
    }
}

/// The 503 of a state that is not `ok`: the state as `status`, its reason when there is one.
fn unavailable(serving: &Serving) -> Answer {
    let reason = if serving.reason.is_empty() {
        String::new()
    } else {
        format!(r#","reason":{}"#, json!(serving.reason))
    };
    Answer {
        code: 503,
        body: format!(
            r#"{{"version":{API_VERSION},"status":"{}"{reason},"head":{}}}"#,
            serving.status.name(),
            head_of(serving.served.as_ref())
        ),
    }
}

// --- the target and its parameters ------------------------------------------------------------------

/// The path and the query of a request target, as the TypeScript server reads it: `new URL(target, "http://indexer")`,
/// the WHATWG URL parser, which the `url` crate implements (dot segments, `%2e`, backslashes, a `//host` start read as
/// an authority, hosts checked). None when it is not a path: a target that does not start with `/`, or one the parser
/// refuses.
pub fn parse_target(raw: &str) -> Option<(String, String)> {
    if !raw.starts_with('/') {
        return None;
    }
    // A second slash (`\\` is one) makes it scheme-relative: the URL standard reads it as `http:` and the target, which
    // the crate's `join` gets wrong for three slashes or more (it refuses `///indexer/v1/head`, Node reads it).
    let url = if raw[1..].starts_with(['/', '\\']) {
        let absolute = format!("http:{raw}");
        url::Url::parse(&absolute)
            .ok()
            .or_else(|| url::Url::parse(&unpunycoded(&absolute)?).ok())?
    } else {
        url::Url::parse("http://indexer").ok()?.join(raw).ok()?
    };
    Some((url.path().to_owned(), url.query().unwrap_or_default().to_owned()))
}

/// `absolute` with every `xn--` of its host (any case, also percent-encoded) made `xn-z`, when the host is ASCII once
/// decoded: Node keeps an ASCII host as it is, where the crate decodes an `xn--` label and refuses one that is
/// not punycode (a host with other characters is decoded by both). The host is dropped; only its validity counts.
fn unpunycoded(absolute: &str) -> Option<String> {
    let after = absolute.get("http:".len()..)?;
    let start = absolute.len() - after.trim_start_matches(['/', '\\']).len();
    let end = absolute[start..]
        .find(['/', '\\', '?', '#'])
        .map_or(absolute.len(), |n| start + n);
    // The host and its port: after the last `@` (the credentials before it are not part of the host, whatever they hold).
    let start = absolute[start..end].rfind('@').map_or(start, |at| start + at + 1);
    let authority = &absolute[start..end];
    if !percent_encoding::percent_decode_str(authority).all(|byte| byte.is_ascii()) {
        return None;
    }
    // The escapes of letters, digits, `-` and `.` decoded (the standard decodes them too): the structure stays.
    let mut plain = String::with_capacity(authority.len());
    let mut chars = authority.char_indices();
    while let Some((at, c)) = chars.next() {
        let decoded = (c == '%')
            .then(|| authority.get(at + 1..at + 3))
            .flatten()
            .and_then(|hex| u8::from_str_radix(hex, 16).ok())
            .filter(|byte| byte.is_ascii_alphanumeric() || *byte == b'-' || *byte == b'.');
        match decoded {
            Some(byte) => {
                plain.push(char::from(byte));
                chars.nth(1);
            }
            None => plain.push(c),
        }
    }
    let mut out = String::with_capacity(plain.len());
    let mut rest = plain.as_str();
    while let Some(at) = rest.to_ascii_lowercase().find("xn--") {
        out.push_str(&rest[..at + 3]);
        out.push('z');
        rest = &rest[at + 4..];
    }
    out.push_str(rest);
    Some(format!("{}{out}{}", &absolute[..start], &absolute[end..]))
}

/// The parameters of `query`: only the allowed names, each at most once, the required ones present.
pub fn parameters(query: &str, required: &[&str], optional: &[&str]) -> Result<HashMap<String, String>, BadRequest> {
    let mut found = HashMap::new();
    for (name, value) in form_urlencoded::parse(query.as_bytes()) {
        if !required.contains(&name.as_ref()) && !optional.contains(&name.as_ref()) {
            return Err(BadRequest(format!("unknown parameter {name}")));
        }
        if found.contains_key(name.as_ref()) {
            return Err(BadRequest(format!("parameter {name} given twice")));
        }
        found.insert(name.into_owned(), value.into_owned());
    }
    for name in required {
        if !found.contains_key(*name) {
            return Err(BadRequest(format!("parameter {name} is required")));
        }
    }
    Ok(found)
}

/// A read made as of the served block: the rows of an answer, a JSON object. With the names' resolver (`names`), a player
/// row's name falls back on the player's Cartridge username.
pub type Read = Box<dyn FnOnce(&Connection, &Header, Option<&Resolver>) -> Result<String, Failure> + Send>;

/// A whole number in `[min, max]`, decimal, without sign or leading zeros (at most 16 digits, read as a JavaScript
/// number is).
pub fn integer(value: Option<&str>, name: &str, min: u64, max: u64) -> Result<u64, BadRequest> {
    let whole = |v: &str| {
        v == "0" || ((1..=16).contains(&v.len()) && !v.starts_with('0') && v.bytes().all(|b| b.is_ascii_digit()))
    };
    let Some(value) = value.filter(|v| whole(v)) else {
        return Err(BadRequest(format!("{name} must be a whole number")));
    };
    let number = js_number(value);
    if number < min || number > max {
        return Err(BadRequest(format!("{name} must be from {min} to {max}")));
    }
    Ok(number)
}

/// A decimal string of at most 16 digits as `Number` reads it: above 2^53 it is rounded to a double.
pub fn js_number(digits: &str) -> u64 {
    digits.parse::<f64>().map_or(0, |n| n as u64)
}

/// Page sizes: the default, and the cap.
pub const LIMIT_DEFAULT: u64 = 20;
pub const LIMIT_MAX: u64 = 100;

/// The `limit` of a page: 20 when not given.
pub fn limit_of(value: Option<&str>) -> Result<u64, BadRequest> {
    value.map_or(Ok(LIMIT_DEFAULT), |v| integer(Some(v), "limit", 1, LIMIT_MAX))
}

/// The read of a route other than `/v1/head`, its parameters checked; None when there is no such route: the player's
/// routes (`players`), the others (`routes`).
fn route(path: &str, query: &str) -> Result<Option<Read>, BadRequest> {
    let parts: Vec<&str> = path.split('/').collect();
    match parts.as_slice() {
        ["", "v1", "trial", ..] | ["", "v1", "players", _, "trial", ..] => crate::trial::route(&parts, query),
        ["", "v1", "puzzle", ..] | ["", "v1", "players", _, "puzzle", ..] => crate::puzzle::route(&parts, query),
        ["", "v1", "tournament", ..] => crate::tournament::route(&parts, query),
        ["", "v1", "expedition", ..] => crate::expedition::route(&parts, query),
        ["", "v1", "masterpiece", ..] => crate::masterpiece::route(&parts, query),
        ["", "v1", "colossus", ..] => crate::colossus::route(&parts, query),
        ["", "v1", "joust", ..] => crate::joust::route(&parts, query),
        ["", "v1", "players", _, "records"] => crate::records::route(&parts, query),
        ["", "v1", "players", ..] => crate::players::route(&parts, query),
        ["", "v1", "guilds", ..] => crate::guild_routes::route(&parts, query),
        ["", "v1", "ranking", ..] => crate::ranking::route(&parts, query),
        ["", "v1", "accounts", ..] => crate::keys::route(&parts, query),
        ["", "v1", ..] => crate::routes::route(&parts, query),
        _ => Ok(None),
    }
}

// --- R6: answers kept for the served block ------------------------------------------------------------

/// The rows of the answers read at one served block, by target; emptied when another block is served, at every
/// rewind, and when the names' resolver writes names (the TypeScript server adds names after its cache). Bounded by the length of their JSON (in UTF-16 units, as the TypeScript cache counts it): `max_bytes` in
/// all, the oldest forgotten first; an answer longer than `max_entry` is not kept.
pub struct AnswerCache {
    max_bytes: usize,
    max_entry: usize,
    block: Option<(Header, u64, u64)>,
    /// The rows of each target, and the players whose cached names they asked the resolver for.
    answers: HashMap<String, (String, Vec<String>)>,
    order: VecDeque<(String, usize)>,
    pub bytes: usize,
    pub hits: u64,
    pub misses: u64,
}

impl AnswerCache {
    pub const MAX_BYTES: usize = 32 << 20;
    pub const MAX_ENTRY: usize = 1 << 20;

    pub fn new(max_bytes: usize, max_entry: usize) -> Self {
        AnswerCache {
            max_bytes,
            max_entry,
            block: None,
            answers: HashMap::new(),
            order: VecDeque::new(),
            bytes: 0,
            hits: 0,
            misses: 0,
        }
    }

    pub fn len(&self) -> usize {
        self.answers.len()
    }

    pub fn is_empty(&self) -> bool {
        self.answers.is_empty()
    }

    /// Whether the cache holds the answers of `served` at this epoch (`rewinds` rewinds, `names` batches of names
    /// written).
    fn holds(&self, served: &Header, (rewinds, names): (u64, u64)) -> bool {
        self.block
            .as_ref()
            .is_some_and(|(block, at, named)| block.same_block(served) && *at == rewinds && *named == names)
    }

    /// Empties the cache unless it holds the answers of `served` at this epoch.
    fn at(&mut self, served: &Header, (rewinds, names): (u64, u64)) {
        if !self.holds(served, (rewinds, names)) {
            self.answers.clear();
            self.order.clear();
            self.bytes = 0;
            self.block = Some((served.clone(), rewinds, names));
        }
    }

    /// The kept rows of `target` at the served block and epoch, and the players whose names they asked for, if any
    /// (counted as a hit or a miss).
    pub fn get(&mut self, served: &Header, epoch: (u64, u64), target: &str) -> Option<(String, Vec<String>)> {
        self.at(served, epoch);
        let kept = self.answers.get(target).cloned();
        if kept.is_some() {
            self.hits += 1;
        } else {
            self.misses += 1;
        }
        kept
    }

    /// Keeps the rows of `target` read at the served block and epoch, if they fit (the oldest answers go first), and if
    /// that block and epoch are still the cache's: rows read while the next block was served are not kept.
    pub fn keep(&mut self, served: &Header, epoch: (u64, u64), target: &str, rows: &str, asked: Vec<String>) {
        if !self.holds(served, epoch) {
            return;
        }
        let bytes = rows.encode_utf16().count();
        if bytes > self.max_entry || self.answers.contains_key(target) {
            return;
        }
        while self.bytes + bytes > self.max_bytes {
            let Some((oldest, size)) = self.order.pop_front() else {
                break;
            };
            self.answers.remove(&oldest);
            self.bytes -= size;
        }
        self.answers.insert(target.to_owned(), (rows.to_owned(), asked));
        self.order.push_back((target.to_owned(), bytes));
        self.bytes += bytes;
    }

    /// The rows of `target`: kept ones, or read by `read` (and kept if they fit).
    pub fn read(
        &mut self,
        served: &Header,
        epoch: (u64, u64),
        target: &str,
        read: impl FnOnce() -> Result<String, Failure>,
    ) -> Result<String, Failure> {
        if let Some((rows, _)) = self.get(served, epoch, target) {
            return Ok(rows);
        }
        let rows = read()?;
        self.keep(served, epoch, target, &rows, Vec::new());
        Ok(rows)
    }
}

// --- answers ---------------------------------------------------------------------------------------------

/// The read API's state: the serving state the follow loop publishes, read-only connections to its database (taken in
/// turn, so the reads of several requests run at once), the answer cache, the limiter and the allowed origins.
pub struct Api {
    serving: watch::Receiver<Serving>,
    readers: Vec<Mutex<Connection>>,
    next: AtomicUsize,
    pub cache: Mutex<AnswerCache>,
    limiter: Option<Mutex<RateLimiter>>,
    origins: HashSet<String>,
    names: Option<Arc<Resolver>>,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Api {
    /// The API over `db` (a connection of its own, read-only: the follow loop is the one writer).
    pub fn new(serving: watch::Receiver<Serving>, db: Connection, options: &Options) -> Api {
        Api {
            serving,
            readers: vec![Mutex::new(db)],
            next: AtomicUsize::new(0),
            cache: Mutex::new(AnswerCache::new(AnswerCache::MAX_BYTES, AnswerCache::MAX_ENTRY)),
            limiter: RateLimiter::new(options.rate, options.burst).map(Mutex::new),
            origins: options.allowed_origins.iter().cloned().collect(),
            names: None,
        }
    }

    /// The API with one more read-only connection.
    pub fn with_reader(mut self, db: Connection) -> Api {
        self.readers.push(Mutex::new(db));
        self
    }

    /// A free reader, else the next one in turn (waited for).
    fn reader(&self) -> std::sync::MutexGuard<'_, Connection> {
        for reader in &self.readers {
            if let Ok(db) = reader.try_lock() {
                return db;
            }
        }
        let n = self.next.fetch_add(1, Ordering::Relaxed) % self.readers.len();
        lock(&self.readers[n])
    }

    /// The API with the names' resolver: the player rows carry the Cartridge usernames of its cache.
    pub fn with_names(self, names: Arc<Resolver>) -> Api {
        Api {
            names: Some(names),
            ..self
        }
    }

    /// The answer to a request of `method` for the raw target `raw` (its path and query, as sent).
    pub fn respond(&self, method: &Method, raw: &str) -> Answer {
        let serving = self.serving.borrow().clone();
        if method != Method::GET {
            return refusal(&serving, 405, "GET only");
        }
        let Some((path, query)) = parse_target(raw) else {
            return refusal(&serving, 400, "bad request");
        };
        match self.answer(&serving, &path, &query) {
            Ok(answer) => answer,
            // A read finds its row missing: 404, as the TypeScript server's `NotFound`.
            Err(Failure::NotFound(error)) => refusal(&serving, 404, error),
            Err(Failure::Internal(error)) => {
                tracing::warn!(%error, path, "an answer failed");
                refusal(&serving, 500, "internal error")
            }
        }
    }

    fn answer(&self, serving: &Serving, path: &str, query: &str) -> Result<Answer, Failure> {
        let is_head = path == "/v1/head";
        let read = if is_head {
            parameters(query, &[], &[]).map(|_| None)
        } else {
            route(path, query)
        };
        let read = match read {
            Err(BadRequest(error)) => return Ok(refusal(serving, 400, &error)),
            Ok(None) if !is_head => return Ok(refusal(serving, 404, "not found")),
            Ok(read) => read,
        };
        let served = match &serving.served {
            Some(served) if serving.status == Status::Ok => served,
            _ => return Ok(unavailable(serving)),
        };
        let behind = serving.chain_tip.unwrap_or(0).saturating_sub(served.number);
        let envelope = format!(
            r#"{{"version":{API_VERSION},"status":"ok","head":{},"behind":{behind}"#,
            head_of(Some(served))
        );
        let db = self.reader();
        let rows = match read {
            None => head_rows(&db, served)?,
            Some(read) => {
                let target = if query.is_empty() {
                    path.to_owned()
                } else {
                    format!("{path}?{query}")
                };
                let names = self.names.as_deref();
                let epoch = (serving.rewinds, names.map_or(0, Resolver::generation));
                // The cache is not held while reading: other requests are answered meanwhile.
                let kept = lock(&self.cache).get(served, epoch, &target);
                match kept {
                    Some((rows, asked)) => {
                        // As the TypeScript server asks its resolver at every answer, kept or not: a name not found
                        // yet (or stale, or whose lookup failed) is queued again.
                        if let Some(names) = names {
                            names.touch(&db, &asked)?;
                        }
                        rows
                    }
                    None => {
                        let (rows, asked) = crate::names::asked(|| read(&db, served, names));
                        let rows = rows?;
                        lock(&self.cache).keep(served, epoch, &target, &rows, asked);
                        rows
                    }
                }
            }
        };
        let inner = rows.strip_prefix('{').unwrap_or("}");
        let separator = if inner == "}" { "" } else { "," };
        Ok(Answer {
            code: 200,
            body: format!("{envelope}{separator}{inner}"),
        })
    }

    /// The CORS headers of an answer to a request from `origin`: the origin only if allowed.
    fn cors(&self, origin: Option<&HeaderValue>, headers: &mut HeaderMap) {
        if let Some(origin) = origin.filter(|o| o.to_str().is_ok_and(|o| self.origins.contains(o))) {
            headers.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, origin.clone());
        }
        headers.insert(header::VARY, HeaderValue::from_static("Origin"));
    }

    /// The whole request: the rate limit first (whatever the method), then the answer, with its headers.
    pub fn handle(&self, request: &Request) -> Response {
        let mut headers = HeaderMap::new();
        self.cors(request.headers().get(header::ORIGIN), &mut headers);
        if let Some(limiter) = &self.limiter {
            let peer = request
                .extensions()
                .get::<ConnectInfo<SocketAddr>>()
                .map(|ConnectInfo(addr)| addr.ip().to_string());
            let forwarded: Vec<&str> = request
                .headers()
                .get_all("x-forwarded-for")
                .iter()
                .filter_map(|v| v.to_str().ok())
                .collect();
            let forwarded = (!forwarded.is_empty()).then(|| forwarded.join(","));
            let address = client_address(peer.as_deref(), forwarded.as_deref());
            if let Verdict::Refused { retry_after } = lock(limiter).take(&address) {
                headers.insert(header::RETRY_AFTER, HeaderValue::from(retry_after));
                // Without it a browser's script cannot read Retry-After from a cross-origin answer.
                headers.insert(
                    header::ACCESS_CONTROL_EXPOSE_HEADERS,
                    HeaderValue::from_static("Retry-After"),
                );
                let serving = self.serving.borrow().clone();
                return send(refusal(&serving, 429, "too many requests"), headers);
            }
        }
        let raw = request.uri();
        // An absolute-form target (`http://host/path`) is not a path.
        let target = if raw.scheme().is_some() {
            raw.to_string()
        } else {
            raw.path_and_query().map_or("/", |p| p.as_str()).to_owned()
        };
        send(self.respond(request.method(), &target), headers)
    }
}

/// `GET /v1/head`'s rows: the state, the chain, the first block, the contracts and the checks.
fn head_rows(db: &Connection, served: &Header) -> Result<String, Failure> {
    let meta = |key: &str| queries::meta(db, key);
    let mut rows = String::from(r#"{"state":"ok""#);
    if let Some(chain_id) = meta("chain_id")? {
        rows.push_str(&format!(r#","chain_id":{}"#, json!(chain_id)));
    }
    let from = meta("from_block")?.and_then(|n| n.parse::<i64>().ok());
    rows.push_str(&format!(r#","from_block":{}"#, json!(from)));
    if let Some(contracts) = meta("addresses")? {
        // Kept as the store wrote it: the TypeScript server parses it and writes it again, key for key.
        rows.push_str(&format!(r#","contracts":{contracts}"#));
    }
    let excluded = queries::excluded_definitions(db, served.number)?;
    rows.push_str(&format!(r#","checks":{{"definitions_excluded":{excluded}}}}}"#));
    Ok(rows)
}

fn send(answer: Answer, mut headers: HeaderMap) -> Response {
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    let mut response = Response::new(Body::from(answer.body));
    *response.status_mut() = StatusCode::from_u16(answer.code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    *response.headers_mut() = headers;
    response
}

/// The router of the read API: every request, whatever its path or method, is answered by `Api::handle`. Served with
/// `into_make_service_with_connect_info::<SocketAddr>` so that the limiter sees the peer.
pub fn router(api: Arc<Api>) -> Router {
    Router::new()
        .fallback(|State(api): State<Arc<Api>>, request: Request| async move { api.handle(&request) })
        .with_state(api)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn block(number: u64, hash: &str) -> Header {
        Header {
            number,
            hash: hash.into(),
            parent: "0x0".into(),
            commitments: String::new(),
            timestamp: 0,
        }
    }

    /// The cache's size cap: the oldest answers go first, an answer over the entry cap is never kept, and another block
    /// or a rewind empties it.
    #[test]
    fn the_cache_is_bounded_and_kept_for_one_block() {
        let mut cache = AnswerCache::new(10, 6);
        let at = block(1, "0xa");
        let rows = |text: &'static str| move || Ok::<_, Failure>(text.to_owned());
        cache.read(&at, (0, 0), "a", rows("{1234}")).unwrap();
        cache.read(&at, (0, 0), "b", rows("{12}")).unwrap();
        assert_eq!((cache.len(), cache.bytes), (2, 10));
        cache.read(&at, (0, 0), "c", rows("{1}")).unwrap(); // over 10: a goes
        assert_eq!((cache.len(), cache.bytes), (2, 7));
        cache.read(&at, (0, 0), "d", rows("{123456}")).unwrap(); // over the entry cap: not kept
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.read(&at, (0, 0), "b", rows("other")).unwrap(), "{12}");
        assert_eq!((cache.hits, cache.misses), (1, 4));
        // "é" is one UTF-16 unit, two bytes of UTF-8: counted as JSON.stringify's length.
        cache.read(&at, (0, 0), "e", rows("éé")).unwrap();
        assert_eq!(cache.bytes, 9);
        cache.read(&at, (1, 0), "b", rows("{rewound}")).unwrap();
        assert_eq!((cache.len(), cache.bytes), (0, 0)); // a rewind: emptied, and the new rows too long to keep
        cache.read(&block(2, "0xb"), (1, 0), "b", rows("{x}")).unwrap();
        assert_eq!(cache.len(), 1);
        // Rows read at a block no longer the cache's are not kept.
        cache.keep(&at, (0, 0), "z", "{old}", Vec::new());
        assert_eq!(cache.get(&block(2, "0xb"), (1, 0), "z"), None);
        // Names written: the answers kept before lack them.
        assert_eq!(cache.read(&block(2, "0xb"), (1, 1), "b", rows("{y}")).unwrap(), "{y}");
    }

    #[test]
    fn a_target_is_read_as_the_url_parser_reads_it() {
        let path = |raw| parse_target(raw).map(|(path, _)| path);
        assert_eq!(path("/v1/../v1/head"), Some("/v1/head".into()));
        assert_eq!(path("/v1/%2E%2e/v1/./head?x"), Some("/v1/head".into()));
        assert_eq!(path("/v1/."), Some("/v1/".into()));
        assert_eq!(path("/.."), Some("/".into()));
        assert_eq!(path("//indexer:80/v1/head"), Some("/v1/head".into()));
        assert_eq!(path("//x"), Some("/".into()));
        assert_eq!(path("//x:y"), None);
        // The review's cases (#1226): a backslash is a slash, an IPv6 host, more slashes, a malformed host.
        assert_eq!(path("/v1\\head"), Some("/v1/head".into()));
        assert_eq!(path("//[::1]/v1/head"), Some("/v1/head".into()));
        assert_eq!(path("///indexer/v1/head"), Some("/v1/head".into()));
        assert_eq!(path("//%zz/v1/head"), None);
        assert_eq!(path("/\\indexer/v1/head"), Some("/v1/head".into()));
        // Node keeps an ASCII `xn--` label without decoding it.
        assert_eq!(path("//xn--a/v1/head"), Some("/v1/head".into()));
        assert_eq!(path("//a.XN--/v1/head?x"), Some("/v1/head".into()));
        assert_eq!(path("//xn--é/v1/head"), None);
        assert_eq!(path("//%78n--/v1/head"), Some("/v1/head".into()));
        // Credentials are not the host: non-ASCII ones do not stop the retry (the second review of #1226).
        assert_eq!(path("//%C3%A9@xn--a/v1/head"), Some("/v1/head".into()));
        assert_eq!(path("//user:%FF@xn--a/v1/head"), Some("/v1/head".into()));
        assert_eq!(path("//xn--a@xn--%C3%A9/v1/head"), None);
        assert_eq!(path("v1/head"), None);
        assert_eq!(parse_target("/v1/head?a=1#b"), Some(("/v1/head".into(), "a=1".into())));
    }

    /// The reviewer's probe: a known player, a fixed served block, a lookup that fails. The answer is then kept, and each
    /// hit asks for the name again (as the TypeScript server does), so the lookup is retried after its backoff.
    #[tokio::test]
    async fn a_kept_answer_asks_for_its_names_again_after_a_failed_lookup() {
        use crate::names::{Clocks, Limits, Lookup};
        let dir = std::env::temp_dir().join(format!("paved-api-names-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("indexer.sqlite");
        let _ = std::fs::remove_file(&path);
        drop(crate::store::Store::open(&path, false).unwrap());
        let writer = Connection::open(&path).unwrap();
        let player = format!("0x{:0>64}", "b2");
        writer
            .execute(
                "INSERT INTO players (player_id, created_block, created_time) VALUES (?, 1, 1000000)",
                [&player],
            )
            .unwrap();
        let requests = Arc::new(Mutex::new(0u32));
        let seen = requests.clone();
        let lookup: Lookup = Arc::new(move |_| {
            *lock(&seen) += 1;
            Box::pin(async { Err("HTTP 500".into()) })
        });
        let clock = Arc::new(Mutex::new(0f64));
        let mono = clock.clone();
        let clocks = Clocks {
            now: Box::new(|| 1_000_000),
            mono: Box::new(move || *lock(&mono)),
        };
        let resolver = Arc::new(Resolver::new(writer, lookup, Limits::default(), clocks));
        let serving = Serving {
            status: Status::Ok,
            reason: String::new(),
            served: Some(block(5, "0x5")),
            chain_tip: Some(5),
            rewinds: 0,
        };
        let (_keep, serving) = watch::channel(serving);
        let reader = Connection::open_with_flags(&path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let options = Options {
            allowed_origins: Vec::new(),
            rate: 0.0,
            burst: 20.0,
        };
        let api = Api::new(serving, reader, &options).with_names(resolver.clone());
        let get = || {
            let request = Request::builder()
                .uri(format!("/v1/players/{player}"))
                .body(axum::body::Body::empty())
                .unwrap();
            assert_eq!(api.handle(&request).status(), 200);
        };
        get();
        assert_eq!(resolver.queued(), 1);
        resolver.flush().await;
        assert_eq!((*lock(&requests), resolver.queued()), (1, 0));
        *lock(&clock) += 30_001.0;
        for _ in 0..5 {
            get();
        }
        assert!(lock(&api.cache).hits >= 5, "the answers are kept ones");
        assert_eq!(resolver.queued(), 1);
        resolver.flush().await;
        assert_eq!(*lock(&requests), 2);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
