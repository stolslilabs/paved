//! JSON-RPC over HTTP POST. A rate limit (HTTP 429, or JSON-RPC -32011 whatever the status) is `Error::RateLimited`,
//! with its Retry-After. Neither the URL nor a provider's text is ever kept in an error: a provider's key can be in the
//! URL's host as well as in its path or query, and an answer's text can quote it.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime};

use reqwest::header::{CONTENT_TYPE, HeaderMap, RETRY_AFTER};
use serde_json::{Value, json};

use crate::Error;

/// JSON-RPC: "rate limit" (the public Sepolia node).
pub const RATE_LIMITED: i64 = -32011;
/// `starknet_getEvents`: "Requested page size is too big".
pub const PAGE_SIZE_TOO_BIG: i64 = 31;
/// No block at that id.
pub const BLOCK_NOT_FOUND: i64 = 24;
/// How long a call may take, from the request to the whole body, by default.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);

/// The URL if it is an http(s) URL, else None. Never prints it.
pub fn parse_rpc_url(url: &str) -> Option<reqwest::Url> {
    reqwest::Url::parse(url)
        .ok()
        .filter(|parsed| matches!(parsed.scheme(), "http" | "https"))
}

/// What a log says of the RPC URL: a fixed label and the first 8 hex digits of the URL's sha256, enough to tell two
/// configurations apart. No part of the URL is ever logged.
pub fn redact(url: &str) -> String {
    use sha2::Digest;
    let digest = sha2::Sha256::digest(url.as_bytes());
    let hex: String = digest.iter().take(4).map(|byte| format!("{byte:02x}")).collect();
    format!("rpc {hex}")
}

/// A Retry-After header (delta-seconds or an HTTP date) as a wait; None when absent or unreadable.
pub fn retry_after(value: Option<&str>, now: SystemTime) -> Option<Duration> {
    let text = value?.trim();
    if text.is_empty() {
        return None;
    }
    if text.len() <= 9 && text.bytes().all(|b| b.is_ascii_digit()) {
        return text.parse().ok().map(Duration::from_secs);
    }
    let date = httpdate::parse_http_date(text).ok()?;
    Some(date.duration_since(now).unwrap_or(Duration::ZERO))
}

/// Whether a JSON-RPC error refuses a page as too big: code 31, or a text that names a page (or chunk) size and a limit
/// (a node that answers another code, as -32602).
pub fn page_size_too_big(code: i64, message: &str) -> bool {
    if code == PAGE_SIZE_TOO_BIG {
        return true;
    }
    let text = message.to_ascii_lowercase();
    let size = ["page size", "page_size", "chunk size", "chunk_size"]
        .iter()
        .any(|word| text.contains(word));
    size && ["too big", "too large", "exceed", "maximum", "at most"]
        .iter()
        .any(|word| text.contains(word))
}

/// A JSON-RPC transport to one node, over HTTP(S). Its `Debug` shows the URL redacted.
pub struct HttpRpc {
    client: reqwest::Client,
    url: reqwest::Url,
    id: AtomicU64,
}

impl std::fmt::Debug for HttpRpc {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("HttpRpc").field(&redact(self.url.as_str())).finish()
    }
}

impl HttpRpc {
    /// A transport to `url`, each call bounded by `timeout`. An error never holds the URL.
    pub fn new(url: &str, timeout: Duration) -> Result<Self, String> {
        let url = parse_rpc_url(url).ok_or("the RPC URL is not an http(s) URL")?;
        let client = reqwest::Client::builder()
            .timeout(timeout)
            .build()
            .map_err(|_| "the HTTP client could not be built".to_string())?;
        Ok(HttpRpc {
            client,
            url,
            id: AtomicU64::new(0),
        })
    }

    /// The method's result, or an error that names the method and a code.
    pub async fn call(&self, method: &'static str, params: Value) -> Result<Value, Error> {
        let id = self.id.fetch_add(1, Ordering::Relaxed) + 1;
        let body = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        let transport = |error: reqwest::Error| Error::Transport {
            method,
            kind: if error.is_timeout() {
                "timeout"
            } else if error.is_connect() {
                "connect"
            } else {
                "request"
            },
        };
        let response = self
            .client
            .post(self.url.clone())
            .header(CONTENT_TYPE, "application/json")
            .body(body.to_string())
            .send()
            .await
            .map_err(transport)?;
        let status = response.status();
        let wait = retry_after_of(response.headers());
        if status.as_u16() == 429 {
            return Err(Error::RateLimited {
                method,
                cause: "HTTP 429",
                retry_after: wait,
            });
        }
        let bytes = response.bytes().await.map_err(transport)?;
        let Ok(answer) = serde_json::from_slice::<Value>(&bytes) else {
            return Err(if status.is_success() {
                Error::NotJson { method }
            } else {
                Error::Http {
                    method,
                    status: status.as_u16(),
                }
            });
        };
        let error = answer.get("error").filter(|error| !error.is_null());
        let code = error.and_then(|error| error.get("code")).and_then(Value::as_i64);
        if code == Some(RATE_LIMITED) {
            return Err(Error::RateLimited {
                method,
                cause: "JSON-RPC -32011",
                retry_after: wait,
            });
        }
        if !status.is_success() {
            return Err(Error::Http {
                method,
                status: status.as_u16(),
            });
        }
        match (error, code) {
            (None, _) if answer.is_object() => Ok(answer.get("result").cloned().unwrap_or(Value::Null)),
            (Some(error), Some(code)) => {
                let message = error.get("message").and_then(Value::as_str).unwrap_or("");
                Err(Error::Rpc {
                    method,
                    code,
                    page_size_too_big: page_size_too_big(code, message),
                })
            }
            _ => Err(Error::NotJson { method }),
        }
    }
}

fn retry_after_of(headers: &HeaderMap) -> Option<Duration> {
    retry_after(
        headers.get(RETRY_AFTER).and_then(|value| value.to_str().ok()),
        SystemTime::now(),
    )
}
