//! A guild's epochs and conversation (#1234 part 4; `messaging-encryption.md` 6 and 7). An epoch (`EpochRecord`) names
//! the block of the membership it covers; the service takes epoch N+1 once, the first valid one (`epoch-taken` after),
//! when its creator is a member at the indexer's head, its block is at or after the guild's last membership change
//! (`epoch-stale`) and not past the head (`chain-behind`), its wraps are exactly the members then (the chain's set: no
//! membership change lies between its block and the head) and each names the member's current key version in the
//! directory. Members read them in pages, or the latest alone, and ask for the next (a change their client saw).
//! The next epoch falls due (6.2) at the first of: a joining, a leave or a kick after the latest's block (the indexer's
//! membership log), a binding taken of a member it wraps (a new key version, or the same key signed again by a rotated
//! account key; marked on the epoch as the directory takes it) and a member's request; a guild with no epoch has its
//! first due from its last change. While one is due, a page answers `write_refusal: epoch-stale` so that a member's
//! client starts the next. A message is sealed under the latest epoch, by a member at the head who holds a wrap of the
//! version it names; once the next is due it is still taken `EPOCH_GRACE_S` after (messages in flight), then refused
//! `epoch-stale`, as one under an older epoch is. The messages are kept 90 days; the socket's events of these
//! conversations are not served yet.

use axum::extract::{Path, RawQuery, State};
use axum::http::StatusCode;
use axum::response::Response;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use paved_protocol::epoch::{Wrap, check_record, guild_conversation};
use paved_protocol::hpke::ENC_BYTES;
use paved_protocol::wire::chat::{
    ChatKind, ChatRow, ConversationPage, ConversationSummary, EpochRecord, SealedEnvelope,
};
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_protocol::{Felt, TypedMessage};
use rusqlite::types::Type;
use rusqlite::{Connection, OptionalExtension, params};

use crate::levels::GuildFacts;
use crate::moderation::sealed_account;
use crate::private::{form, from_one, invalid, not_found, row, rows};
use crate::refusal::Refusal;
use crate::rules::{CHAT_INTERVAL_S, CHAT_PAGE_SIZE, CHAT_RETENTION_GUILD_S, EPOCH_GRACE_S};
use crate::store::{hex, sql, time};
use crate::world::{SKEW_S, answer};
use crate::{Player, Social};

/// The guild of the conversation `guild:<id>` (an id from 1, as the indexer takes it, written without a leading zero).
pub fn guild_of(id: &str) -> Option<u64> {
    let guild = id.strip_prefix("guild:")?.parse::<u64>().ok();
    let guild = guild.filter(|g| (1..=u64::from(u32::MAX)).contains(g))?;
    (guild_conversation(guild.into()) == id).then_some(guild)
}

fn stale(detail: &str) -> Refusal {
    Refusal::new(ErrorCode::EpochStale, detail)
}

/// The messages kept: those of the last 90 days.
fn kept_since(now: u64) -> i64 {
    sql(now.saturating_sub(u64::from(CHAT_RETENTION_GUILD_S)))
}

fn parse(json: &str) -> rusqlite::Result<EpochRecord> {
    serde_json::from_str(json).map_err(|e| rusqlite::Error::FromSqlConversionFailure(0, Type::Text, e.into()))
}

/// A guild's latest epoch as the service took it.
fn latest(db: &Connection, guild: u64) -> rusqlite::Result<Option<EpochRecord>> {
    let sql = "SELECT record FROM epochs WHERE guild = ?1 ORDER BY number DESC LIMIT 1";
    let mut query = db.prepare_cached(sql)?;
    query
        .query_row([sql_guild(guild)], |r| parse(&r.get::<_, String>(0)?))
        .optional()
}

fn sql_guild(guild: u64) -> i64 {
    i64::try_from(guild).unwrap_or(i64::MAX)
}

/// The record's wraps as `protocol` checks them; a member kept as the database keeps an address.
fn wraps(record: &mut EpochRecord) -> Result<Vec<Wrap>, Refusal> {
    let bad = || invalid("a wrap: a member's address, a key version, 32 bytes of enc and a ciphertext, in base64");
    let mut out = Vec::with_capacity(record.wraps.len());
    for w in &mut record.wraps {
        let member = Some(&w.member)
            .filter(|m| m.starts_with("0x"))
            .and_then(|m| Felt::from_hex(m).ok());
        let enc = STANDARD
            .decode(&w.enc)
            .ok()
            .and_then(|b| <[u8; ENC_BYTES]>::try_from(b).ok());
        let ciphertext = STANDARD.decode(&w.ciphertext).ok();
        let (Some(member), Ok(version), Some(enc), Some(ciphertext)) =
            (member, u64::try_from(w.key_version), enc, ciphertext)
        else {
            return Err(bad());
        };
        w.member = hex(member);
        out.push(Wrap {
            member,
            version,
            enc,
            ciphertext,
        });
    }
    Ok(out)
}

/// When `guild`'s next epoch fell due, `None` while its latest is current: the earlier of its first membership change
/// after the latest's block (`facts.changes`, oldest first) and the first trigger marked on it (`due_at`). A change seen
/// is marked too, so its time stays when the indexer's log (its latest 100 changes) drops it; when the log may already
/// have dropped the first (it does not reach the creation, and its oldest change is after the block) and nothing is
/// marked yet, the earlier of the epoch's acceptance and that oldest change stands for it. A time marked never moves
/// later: only a served change before it moves it.
fn due(db: &mut Connection, guild: u64, facts: &GuildFacts) -> rusqlite::Result<Option<u64>> {
    let tx = db.transaction()?;
    let latest = "SELECT number, record, accepted_at, due_at FROM epochs WHERE guild = ?1 ORDER BY number DESC LIMIT 1";
    let latest = tx
        .prepare_cached(latest)?
        .query_row([sql_guild(guild)], |r| {
            let (number, record): (i64, String) = (r.get(0)?, r.get(1)?);
            Ok((
                number,
                parse(&record)?,
                r.get::<_, i64>(2)?,
                r.get::<_, Option<i64>>(3)?,
            ))
        })
        .optional()?;
    let Some((number, record, accepted_at, due_at)) = latest else {
        return Ok(Some(facts.changed.1));
    };
    let first = facts
        .changes
        .iter()
        .position(|(block, _)| u128::from(*block) > record.epoch.block);
    let changed = match first {
        Some(i) => facts.changes.get(i).map(|c| match i {
            0 if !facts.whole && due_at.is_none() => c.1.min(time(accepted_at)),
            _ => c.1,
        }),
        None => None,
    };
    let Some(changed) = changed.filter(|at| due_at.is_none_or(|d| *at < time(d))) else {
        return Ok(due_at.map(time));
    };
    tx.execute(
        "UPDATE epochs SET due_at = ?3 WHERE guild = ?1 AND number = ?2",
        params![sql_guild(guild), number, sql(changed)],
    )?;
    tx.commit()?;
    Ok(Some(changed))
}

/// Marks the latest epoch of each guild that wraps `account` due from `now` (a binding of theirs taken), unless it is
/// already: so a rotation in the epoch's own second is still seen, and the first trigger kept.
pub(crate) fn binding_taken(db: &Connection, account: &str, now: u64) -> rusqlite::Result<()> {
    db.prepare_cached(
        "UPDATE epochs SET due_at = ?2 WHERE due_at IS NULL \
         AND (guild, number) IN (SELECT guild, max(number) FROM epochs GROUP BY guild) \
         AND EXISTS (SELECT 1 FROM json_each(record, '$.wraps') WHERE json_extract(value, '$.member') = ?1)",
    )?
    .execute(params![account, sql(now)])?;
    Ok(())
}

impl Social {
    /// The guild's members and last membership change at the indexer's head; `not-found` for no live guild.
    pub(crate) async fn guild(&self, guild: u64) -> Result<GuildFacts, Refusal> {
        match self.inner.world.levels.guild(guild).await {
            Ok(Some(facts)) => Ok(facts),
            Ok(None) => Err(Refusal::new(ErrorCode::NotFound, "no such guild")),
            Err(e) => {
                tracing::warn!(error = %e, "a guild could not be read from the indexer");
                Err(Refusal::new(
                    ErrorCode::ChainUnavailable,
                    "the chain cannot be read: try again later",
                ))
            }
        }
    }

    /// The same, for one of its members at the head: `not-in-guild` otherwise.
    pub(crate) async fn member_of(&self, player: &Player, guild: u64) -> Result<GuildFacts, Refusal> {
        let facts = self.guild(guild).await?;
        match facts.members.binary_search(&player.account) {
            Ok(_) => Ok(facts),
            Err(_) => Err(Refusal::new(ErrorCode::NotInGuild, "not a member of this guild")),
        }
    }

    /// Takes `player`'s epoch of `guild`, or refuses it.
    pub async fn publish_epoch(&self, player: Player, guild: u64, mut record: EpochRecord) -> Result<(), Refusal> {
        let now = self.now();
        let wraps = wraps(&mut record)?;
        let epoch = &record.epoch;
        if epoch.guild != u128::from(guild) || epoch.creator != player.account {
            return Err(invalid("an epoch of this guild signed by the session's account"));
        }
        if epoch.at.abs_diff(now) > SKEW_S {
            return Err(invalid("the epoch's time is not within 5 minutes of the service's"));
        }
        check_record(epoch, &wraps).map_err(|_| invalid("one wrap per member, in their order, as signed"))?;
        let (Some(number), Ok(block)) = (from_one(epoch.number), u64::try_from(epoch.block)) else {
            return Err(invalid("a number from 1 and a block"));
        };
        let hash = epoch.message_hash(self.inner.login.chain_id, player.account);
        self.signed_by(&player, hash, record.signature).await?;
        let facts = self.member_of(&player, guild).await?;
        if block > facts.head {
            return Err(Refusal::new(
                ErrorCode::ChainBehind,
                "the indexer has not reached the epoch's block",
            ));
        }
        if block < facts.changed.0 {
            return Err(stale("the epoch's block is before the guild's last membership change"));
        }
        let json = serde_json::to_string(&record).map_err(|e| Refusal::internal(&e))?;
        let members = facts.members;
        self.db(move |store| {
            store.write(|db| {
                let tx = db.transaction()?;
                // The guild's members on chain, but one whose data was deleted on request while they have no key
                // (`deletion`): the epoch wraps a key for each, in their order.
                let mut gone = tx.prepare_cached(
                    "SELECT EXISTS (SELECT 1 FROM deleted_accounts WHERE account_hash = ?1) \
                     AND NOT EXISTS (SELECT 1 FROM keys WHERE account = ?2)",
                )?;
                let mut expected = Vec::with_capacity(members.len());
                for member in members {
                    let full = hex(member);
                    if !gone.query_row(params![sealed_account(&full), full], |r| r.get::<_, bool>(0))? {
                        expected.push(member);
                    }
                }
                drop(gone);
                if !wraps.iter().map(|w| w.member).eq(expected) {
                    return Ok(Err(invalid("the epoch's members are not the guild's at its block")));
                }
                let last = "SELECT coalesce(max(number), 0) FROM epochs WHERE guild = ?1";
                let last: i64 = tx.query_row(last, [sql_guild(guild)], |r| r.get(0))?;
                if number <= last {
                    return Ok(Err(Refusal::new(ErrorCode::EpochTaken, "another epoch came first")));
                }
                if number > last + 1 {
                    return Ok(Err(invalid("an epoch's number is the latest's plus one")));
                }
                let mut current = tx.prepare_cached("SELECT max(version) FROM keys WHERE account = ?1")?;
                for wrap in &wraps {
                    let version: Option<i64> = current.query_row([hex(wrap.member)], |r| r.get(0))?;
                    match version {
                        None => return Ok(Err(Refusal::new(ErrorCode::NoKey, "a member has no messaging key"))),
                        Some(v) if Ok(v) != i64::try_from(wrap.version) => {
                            return Ok(Err(invalid("a wrap's key version is not the member's current one")));
                        }
                        Some(_) => {}
                    }
                }
                drop(current);
                tx.execute(
                    "INSERT INTO epochs (guild, number, record, accepted_at) VALUES (?1, ?2, ?3, ?4)",
                    params![sql_guild(guild), number, json, sql(now)],
                )?;
                tx.commit()?;
                Ok(Ok(()))
            })
        })
        .await?
    }

    /// `guild`'s epochs from the number `from`, the oldest first, for one of its members.
    pub async fn epochs(&self, player: Player, guild: u64, from: i64) -> Result<Page<EpochRecord>, Refusal> {
        self.member_of(&player, guild).await?;
        let mut items = self
            .db(move |store| {
                store.read(|db| {
                    let sql = "SELECT record FROM epochs WHERE guild = ?1 AND number >= ?2 ORDER BY number LIMIT ?3";
                    let mut query = db.prepare_cached(sql)?;
                    let rows = query.query_map(params![sql_guild(guild), from, CHAT_PAGE_SIZE + 1], |r| {
                        parse(&r.get::<_, String>(0)?)
                    })?;
                    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
                })
            })
            .await?;
        let next = items.get(CHAT_PAGE_SIZE as usize).map(|r| r.epoch.number.to_string());
        items.truncate(CHAT_PAGE_SIZE as usize);
        Ok(Page { items, next })
    }

    /// `guild`'s latest epoch, for one of its members; `not-found` before its first.
    pub async fn current_epoch(&self, player: Player, guild: u64) -> Result<EpochRecord, Refusal> {
        self.member_of(&player, guild).await?;
        let record = self.db(move |store| store.read(|db| Ok(latest(db, guild)?))).await?;
        record.ok_or_else(|| Refusal::new(ErrorCode::NotFound, "the guild has no epoch yet"))
    }

    /// When `guild`'s next epoch fell due (a joining, leave or kick after its latest's block, a member's binding taken
    /// after it, a member's request; from the guild's last change while it has none), `None` while its latest is current.
    pub async fn epoch_due(&self, guild: u64) -> Result<Option<u64>, Refusal> {
        let facts = self.guild(guild).await?;
        self.due_of(guild, facts).await
    }

    /// The same, from facts already read.
    async fn due_of(&self, guild: u64, facts: GuildFacts) -> Result<Option<u64>, Refusal> {
        self.db(move |store| store.write(|db| Ok(due(db, guild, &facts)?)))
            .await
    }

    /// A member asks for the next epoch: the latest is stale from now (a change their client saw first).
    pub async fn request_epoch(&self, player: Player, guild: u64) -> Result<(), Refusal> {
        self.member_of(&player, guild).await?;
        let now = self.now();
        self.db(move |store| {
            store.write(|db| {
                db.execute(
                    "UPDATE epochs SET due_at = ?2 WHERE guild = ?1 AND due_at IS NULL \
                     AND number = (SELECT max(number) FROM epochs WHERE guild = ?1)",
                    params![sql_guild(guild), sql(now)],
                )?;
                Ok(())
            })
        })
        .await
    }

    /// Takes `player`'s sealed message to `guild`'s conversation, or refuses it; the row kept.
    pub async fn post_guild(&self, player: Player, guild: u64, envelope: SealedEnvelope) -> Result<ChatRow, Refusal> {
        let (now, message, id) = (self.now(), &envelope.message, guild_conversation(guild.into()));
        if message.conversation != id || message.sender != player.account || message.reader_version != 0 {
            return Err(invalid("a guild message signed by the session's account"));
        }
        let (counter, version, reply_to) = form(&envelope, now)?;
        let number = from_one(message.epoch).ok_or_else(|| invalid("an epoch from 1"))?;
        let hash = message.message_hash(self.inner.login.chain_id, player.account);
        self.signed_by(&player, hash, envelope.signature).await?;
        let facts = self.member_of(&player, guild).await?;
        let json = serde_json::to_string(&envelope).map_err(|e| Refusal::internal(&e))?;
        let (me, conversation) = (hex(player.account), id.clone());
        let address = me.clone();
        let stored = self
            .db(move |store| {
                store.write(|db| {
                    let due_at = due(db, guild, &facts)?;
                    let tx = db.transaction()?;
                    let Some(latest) = latest(&tx, guild)? else {
                        return Ok(Err(stale("the guild has no epoch: start one")));
                    };
                    let epoch = &latest.epoch;
                    if u128::try_from(number).ok() > Some(epoch.number) {
                        return Ok(Err(invalid("no such epoch")));
                    }
                    if u128::try_from(number).ok() < Some(epoch.number) {
                        return Ok(Err(stale("a newer epoch is the guild's")));
                    }
                    let wrapped = |w: &&paved_protocol::wire::chat::Wrap| w.member == me && i64::try_from(w.key_version) == Ok(version);
                    if !latest.wraps.iter().any(|w| wrapped(&w)) {
                        return Ok(Err(invalid("the sender's key version is not the epoch's")));
                    }
                    if due_at.is_some_and(|at| now > at.saturating_add(EPOCH_GRACE_S)) {
                        return Ok(Err(stale("the guild's epoch is stale: start the next")));
                    }
                    let last = "SELECT max(at), max(counter) FROM envelopes WHERE conversation = ?1 AND author = ?2";
                    let last: (Option<i64>, Option<i64>) =
                        tx.query_row(last, params![conversation, me], |r| Ok((r.get(0)?, r.get(1)?)))?;
                    if last.0.is_some_and(|at| now < time(at) + u64::from(CHAT_INTERVAL_S)) {
                        return Ok(Err(Refusal::new(ErrorCode::TooFast, "the interval refuses it")));
                    }
                    if last.1.is_some_and(|last| last >= counter) {
                        return Ok(Err(invalid("the counter must rise")));
                    }
                    if let Some(target) = reply_to {
                        let found = "SELECT count(*) FROM envelopes WHERE id = ?1 AND conversation = ?2 AND at > ?3";
                        let found: i64 = tx.query_row(found, params![target, conversation, kept_since(now)], |r| r.get(0))?;
                        if found == 0 {
                            return Ok(Err(Refusal::new(ErrorCode::NotFound, "no such message to reply to")));
                        }
                    }
                    tx.execute(
                        "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![conversation, me, sql(now), counter, json],
                    )?;
                    let row = tx.last_insert_rowid();
                    tx.commit()?;
                    Ok(Ok(row))
                })
            })
            .await??;
        Ok(row(&id, stored, address, now, Some(Box::new(envelope))))
    }

    /// A page of `guild`'s conversation for one of its members (`not-found` for another; `chain-unavailable` while the
    /// indexer cannot be read): the latest `CHAT_PAGE_SIZE` before the message `before`, oldest first, without the
    /// authors the reader blocks or mutes; `write_refusal` `epoch-stale` while the guild needs a new epoch.
    pub async fn guild_page(
        &self,
        player: Player,
        guild: u64,
        before: Option<i64>,
    ) -> Result<ConversationPage, Refusal> {
        // Not a member, or no such guild: no such conversation; the chain unread stays `chain-unavailable`.
        let facts = self.member_of(&player, guild).await.map_err(|e| match e.0.code {
            ErrorCode::NotInGuild | ErrorCode::NotFound => not_found(),
            _ => e,
        })?;
        let stale = self.due_of(guild, facts).await?.is_some();
        let (now, id, me) = (self.now(), guild_conversation(guild.into()), hex(player.account));
        let conversation = id.clone();
        let (mut messages, last, mine) = self
            .db(move |store| {
                store.read(|db| {
                    let (key, since) = ((conversation.as_str(), me.as_str()), kept_since(now));
                    let messages = rows(db, key, before.unwrap_or(i64::MAX), (CHAT_PAGE_SIZE + 1, since), true)?;
                    let last = rows(db, key, i64::MAX, (1, since), true)?.pop();
                    let mine = "SELECT max(at) FROM envelopes WHERE conversation = ?1 AND author = ?2";
                    let mine: Option<i64> = db.query_row(mine, params![conversation, me], |r| r.get(0))?;
                    Ok((messages, last, mine))
                })
            })
            .await?;
        let older = messages.len() > CHAT_PAGE_SIZE as usize;
        messages.truncate(CHAT_PAGE_SIZE as usize);
        messages.reverse();
        Ok(ConversationPage {
            conversation: ConversationSummary {
                id,
                kind: ChatKind::Guild,
                guild: Some(guild),
                other: None,
                last,
                unread: 0,
            },
            before: messages.first().filter(|_| older).map(|m| m.id.clone()),
            messages,
            standing: None,
            awaits_reply: false,
            write_refusal: stale.then_some(ErrorCode::EpochStale),
            next_send_at: mine.map_or(now, |at| now.max(time(at) + u64::from(CHAT_INTERVAL_S))),
        })
    }
}

/// A guild's id in a path.
fn guild_path(text: &str) -> Result<u64, Refusal> {
    guild_of(&format!("guild:{text}")).ok_or_else(|| Refusal::new(ErrorCode::NotFound, "no such guild"))
}

/// `POST /v1/guilds/{id}/epochs`: an `EpochRecord`.
pub async fn publish(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    body: String,
) -> Result<StatusCode, Refusal> {
    let guild = guild_path(&id)?;
    let record: EpochRecord = serde_json::from_str(&body).map_err(|_| invalid("not an epoch"))?;
    social.publish_epoch(player, guild, record).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/guilds/{id}/epochs?from=<number>`: a `Page<EpochRecord>`, `next` the next page's `from`.
pub async fn read(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    RawQuery(query): RawQuery,
) -> Result<Response, Refusal> {
    let guild = guild_path(&id)?;
    let mut from = None;
    for (key, value) in form_urlencoded::parse(query.unwrap_or_default().as_bytes()) {
        match (key.as_ref(), value.parse::<i64>()) {
            ("from", Ok(n)) if from.is_none() && n >= 1 => from = Some(n),
            _ => return Err(invalid("the one parameter is from, an epoch's number")),
        }
    }
    answer(serde_json::to_string(
        &social.epochs(player, guild, from.unwrap_or(1)).await?,
    ))
}

/// `GET /v1/guilds/{id}/epochs/current`: the guild's latest `EpochRecord`.
pub async fn current(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
) -> Result<Response, Refusal> {
    let guild = guild_path(&id)?;
    answer(serde_json::to_string(&social.current_epoch(player, guild).await?))
}

/// `POST /v1/guilds/{id}/epochs/request`: a member asks for the next epoch.
pub async fn request(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
) -> Result<StatusCode, Refusal> {
    social.request_epoch(player, guild_path(&id)?).await?;
    Ok(StatusCode::NO_CONTENT)
}
