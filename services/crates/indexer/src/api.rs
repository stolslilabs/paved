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
//! This first part of #1226 serves the frame and `GET /v1/head`; `route` takes the other routes as they are ported.

use std::collections::{HashMap, HashSet, VecDeque};
use std::net::SocketAddr;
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

/// What fails while answering (500).
#[derive(Debug)]
pub struct Failure(pub String);

impl From<rusqlite::Error> for Failure {
    fn from(error: rusqlite::Error) -> Self {
        Failure(error.to_string())
    }
}

impl From<serde_json::Error> for Failure {
    fn from(error: serde_json::Error) -> Self {
        Failure(error.to_string())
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

/// The path and the query of a request target, as the WHATWG URL parser reads it against `http://indexer`: the dot
/// segments resolved (`%2e` is a dot), a `//host[:port]` start read as an authority. None when it is not a path.
pub fn parse_target(raw: &str) -> Option<(String, String)> {
    if !raw.starts_with('/') {
        return None;
    }
    let raw = raw.split('#').next().unwrap_or_default();
    let (mut path, query) = raw.split_once('?').unwrap_or((raw, ""));
    if let Some(rest) = path.strip_prefix("//") {
        let end = rest.find('/').unwrap_or(rest.len());
        let (host, port) = rest[..end].rsplit_once(':').unwrap_or((&rest[..end], ""));
        let host = host.rsplit('@').next().unwrap_or_default();
        if host.is_empty() || !(port.is_empty() || port.parse::<u16>().is_ok()) {
            return None;
        }
        path = if end == rest.len() { "/" } else { &rest[end..] };
    }
    let dot = |s: &str| s == "." || s.eq_ignore_ascii_case("%2e");
    let dots = |s: &str| matches!(s.to_ascii_lowercase().as_str(), ".." | ".%2e" | "%2e." | "%2e%2e");
    let segments: Vec<&str> = path[1..].split('/').collect();
    let mut out: Vec<&str> = Vec::new();
    for (i, segment) in segments.iter().enumerate() {
        let last = i + 1 == segments.len();
        if dots(segment) {
            out.pop();
            if last {
                out.push("");
            }
        } else if dot(segment) {
            if last {
                out.push("");
            }
        } else {
            out.push(segment);
        }
    }
    Some((format!("/{}", out.join("/")), query.to_owned()))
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

/// A read made as of the served block: the rows of an answer, a JSON object.
pub type Read = Box<dyn FnOnce(&Connection, &Header) -> Result<String, Failure> + Send>;

/// The read of a route other than `/v1/head`, its parameters checked; None when there is no such route. The routes
/// come with the next parts of #1226.
fn route(_path: &str, _query: &str) -> Result<Option<Read>, BadRequest> {
    Ok(None)
}

// --- R6: answers kept for the served block ------------------------------------------------------------

/// The rows of the answers read at one served block, by target; emptied when another block is served and at every
/// rewind. Bounded by the length of their JSON (in UTF-16 units, as the TypeScript cache counts it): `max_bytes` in
/// all, the oldest forgotten first; an answer longer than `max_entry` is not kept.
pub struct AnswerCache {
    max_bytes: usize,
    max_entry: usize,
    block: Option<(Header, u64)>,
    answers: HashMap<String, String>,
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

    /// The rows of `target` at the served block (after `rewinds` rewinds): kept ones, or read by `read` (and kept if
    /// they fit).
    pub fn read(
        &mut self,
        served: &Header,
        rewinds: u64,
        target: &str,
        read: impl FnOnce() -> Result<String, Failure>,
    ) -> Result<String, Failure> {
        let same = self
            .block
            .as_ref()
            .is_some_and(|(block, at)| block.same_block(served) && *at == rewinds);
        if !same {
            self.answers.clear();
            self.order.clear();
            self.bytes = 0;
            self.block = Some((served.clone(), rewinds));
        }
        if let Some(rows) = self.answers.get(target) {
            self.hits += 1;
            return Ok(rows.clone());
        }
        self.misses += 1;
        let rows = read()?;
        let bytes = rows.encode_utf16().count();
        if bytes > self.max_entry {
            return Ok(rows);
        }
        while self.bytes + bytes > self.max_bytes {
            let Some((oldest, size)) = self.order.pop_front() else {
                break;
            };
            self.answers.remove(&oldest);
            self.bytes -= size;
        }
        self.answers.insert(target.to_owned(), rows.clone());
        self.order.push_back((target.to_owned(), bytes));
        self.bytes += bytes;
        Ok(rows)
    }
}

// --- answers ---------------------------------------------------------------------------------------------

/// The read API's state: the serving state the follow loop publishes, a read-only connection to its database, the
/// answer cache, the limiter and the allowed origins.
pub struct Api {
    serving: watch::Receiver<Serving>,
    db: Mutex<Connection>,
    pub cache: Mutex<AnswerCache>,
    limiter: Option<Mutex<RateLimiter>>,
    origins: HashSet<String>,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Api {
    /// The API over `db` (a connection of its own, read-only: the follow loop is the one writer).
    pub fn new(serving: watch::Receiver<Serving>, db: Connection, options: &Options) -> Api {
        Api {
            serving,
            db: Mutex::new(db),
            cache: Mutex::new(AnswerCache::new(AnswerCache::MAX_BYTES, AnswerCache::MAX_ENTRY)),
            limiter: RateLimiter::new(options.rate, options.burst).map(Mutex::new),
            origins: options.allowed_origins.iter().cloned().collect(),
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
            Err(Failure(error)) => {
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
        let db = lock(&self.db);
        let rows = match read {
            None => head_rows(&db, served)?,
            Some(read) => {
                let target = if query.is_empty() {
                    path.to_owned()
                } else {
                    format!("{path}?{query}")
                };
                lock(&self.cache).read(served, serving.rewinds, &target, || read(&db, served))?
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
        cache.read(&at, 0, "a", rows("{1234}")).unwrap();
        cache.read(&at, 0, "b", rows("{12}")).unwrap();
        assert_eq!((cache.len(), cache.bytes), (2, 10));
        cache.read(&at, 0, "c", rows("{1}")).unwrap(); // over 10: a goes
        assert_eq!((cache.len(), cache.bytes), (2, 7));
        cache.read(&at, 0, "d", rows("{123456}")).unwrap(); // over the entry cap: not kept
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.read(&at, 0, "b", rows("other")).unwrap(), "{12}");
        assert_eq!((cache.hits, cache.misses), (1, 4));
        // "é" is one UTF-16 unit, two bytes of UTF-8: counted as JSON.stringify's length.
        cache.read(&at, 0, "e", rows("éé")).unwrap();
        assert_eq!(cache.bytes, 9);
        cache.read(&at, 1, "b", rows("{rewound}")).unwrap();
        assert_eq!((cache.len(), cache.bytes), (0, 0)); // a rewind: emptied, and the new rows too long to keep
        cache.read(&block(2, "0xb"), 1, "b", rows("{x}")).unwrap();
        assert_eq!(cache.len(), 1);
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
        assert_eq!(path("v1/head"), None);
        assert_eq!(parse_target("/v1/head?a=1#b"), Some(("/v1/head".into(), "a=1".into())));
    }
}
