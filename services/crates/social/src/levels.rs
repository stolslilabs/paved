//! A player's level, read from the indexer's API (`services.md` 3 and 4): the World needs level 2 to write. A level read
//! is kept a minute, never as the truth; while the indexer is down, a player whose level is not kept is refused
//! `chain-unavailable`. A profile's facts (name, level) are read the same way and kept `FACTS_KEPT_S`, while the indexer's
//! head is the one they were read at.

use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use paved_protocol::Felt;
use paved_protocol::wire::indexer::{self, GuildLogAnswer, GuildLogKind, PlayerAnswer};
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

/// A live guild's members at the indexer's served block `head`, in the addresses' ascending order, and its last
/// membership change at or before it (#1230): the block and time of its latest creation, joining, leave or kick among
/// the log's lines served, else of the log's oldest line (the change is older still).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GuildFacts {
    pub head: u64,
    pub members: Vec<Felt>,
    pub changed: (u64, u64),
}

/// A guild's facts, `None` for no live guild.
pub type GuildAnswer<'a> = Pin<Box<dyn Future<Output = Result<Option<GuildFacts>, String>> + Send + 'a>>;

/// Where the service reads the levels, the profiles' facts and the guilds; the tests' fake answers from tables.
pub trait Levels: Send + Sync {
    fn level(&self, account: Felt) -> LevelAnswer<'_>;
    fn facts(&self, account: Felt) -> FactsAnswer<'_>;
    fn guild(&self, guild: u64) -> GuildAnswer<'_>;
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
        self.read(&path).await?.ok_or_else(|| "the indexer answered 404".into())
    }

    /// The answer to `GET {path}`, as JSON; `None` for a 404.
    async fn read(&self, path: &str) -> Result<Option<Value>, String> {
        let url = self.base.join(path).map_err(|e| e.to_string())?;
        let answer = self
            .client
            .get(url)
            .send()
            .await
            .map_err(|e| e.without_url().to_string())?;
        if answer.status() == reqwest::StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if !answer.status().is_success() {
            return Err(format!("the indexer answered {}", answer.status()));
        }
        let text = answer.text().await.map_err(|e| e.to_string())?;
        serde_json::from_str(&text).map(Some).map_err(|e| e.to_string())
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

    fn guild(&self, guild: u64) -> GuildAnswer<'_> {
        Box::pin(async move {
            let parse = |e: serde_json::Error| e.to_string();
            let Some(body) = self.read(&format!("v1/guilds/{guild}")).await? else {
                return Ok(None);
            };
            let answer: indexer::GuildAnswer = serde_json::from_value(body).map_err(parse)?;
            let Some(log) = self.read(&format!("v1/guilds/{guild}/log")).await? else {
                return Ok(None);
            };
            let log: GuildLogAnswer = serde_json::from_value(log).map_err(parse)?;
            // Read after the guild: a change between the two reads is in the log, so it is never missed.
            use GuildLogKind::*;
            let change = |l: &&indexer::GuildLogRow| matches!(l.kind, Created | Joined | Left | Kicked);
            let changed = log.log.iter().rev().find(change).or(log.log.first());
            let members = answer.members.iter().map(|m| Felt::from_hex(&m.player_id));
            let mut members = members.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())?;
            members.sort();
            Ok(Some(GuildFacts {
                head: answer.envelope.head.number,
                members,
                changed: changed.map_or((0, 0), |l| (l.block, l.at)),
            }))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::routing::get;
    use serde_json::json;

    /// An indexer serving guild 7 (two members, its log's last membership change a kick at block 12 before a promotion)
    /// and no other.
    async fn indexer() -> String {
        let envelope = json!({ "version": 1, "status": "ok", "head": { "number": 20, "hash": "0x1", "timestamp": 9 },
            "behind": 0 });
        let line = |kind: &str, block: u64| {
            json!({ "kind": kind, "at": block * 10, "block": block, "actor": null, "target": null, "rank": null,
                "detail": null })
        };
        let mut guild = json!({ "guild": { "guild_id": 7, "name": "Paved", "emblem": 0, "join_type": 1, "min_level": 0,
            "min_crowns": 0, "leader": "0x0b", "members": 2, "created_at": 1 },
            "members": [{ "player_id": "0x0b", "rank": 4, "joined_at": 1 }, { "player_id": "0x0a", "rank": 0, "joined_at": 2 }] });
        let mut log = json!({ "guild_id": 7, "log": [line("created", 3), line("kicked", 12), line("promoted", 15)] });
        for body in [&mut guild, &mut log] {
            body.as_object_mut()
                .unwrap()
                .extend(envelope.as_object().unwrap().clone());
        }
        let router = axum::Router::new()
            .route("/v1/guilds/7", get(move || async move { guild.to_string() }))
            .route("/v1/guilds/7/log", get(move || async move { log.to_string() }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, router).await });
        url
    }

    #[tokio::test]
    async fn a_guild_is_its_sorted_members_and_its_last_membership_change() {
        let indexer = Indexer::new(&indexer().await).unwrap();
        let facts = GuildFacts {
            head: 20,
            members: vec![Felt::from(0x0au8), Felt::from(0x0bu8)],
            changed: (12, 120),
        };
        assert_eq!(indexer.guild(7).await, Ok(Some(facts)));
        assert_eq!(indexer.guild(8).await, Ok(None));
    }
}
