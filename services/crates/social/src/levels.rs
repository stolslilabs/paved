//! A player's level, read from the indexer's API (`services.md` 3 and 4): the World needs level 2 to write. A level read
//! is kept a minute, never as the truth; while the indexer is down, a player whose level is not kept is refused
//! `chain-unavailable`.

use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use paved_protocol::Felt;
use serde_json::Value;

/// A level, or why it could not be read (for the log).
pub type LevelAnswer<'a> = Pin<Box<dyn Future<Output = Result<u64, String>> + Send + 'a>>;

/// Where the service reads the levels; the tests' fake answers from a table.
pub trait Levels: Send + Sync {
    fn level(&self, account: Felt) -> LevelAnswer<'_>;
}

/// A level read is kept this long (seconds).
pub const LEVEL_KEPT_S: u64 = 60;

/// The indexer read waits this long at most.
const TIMEOUT: Duration = Duration::from_secs(5);

/// The indexer's `GET /v1/players/{id}/cobbles`, whose `level` is the player's (1 for a player with no XP).
pub struct Indexer {
    client: reqwest::Client,
    base: reqwest::Url,
}

impl Indexer {
    /// The indexer at `url` (`http(s)://host[:port]`).
    pub fn new(url: &str) -> Result<Indexer, String> {
        let base = reqwest::Url::parse(url)
            .ok()
            .filter(|u| matches!(u.scheme(), "http" | "https"))
            .ok_or("the indexer's URL is not an http(s) URL")?;
        let client = reqwest::Client::builder()
            .timeout(TIMEOUT)
            .build()
            .map_err(|_| "the HTTP client could not be built")?;
        Ok(Indexer { client, base })
    }
}

impl Levels for Indexer {
    fn level(&self, account: Felt) -> LevelAnswer<'_> {
        Box::pin(async move {
            let path = format!("v1/players/{}/cobbles", account.to_fixed_hex_string());
            let url = self.base.join(&path).map_err(|e| e.to_string())?;
            let answer = self
                .client
                .get(url)
                .send()
                .await
                .map_err(|e| e.without_url().to_string())?;
            if !answer.status().is_success() {
                return Err(format!("the indexer answered {}", answer.status()));
            }
            let body: Value =
                serde_json::from_str(&answer.text().await.map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
            body["level"].as_u64().ok_or_else(|| "an answer with no level".into())
        })
    }
}
