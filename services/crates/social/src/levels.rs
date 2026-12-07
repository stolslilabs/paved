//! A player's level, read from the indexer's API (`services.md` 3 and 4): the World needs level 2 to write. A level read
//! is kept a minute, never as the truth; while the indexer is down, a player whose level is not kept is refused
//! `chain-unavailable`. A profile's facts (name, level) are read the same way and kept `FACTS_KEPT_S`, while the indexer's
//! head is the one they were read at.

use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use paved_protocol::Felt;
use paved_protocol::wire::indexer::{
    self, GuildLogAnswer, PlayerAnswer, PlayerGuildAnswer as Membership, RankingPlaceAnswer,
};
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
/// membership change at or before it (#1230): the block and time of its latest creation, joining, leave or kick; and the
/// changes the indexer's membership log serves (its latest 100), oldest first, `whole` when they reach the guild's
/// creation (none dropped). All are read at the same served block. `ranks` holds each member's rank (0 Recruit to 4
/// Leader), in `members`' order; `join_type` (1 open, 2 by request, 3 invite only) and `requirements` (level, crowns)
/// are the settings in force. `answer` is the indexer's answer they were read from, served as is by the joined read
/// (`guild_news`); `None` only in the tests' facts that do not need it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GuildFacts {
    pub head: u64,
    pub members: Vec<Felt>,
    pub changed: (u64, u64),
    pub changes: Vec<(u64, u64)>,
    pub whole: bool,
    pub ranks: Vec<u8>,
    pub join_type: u64,
    pub requirements: (u64, u64),
    pub answer: Option<indexer::GuildAnswer>,
}

impl GuildFacts {
    /// `account`'s rank in the guild, `None` for a player not in it.
    pub fn rank(&self, account: Felt) -> Option<u8> {
        let i = self.members.binary_search(&account).ok()?;
        self.ranks.get(i).copied()
    }
}

/// A guild's facts, `None` for no live guild.
pub type GuildAnswer<'a> = Pin<Box<dyn Future<Output = Result<Option<GuildFacts>, String>> + Send + 'a>>;

/// The guild a player is in at the indexer's head, `None` for none.
pub type PlayerGuildAnswer<'a> = Pin<Box<dyn Future<Output = Result<Option<u64>, String>> + Send + 'a>>;

/// Where the service reads the levels, the profiles' facts and the guilds; the tests' fake answers from tables.
pub trait Levels: Send + Sync {
    fn level(&self, account: Felt) -> LevelAnswer<'_>;
    fn facts(&self, account: Felt) -> FactsAnswer<'_>;
    fn guild(&self, guild: u64) -> GuildAnswer<'_>;
    /// The guild `account` is in (`GET /v1/players/{id}/guild`).
    fn guild_of(&self, account: Felt) -> PlayerGuildAnswer<'_>;
    /// `account`'s crowns, 0 for a player with none (`GET /v1/ranking/players/{id}`).
    fn crowns(&self, account: Felt) -> LevelAnswer<'_>;
}

/// A profile's facts are kept this long (seconds), and only while the indexer serves the head they were read at.
pub const FACTS_KEPT_S: u64 = 10;

/// A level read is kept this long (seconds).
pub const LEVEL_KEPT_S: u64 = 60;

/// A guild's two reads are tried this many times for answers of one served block.
const GUILD_READS: usize = 3;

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
            // Both answers must be of one served block (number and hash): a block replaced or a new one between the two
            // reads would pair one chain's members with another's log. A few tries, then the reader gives up.
            for _ in 0..GUILD_READS {
                let Some(body) = self.read(&format!("v1/guilds/{guild}")).await? else {
                    return Ok(None);
                };
                let answer: indexer::GuildAnswer = serde_json::from_value(body).map_err(parse)?;
                let path = format!("v1/guilds/{guild}/log?kinds=membership");
                let Some(log) = self.read(&path).await? else {
                    return Ok(None);
                };
                let log: GuildLogAnswer = serde_json::from_value(log).map_err(parse)?;
                let (a, b) = (&answer.envelope.head, &log.envelope.head);
                if (a.number, &a.hash) != (b.number, &b.hash) {
                    continue;
                }
                // Membership changes only: the last one is served however long the guild's whole log is.
                let changed = log.log.last().ok_or("a live guild with no membership change")?;
                let members = answer.members.iter().map(|m| {
                    let rank = u8::try_from(m.rank).map_err(|e| e.to_string())?;
                    Felt::from_hex(&m.player_id)
                        .map(|a| (a, rank))
                        .map_err(|e| e.to_string())
                });
                let mut members = members.collect::<Result<Vec<_>, String>>()?;
                members.sort();
                let row = &answer.guild;
                return Ok(Some(GuildFacts {
                    head: a.number,
                    ranks: members.iter().map(|m| m.1).collect(),
                    members: members.into_iter().map(|m| m.0).collect(),
                    join_type: row.join_type,
                    requirements: (row.min_level, row.min_crowns),
                    changed: (changed.block, changed.at),
                    changes: log.log.iter().map(|c| (c.block, c.at)).collect(),
                    whole: log
                        .log
                        .first()
                        .is_some_and(|c| matches!(c.kind, indexer::GuildLogKind::Created)),
                    answer: Some(answer),
                }));
            }
            Err("the indexer's head moved between a guild's reads".into())
        })
    }

    fn guild_of(&self, account: Felt) -> PlayerGuildAnswer<'_> {
        Box::pin(async move {
            let body = self.get(account, "/guild").await?;
            let answer: Membership = serde_json::from_value(body).map_err(|e| e.to_string())?;
            Ok(answer.membership.map(|m| m.guild_id))
        })
    }

    fn crowns(&self, account: Felt) -> LevelAnswer<'_> {
        Box::pin(async move {
            let path = format!("v1/ranking/players/{}", account.to_fixed_hex_string());
            let body = self.read(&path).await?.ok_or("the indexer answered 404")?;
            let answer: RankingPlaceAnswer = serde_json::from_value(body).map_err(|e| e.to_string())?;
            Ok(answer.entry.map_or(0, |e| e.crowns))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::extract::RawQuery;
    use axum::routing::get;
    use serde_json::json;

    /// An indexer serving guild 7 (two members; its membership log ends with a kick at block 12, and its whole log with a
    /// promotion after it), guild 9 (its log always of another block than its members) and no other.
    async fn indexer() -> String {
        let envelope = |hash: &str| json!({ "version": 1, "status": "ok", "head": { "number": 20, "hash": hash, "timestamp": 9 }, "behind": 0 });
        let line = |kind: &str, block: u64| {
            json!({ "kind": kind, "at": block * 10, "block": block, "actor": null, "target": null, "rank": null,
                "detail": null })
        };
        let with = |mut body: Value, hash: &str| {
            let fields = envelope(hash).as_object().unwrap().clone();
            body.as_object_mut().unwrap().extend(fields);
            body.to_string()
        };
        let card = |id: u64| {
            json!({ "guild": { "guild_id": id, "name": "Paved", "emblem": 0, "join_type": 1, "min_level": 0,
                "min_crowns": 0, "leader": "0x0b", "members": 2, "created_at": 1 },
                "members": [{ "player_id": "0x0b", "rank": 4, "joined_at": 1 }, { "player_id": "0x0a", "rank": 0, "joined_at": 2 }] })
        };
        let guild = with(card(7), "0x1");
        let membership = with(
            json!({ "guild_id": 7, "log": [line("created", 3), line("kicked", 12)] }),
            "0x1",
        );
        let whole = with(
            json!({ "guild_id": 7, "log": [line("created", 3), line("promoted", 15)] }),
            "0x1",
        );
        let other = with(card(9), "0x1");
        let replaced = with(json!({ "guild_id": 9, "log": [line("created", 3)] }), "0x2");
        let log = move |RawQuery(q): RawQuery| async move {
            if q.as_deref() == Some("kinds=membership") {
                membership
            } else {
                whole
            }
        };
        let router = axum::Router::new()
            .route("/v1/guilds/7", get(move || async move { guild }))
            .route("/v1/guilds/7/log", get(log))
            .route("/v1/guilds/9", get(move || async move { other }))
            .route("/v1/guilds/9/log", get(move || async move { replaced }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, router).await });
        url
    }

    #[tokio::test]
    async fn a_guild_is_its_sorted_members_and_its_last_membership_change_at_one_block() {
        let indexer = Indexer::new(&indexer().await).unwrap();
        let mut facts = GuildFacts {
            head: 20,
            members: vec![Felt::from(0x0au8), Felt::from(0x0bu8)],
            changed: (12, 120),
            changes: vec![(3, 30), (12, 120)],
            whole: true,
            ranks: vec![0, 4],
            join_type: 1,
            requirements: (0, 0),
            answer: None,
        };
        let read = indexer.guild(7).await.unwrap().unwrap();
        assert_eq!(read.answer.as_ref().map(|a| a.members.len()), Some(2));
        facts.answer = read.answer.clone();
        assert_eq!(read, facts);
        assert_eq!(indexer.guild(8).await, Ok(None));
        let mixed = indexer.guild(9).await;
        assert!(mixed.is_err(), "members and log of two blocks: {mixed:?}");
    }
}
