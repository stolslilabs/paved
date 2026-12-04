//! A player's level, read from the indexer's API (`services.md` 3 and 4): the World needs level 2 to write. A level read
//! is kept a minute, never as the truth; while the indexer is down, a player whose level is not kept is refused
//! `chain-unavailable`. A profile's facts (name, level) are read the same way and kept `FACTS_KEPT_S`, while the indexer's
//! head is the one they were read at.

use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use paved_protocol::Felt;
use paved_protocol::wire::indexer::PlayerAnswer;
use serde_json::Value;

/// A level, or why it could not be read (for the log).
pub type LevelAnswer<'a> = Pin<Box<dyn Future<Output = Result<u64, String>> + Send + 'a>>;

/// A player's chain facts, as the indexer serves them at its head (number and hash: a rewind or a replaced block is
/// another head); `known` false for a player it does not
/// know. The crowns, the league, the score and the guild are not served by the indexer yet (#1228, #1230).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Facts {
    pub head: (u64, String),
    pub known: bool,
    pub name: Option<String>,
    pub level: u64,
}

pub type FactsAnswer<'a> = Pin<Box<dyn Future<Output = Result<Facts, String>> + Send + 'a>>;

/// Where the service reads the levels and the profiles' facts; the tests' fake answers from tables.
pub trait Levels: Send + Sync {
    fn level(&self, account: Felt) -> LevelAnswer<'_>;
    fn facts(&self, account: Felt) -> FactsAnswer<'_>;
}

/// A profile's facts are kept this long (seconds), and only while the indexer serves the head they were read at.
pub const FACTS_KEPT_S: u64 = 10;

/// A level read is kept this long (seconds).
pub const LEVEL_KEPT_S: u64 = 60;

/// The indexer read waits this long at most.
const TIMEOUT: Duration = Duration::from_secs(5);

/// The indexer's `GET /v1/players/{id}/cobbles`, whose `level` is the player's (1 for a player with no XP), and
/// `GET /v1/players/{id}`, their name.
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

impl Indexer {
    /// The answer to `GET {path}` of `account`, as JSON.
    async fn get(&self, account: Felt, path: &str) -> Result<Value, String> {
        let path = format!("v1/players/{}{path}", account.to_fixed_hex_string());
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
        serde_json::from_str(&answer.text().await.map_err(|e| e.to_string())?).map_err(|e| e.to_string())
    }
}

impl Levels for Indexer {
    fn level(&self, account: Felt) -> LevelAnswer<'_> {
        Box::pin(async move {
            let body = self.get(account, "/cobbles").await?;
            body["level"].as_u64().ok_or_else(|| "an answer with no level".into())
        })
    }

    fn facts(&self, account: Felt) -> FactsAnswer<'_> {
        Box::pin(async move {
            let body = self.get(account, "").await?;
            let player: PlayerAnswer = serde_json::from_value(body).map_err(|e| e.to_string())?;
            let head = player.envelope.head;
            let (head, known) = ((head.number, head.hash), player.player.is_some());
            let name = player.player.and_then(|p| p.name);
            let level = if known { self.level(account).await? } else { 0 };
            Ok(Facts {
                head,
                known,
                name,
                level,
            })
        })
    }
}
