//! A guild's signed join requests and invitations (S5, #1235 part 1; `social.md` 6.3 and 11.3, game-core's `guild.ts`).
//! A request is signed by its player, an invitation by a member of rank Member or above; each names the `Guild`
//! contract's address, the guild, the joining player's nonce in `Guild` and an expiry within 7 days. The service checks
//! the form and the signature, game-core's refusals against the guild at the indexer's head (`requestRefusal`,
//! `inviteRefusal`, in their order), and the nonce against the chain's (`Guild.membership`: the indexer does not follow
//! it); it keeps the message with its signature and hands it to whoever may redeem it: a request to the ranks that answer
//! (Veteran and above), an invitation to its invitee (and the guild's list to the ranks that invite). One request per
//! player; one invitation per guild and invitee. A message is dropped once its expiry passes, once the joining player's
//! nonce moved on chain (redeemed, any other change of their membership, or `cancel_signed`), and when it is cancelled
//! or declined; the acceptance itself is the on-chain redemption. `GET /v1/me/guild` serves the player's side of both,
//! with their unread announcements (`guild_news`).

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::wire::chat::AnswerRequest;
use paved_protocol::wire::guild::{GuildRequestRow, InvitationPost, InvitationRow, JoinRequestPost, MyGuild};
use paved_protocol::wire::players::PublicProfile;
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_protocol::{Felt, TypedMessage};
use rusqlite::{Connection, OptionalExtension, params};

use crate::levels::GuildFacts;
use crate::limits::{Limit, Rule, Subject};
use crate::login::unavailable;
use crate::private::invalid;
use crate::profiles::{Row, address};
use crate::refusal::Refusal;
use crate::rules::{GUILD_INVITE_TTL_S, GUILD_MAX_MEMBERS, GUILD_REQUEST_MESSAGE_MAX, GUILD_RIGHTS};
use crate::store::{self, Store, felt, hex, sql, time};
use crate::world::answer;
use crate::{Player, Social};

/// The invitations a member may send an hour (`social.md` 5.2: 20 an hour per officer).
pub const INVITATIONS_PER_HOUR: Limit = Limit {
    name: "guild-invitations",
    rule: Rule::Window {
        max: 20,
        period_s: 3600,
    },
};

/// The guilds' join types (`Guild`'s `join_type`).
const OPEN: u64 = 1;
const INVITE_ONLY: u64 = 3;

/// A message naming another nonce than the joining player's on chain.
fn spent() -> Refusal {
    invalid("not the player's nonce on chain: spent, or not yet theirs")
}

pub(crate) fn refused(code: ErrorCode, detail: &str) -> Refusal {
    Refusal::new(code, detail)
}

/// A column's JSON, read.
fn parse<T>(read: serde_json::Result<T>) -> rusqlite::Result<T> {
    read.map_err(|e| rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, e.into()))
}

fn to_json(written: serde_json::Result<String>) -> store::Result<String> {
    written.map_err(|e| store::Error::Refused(e.to_string()))
}

fn nonce_sql(nonce: u64) -> i64 {
    i64::try_from(nonce).unwrap_or(i64::MAX)
}

/// A request as kept: its player, guild, message, nonce, sending time and the signed request.
#[derive(Debug, Clone)]
pub struct KeptRequest {
    pub player: Felt,
    pub guild: u64,
    pub message: String,
    pub nonce: u64,
    pub sent_at: u64,
    pub post: JoinRequestPost,
}

/// An invitation as kept: its invitee, nonce, sending time and the signed invitation.
#[derive(Debug, Clone)]
pub struct KeptInvitation {
    pub guild: u64,
    pub inviter: Felt,
    pub invitee: Felt,
    pub nonce: u64,
    pub sent_at: u64,
    pub post: InvitationPost,
}

/// What a write of a request or an invitation did. Nonces only rise, so a kept one of the same joining player naming a
/// higher nonce proves the one written spent: it is never replaced by it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kept {
    /// Written, in place of none or of one naming a lower (spent) nonce.
    Kept,
    /// Nothing written: one naming the same nonce is kept (pending, or invited already).
    Same,
    /// Nothing written: one naming a higher nonce is kept, so this one's is spent.
    Spent,
}

/// How a write compares with the nonce of the one kept in its place (`None`: none).
fn compare(kept: Option<i64>, nonce: i64) -> Option<Kept> {
    match kept {
        Some(k) if k == nonce => Some(Kept::Same),
        Some(k) if k > nonce => Some(Kept::Spent),
        _ => None,
    }
}

const REQUEST: &str = "SELECT player, guild, message, nonce, sent_at, request, signature FROM guild_requests";
const INVITATION: &str = "SELECT guild, inviter, invitee, nonce, sent_at, invitation, signature FROM guild_invitations";

fn request_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<KeptRequest> {
    let (message, request, signature): (String, String, String) = (r.get(2)?, r.get(5)?, r.get(6)?);
    Ok(KeptRequest {
        player: felt(r.get(0)?)?,
        guild: time(r.get(1)?),
        message: message.clone(),
        nonce: time(r.get(3)?),
        sent_at: time(r.get(4)?),
        post: JoinRequestPost {
            request: parse(serde_json::from_str(&request))?,
            message,
            signature: parse(serde_json::from_str(&signature))?,
        },
    })
}

fn invitation_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<KeptInvitation> {
    let (invitation, signature): (String, String) = (r.get(5)?, r.get(6)?);
    Ok(KeptInvitation {
        guild: time(r.get(0)?),
        inviter: felt(r.get(1)?)?,
        invitee: felt(r.get(2)?)?,
        nonce: time(r.get(3)?),
        sent_at: time(r.get(4)?),
        post: InvitationPost {
            invitation: parse(serde_json::from_str(&invitation))?,
            signature: parse(serde_json::from_str(&signature))?,
        },
    })
}

/// Deletes the requests and invitations whose expiry passed.
fn expire(db: &Connection, now: u64) -> rusqlite::Result<()> {
    db.prepare_cached("DELETE FROM guild_requests WHERE expiry <= ?1")?
        .execute([sql(now)])?;
    db.prepare_cached("DELETE FROM guild_invitations WHERE expiry <= ?1")?
        .execute([sql(now)])?;
    Ok(())
}

impl Store {
    /// `player`'s request still before its expiry.
    pub fn request_of(&self, player: Felt, now: u64) -> store::Result<Option<KeptRequest>> {
        self.write(|db| {
            expire(db, now)?;
            let query = format!("{REQUEST} WHERE player = ?1");
            Ok(db
                .prepare_cached(&query)?
                .query_row([hex(player)], request_row)
                .optional()?)
        })
    }

    /// `guild`'s requests still before their expiry, the latest first.
    pub fn requests_to(&self, guild: u64, now: u64) -> store::Result<Vec<KeptRequest>> {
        self.write(|db| {
            expire(db, now)?;
            let query = format!("{REQUEST} WHERE guild = ?1 ORDER BY sent_at DESC, player");
            let mut statement = db.prepare_cached(&query)?;
            let rows = statement.query_map([sql(guild)], request_row)?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// Keeps `post` as its player's request to `guild`, in place of one of theirs naming a lower (spent) nonce.
    /// `head`: the indexer's block the guild was checked at. Nothing is written while the player has a request before
    /// its expiry that names this nonce or a higher one (`Kept`): the check and the write are one transaction of the one
    /// writer, so of two requests sent at once only the first is kept, and a delayed one never replaces a newer one.
    pub fn keep_request(&self, guild: u64, head: u64, post: &JoinRequestPost, now: u64) -> store::Result<Kept> {
        let request = to_json(serde_json::to_string(&post.request))?;
        let signature = to_json(serde_json::to_string(&post.signature))?;
        let nonce = u64::try_from(post.request.nonce).unwrap_or(u64::MAX);
        self.write(|db| {
            let tx = db.transaction()?;
            expire(&tx, now)?;
            let player = hex(post.request.player);
            let kept = "SELECT nonce FROM guild_requests WHERE player = ?1";
            let kept = tx.query_row(kept, [&player], |r| r.get(0)).optional()?;
            if let Some(refused) = compare(kept, nonce_sql(nonce)) {
                return Ok(refused);
            }
            tx.prepare_cached("INSERT OR REPLACE INTO guild_requests VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)")?
                .execute(params![
                    player,
                    sql(guild),
                    post.message,
                    nonce_sql(nonce),
                    sql(post.request.expiry),
                    sql(now),
                    request,
                    signature,
                    sql(head)
                ])?;
            tx.commit()?;
            Ok(Kept::Kept)
        })
    }

    /// Deletes `player`'s request (to `guild` when given; with `nonce`, only when it names that one): whether one was.
    pub fn drop_request(&self, player: Felt, guild: Option<u64>, nonce: Option<u64>) -> store::Result<bool> {
        let (guild, nonce) = (guild.map(sql), nonce.map(nonce_sql));
        self.write(|db| {
            let query = "DELETE FROM guild_requests WHERE player = ?1 AND (?2 IS NULL OR guild = ?2) \
                         AND (?3 IS NULL OR nonce = ?3)";
            Ok(db.prepare_cached(query)?.execute(params![hex(player), guild, nonce])? > 0)
        })
    }

    /// The invitations still before their expiry, the latest first: `guild`'s, `invitee`'s, or the one of both.
    pub fn invitations(
        &self,
        guild: Option<u64>,
        invitee: Option<Felt>,
        now: u64,
    ) -> store::Result<Vec<KeptInvitation>> {
        let (guild, invitee) = (guild.map(sql), invitee.map(hex));
        self.write(|db| {
            expire(db, now)?;
            let query = format!(
                "{INVITATION} WHERE (?1 IS NULL OR guild = ?1) AND (?2 IS NULL OR invitee = ?2) \
                 ORDER BY sent_at DESC, guild, invitee"
            );
            let mut statement = db.prepare_cached(&query)?;
            let rows = statement.query_map(params![guild, invitee], invitation_row)?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// Keeps `post` as `guild`'s invitation of its invitee, in place of one naming a lower (spent) nonce.
    /// `head`: the indexer's block the inviter's rank was checked at. Nothing is written while the guild has an
    /// invitation of this invitee before its expiry that names this nonce or a higher one (`Kept`, checked in the write's
    /// transaction).
    pub fn keep_invitation(&self, guild: u64, head: u64, post: &InvitationPost, now: u64) -> store::Result<Kept> {
        let invitation = to_json(serde_json::to_string(&post.invitation))?;
        let signature = to_json(serde_json::to_string(&post.signature))?;
        let i = &post.invitation;
        let nonce = u64::try_from(i.nonce).unwrap_or(u64::MAX);
        self.write(|db| {
            let tx = db.transaction()?;
            expire(&tx, now)?;
            let kept = "SELECT nonce FROM guild_invitations WHERE guild = ?1 AND invitee = ?2";
            let kept = tx
                .query_row(kept, params![sql(guild), hex(i.invitee)], |r| r.get(0))
                .optional()?;
            if let Some(refused) = compare(kept, nonce_sql(nonce)) {
                return Ok(refused);
            }
            tx.prepare_cached("INSERT OR REPLACE INTO guild_invitations VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)")?
                .execute(params![
                    sql(guild),
                    hex(i.invitee),
                    hex(i.inviter),
                    nonce_sql(nonce),
                    sql(i.expiry),
                    sql(now),
                    invitation,
                    signature,
                    sql(head)
                ])?;
            tx.commit()?;
            Ok(Kept::Kept)
        })
    }

    /// Deletes `guild`'s invitation of `invitee` (with `nonce`, only when it names that one): whether one was.
    pub fn drop_invitation(&self, guild: u64, invitee: Felt, nonce: Option<u64>) -> store::Result<bool> {
        let nonce = nonce.map(nonce_sql);
        self.write(|db| {
            let query =
                "DELETE FROM guild_invitations WHERE guild = ?1 AND invitee = ?2 AND (?3 IS NULL OR nonce = ?3)";
            Ok(db
                .prepare_cached(query)?
                .execute(params![sql(guild), hex(invitee), nonce])?
                > 0)
        })
    }

    /// Whether `blocker` blocks `blocked`.
    pub fn blocks(&self, blocker: Felt, blocked: Felt) -> store::Result<bool> {
        self.read(|db| {
            let query = "SELECT EXISTS (SELECT 1 FROM blocks WHERE blocker = ?1 AND blocked = ?2)";
            Ok(db.query_row(query, [hex(blocker), hex(blocked)], |r| r.get(0))?)
        })
    }
}

impl Social {
    /// The `Guild` contract's address, which every signed request and invitation names.
    fn guild_contract(&self) -> Result<Felt, Refusal> {
        let none = || refused(ErrorCode::NotFound, "no guilds on this deployment");
        self.inner.login.guild.ok_or_else(none)
    }

    /// `player`'s nonce in `Guild` on the chain.
    async fn nonce(&self, player: Felt) -> Result<u64, Refusal> {
        let guild = self.guild_contract()?;
        let read = self.inner.login.accounts.guild_nonce(guild, player).await;
        read.map_err(unavailable)?
            .ok_or_else(|| Refusal::internal(&"the Guild contract is not deployed at its address"))
    }

    /// Of `items`, those whose joining player's nonce (`of`) is still the one they name; the others are deleted by
    /// `drop`. The nonces are read at once, one per player.
    async fn live<T: Clone + Send + 'static>(
        &self,
        items: Vec<T>,
        of: fn(&T) -> (Felt, u64),
        drop: fn(&Store, &T) -> store::Result<bool>,
    ) -> Result<Vec<T>, Refusal> {
        let mut reads = tokio::task::JoinSet::new();
        let mut players: Vec<Felt> = items.iter().map(|t| of(t).0).collect();
        players.sort();
        players.dedup();
        for player in players {
            let social = self.clone();
            reads.spawn(async move { (player, social.nonce(player).await) });
        }
        let mut nonces = std::collections::HashMap::new();
        for (player, nonce) in reads.join_all().await {
            nonces.insert(player, nonce?);
        }
        let mut kept = Vec::with_capacity(items.len());
        for item in items {
            let (player, nonce) = of(&item);
            if nonces.get(&player) == Some(&nonce) {
                kept.push(item);
            } else {
                let gone = item.clone();
                self.db(move |store| drop(store, &gone)).await?;
            }
        }
        Ok(kept)
    }

    async fn live_requests(&self, requests: Vec<KeptRequest>) -> Result<Vec<KeptRequest>, Refusal> {
        let of = |r: &KeptRequest| (r.player, r.nonce);
        self.live(requests, of, |store, r| {
            store.drop_request(r.player, Some(r.guild), Some(r.nonce))
        })
        .await
    }

    async fn live_invitations(&self, invitations: Vec<KeptInvitation>) -> Result<Vec<KeptInvitation>, Refusal> {
        let of = |i: &KeptInvitation| (i.invitee, i.nonce);
        self.live(invitations, of, |store, i| {
            store.drop_invitation(i.guild, i.invitee, Some(i.nonce))
        })
        .await
    }

    /// The checks a signed message shares: the contract and guild it names, an expiry after now and within 7 days
    /// (`expired`: the refusal of one already past), the nonce the chain holds for `joining`.
    async fn terms(
        &self,
        (contract, guild_id, nonce, expiry): (Felt, u128, u128, u64),
        guild: u64,
        joining: Felt,
        expired: ErrorCode,
    ) -> Result<u64, Refusal> {
        let now = self.now();
        if contract != self.guild_contract()? || guild_id != u128::from(guild) {
            return Err(invalid("signed for another Guild contract or another guild"));
        }
        if expiry <= now {
            return Err(refused(expired, "past its expiry"));
        }
        if expiry > now + u64::from(GUILD_INVITE_TTL_S) {
            return Err(invalid("an expiry more than 7 days away"));
        }
        let current = self.nonce(joining).await?;
        if nonce != u128::from(current) {
            return Err(spent());
        }
        Ok(current)
    }

    /// Takes `player`'s request to `guild`, or refuses it (game-core's `requestRefusal`, in its order, after the form).
    pub async fn request_to_join(&self, player: Player, guild: u64, post: JoinRequestPost) -> Result<(), Refusal> {
        let r = &post.request;
        if r.player != player.account {
            return Err(invalid("a request signed by the session's account"));
        }
        let terms = (r.guild, r.guild_id, r.nonce, r.expiry);
        let facts = self.guild(guild).await?;
        let nonce = self.terms(terms, guild, player.account, ErrorCode::Invalid).await?;
        let unread = |e| {
            tracing::warn!(error = %e, "a player's guild could not be read from the indexer");
            refused(ErrorCode::ChainUnavailable, "the chain cannot be read: try again later")
        };
        let levels = &self.inner.world.levels;
        match levels.guild_of(player.account).await.map_err(unread)? {
            Some(g) if g == guild => return Err(refused(ErrorCode::MemberAlready, "a member of this guild")),
            Some(_) => return Err(refused(ErrorCode::InGuild, "in another guild")),
            None => {}
        }
        match facts.join_type {
            OPEN => return Err(refused(ErrorCode::Open, "an open guild: join it")),
            INVITE_ONLY => return Err(refused(ErrorCode::InviteOnly, "this guild takes invitations only")),
            _ => {}
        }
        let (now, account) = (self.now(), player.account);
        if let Some(kept) = self.db(move |store| store.request_of(account, now)).await? {
            // A request whose nonce moved is no longer pending: it is replaced.
            if kept.nonce == nonce {
                return Err(refused(ErrorCode::RequestPending, "one pending request at a time"));
            }
        }
        if post.message.encode_utf16().count() > GUILD_REQUEST_MESSAGE_MAX as usize {
            return Err(refused(ErrorCode::MessageLength, "a message of at most 100 characters"));
        }
        if facts.members.len() >= GUILD_MAX_MEMBERS as usize {
            return Err(refused(ErrorCode::Full, "the guild is full"));
        }
        let (min_level, min_crowns) = facts.requirements;
        if min_level > 1 && self.level(account).await? < min_level {
            return Err(refused(ErrorCode::LevelLow, "below the guild's level"));
        }
        if min_crowns > 0 && levels.crowns(account).await.map_err(unread)? < min_crowns {
            return Err(refused(ErrorCode::CrownsLow, "below the guild's crowns"));
        }
        let hash = r.message_hash(self.inner.login.chain_id, account);
        self.signed_by(&player, hash, post.signature).await?;
        let head = facts.head;
        match self
            .db(move |store| store.keep_request(guild, head, &post, now))
            .await?
        {
            Kept::Kept => Ok(()),
            Kept::Same => Err(refused(ErrorCode::RequestPending, "one pending request at a time")),
            Kept::Spent => Err(spent()),
        }
    }

    /// Takes `player`'s invitation from `guild`, or refuses it (game-core's `inviteRefusal`, in its order, after the
    /// form), at most `INVITATIONS_PER_HOUR` an hour.
    pub async fn invite(&self, player: Player, guild: u64, post: InvitationPost) -> Result<(), Refusal> {
        let i = &post.invitation;
        if i.inviter != player.account {
            return Err(invalid("an invitation signed by the session's account"));
        }
        if i.invitee == i.inviter {
            return Err(refused(ErrorCode::SelfTarget, "inviting oneself"));
        }
        let facts = self.member_of(&player, guild).await?;
        let invitee = i.invitee;
        let terms = (i.guild, i.guild_id, i.nonce, i.expiry);
        let nonce = self.terms(terms, guild, invitee, ErrorCode::InviteExpired).await?;
        if facts.rank(player.account) < Some(GUILD_RIGHTS.invite) {
            return Err(refused(ErrorCode::Rank, "a Recruit does not invite"));
        }
        if facts.rank(invitee).is_some() {
            return Err(refused(ErrorCode::MemberAlready, "a member of this guild"));
        }
        let inviter = player.account;
        if self.db(move |store| store.blocks(invitee, inviter)).await? {
            return Err(refused(ErrorCode::Blocked, "the player blocks you"));
        }
        let now = self.now();
        let open = self
            .db(move |store| store.invitations(Some(guild), Some(invitee), now))
            .await?;
        if open.iter().any(|kept| kept.nonce == nonce) {
            return Err(refused(ErrorCode::InvitedAlready, "invited by this guild already"));
        }
        if facts.members.len() >= GUILD_MAX_MEMBERS as usize {
            return Err(refused(ErrorCode::Full, "the guild is full"));
        }
        self.limits()
            .check(INVITATIONS_PER_HOUR, Subject::Player(inviter), now)
            .map_err(|exceeded| Refusal::limited(ErrorCode::RateLimited, exceeded))?;
        let hash = i.message_hash(self.inner.login.chain_id, inviter);
        self.signed_by(&player, hash, post.signature).await?;
        let head = facts.head;
        match self
            .db(move |store| store.keep_invitation(guild, head, &post, now))
            .await?
        {
            Kept::Kept => Ok(()),
            Kept::Same => Err(refused(ErrorCode::InvitedAlready, "invited by this guild already")),
            Kept::Spent => Err(spent()),
        }
    }

    /// `facts`' member `player`, of rank `right` or above: `rank` otherwise.
    fn ranked(facts: &GuildFacts, player: &Player, right: u8) -> Result<(), Refusal> {
        let ok = facts.rank(player.account) >= Some(right);
        ok.then_some(())
            .ok_or_else(|| refused(ErrorCode::Rank, "not a rank that may"))
    }

    /// `guild`'s pending requests, for a member who answers them.
    pub async fn guild_requests(&self, player: &Player, guild: u64) -> Result<Vec<GuildRequestRow>, Refusal> {
        let facts = self.member_of(player, guild).await?;
        Social::ranked(&facts, player, GUILD_RIGHTS.answer)?;
        self.request_rows(guild).await
    }

    pub(crate) async fn request_rows(&self, guild: u64) -> Result<Vec<GuildRequestRow>, Refusal> {
        let now = self.now();
        let kept = self.db(move |store| store.requests_to(guild, now)).await?;
        let kept = self.live_requests(kept).await?;
        let rows: Vec<Row> = kept.iter().map(|r| row(r.player)).collect();
        let profiles = self.profiles(&rows).await;
        Ok(kept.into_iter().zip(profiles).map(request_row_of).collect())
    }

    pub(crate) async fn invitation_rows(&self, kept: Vec<KeptInvitation>) -> Result<Vec<InvitationRow>, Refusal> {
        let kept = self.live_invitations(kept).await?;
        let rows: Vec<Row> = kept.iter().flat_map(|i| [row(i.inviter), row(i.invitee)]).collect();
        let mut profiles = self.profiles(&rows).await.into_iter();
        let mut out = Vec::with_capacity(kept.len());
        for i in kept {
            let (Some(inviter), Some(invitee)) = (profiles.next(), profiles.next()) else {
                break;
            };
            out.push(InvitationRow {
                guild: i.guild,
                inviter,
                invitee,
                sent_at: i.sent_at,
                expires_at: i.post.invitation.expiry,
                invitation: i.post.invitation,
                signature: i.post.signature,
            });
        }
        Ok(out)
    }

    /// `guild`'s open invitations, for a member who invites.
    pub async fn guild_invitations(&self, player: &Player, guild: u64) -> Result<Vec<InvitationRow>, Refusal> {
        let facts = self.member_of(player, guild).await?;
        Social::ranked(&facts, player, GUILD_RIGHTS.invite)?;
        let now = self.now();
        let kept = self.db(move |store| store.invitations(Some(guild), None, now)).await?;
        self.invitation_rows(kept).await
    }

    /// `player`'s open invitations.
    pub async fn my_invitations(&self, player: &Player) -> Result<Vec<InvitationRow>, Refusal> {
        let (now, me) = (self.now(), player.account);
        let kept = self.db(move |store| store.invitations(None, Some(me), now)).await?;
        self.invitation_rows(kept).await
    }

    /// `player`'s side of the guilds: their pending request, their invitations, their guild's unread announcements, and
    /// the Guild tab's badge (the invitations, the unread announcements, and the requests to their guild for the ranks
    /// that answer them).
    pub async fn my_guild(&self, player: &Player) -> Result<MyGuild, Refusal> {
        let (now, me) = (self.now(), player.account);
        let kept = self.db(move |store| store.request_of(me, now)).await?;
        let kept = self.live_requests(kept.into_iter().collect()).await?;
        let profiles = self
            .profiles(&kept.iter().map(|r| row(r.player)).collect::<Vec<_>>())
            .await;
        let request = kept.into_iter().zip(profiles).next().map(request_row_of);
        let invitations = self.my_invitations(player).await?;
        let levels = &self.inner.world.levels;
        let (mut answered, mut unread) = (0, 0);
        if let Ok(Some(guild)) = levels.guild_of(me).await
            && let Ok(facts) = self.guild(guild).await
            && let Some(rank) = facts.rank(me)
        {
            unread = self.unread(guild, me).await?;
            if rank >= GUILD_RIGHTS.answer {
                answered = self.request_rows(guild).await?.len() as u64;
            }
        }
        let badge = invitations.len() as u64 + unread + answered;
        Ok(MyGuild {
            request,
            invitations,
            unread,
            badge,
        })
    }
}

fn request_row_of((r, applicant): (KeptRequest, PublicProfile)) -> GuildRequestRow {
    GuildRequestRow {
        applicant,
        message: r.message,
        sent_at: r.sent_at,
        request: r.post.request,
        signature: r.post.signature,
    }
}

fn row(account: Felt) -> Row {
    Row {
        account,
        since: 0,
        is_new: false,
        last_seen: None,
    }
}

/// A guild's id of a path: from 1, as the indexer takes it.
pub(crate) fn guild_id(text: &str) -> Result<u64, Refusal> {
    let id = text
        .parse::<u64>()
        .ok()
        .filter(|g| (1..=u64::from(u32::MAX)).contains(g));
    id.ok_or_else(|| refused(ErrorCode::NotFound, "no such guild"))
}

pub(crate) fn body<T>(read: serde_json::Result<T>, what: &str) -> Result<T, Refusal> {
    read.map_err(|_| invalid(what))
}

/// A decline (`accept: false`); an acceptance is the chain's redemption, never the service's.
fn declined(text: &str) -> Result<(), Refusal> {
    match body::<AnswerRequest>(serde_json::from_str(text), "not an answer")? {
        AnswerRequest { accept: false } => Ok(()),
        _ => Err(invalid("an acceptance is redeemed on chain, not here")),
    }
}

/// `POST /v1/guilds/{id}/requests`.
pub async fn post_request(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    text: String,
) -> Result<StatusCode, Refusal> {
    let post = body(serde_json::from_str(&text), "not a join request")?;
    social.request_to_join(player, guild_id(&id)?, post).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/guilds/{id}/requests`: one page, the latest first.
pub async fn requests(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
) -> Result<Response, Refusal> {
    let items = social.guild_requests(&player, guild_id(&id)?).await?;
    answer(serde_json::to_string(&Page { items, next: None }))
}

/// `POST /v1/me/request/cancel`: `no-request` when none is pending.
pub async fn cancel_request(State(social): State<Social>, player: Player) -> Result<StatusCode, Refusal> {
    let (now, me) = (social.now(), player.account);
    let pending = social.db(move |store| store.request_of(me, now)).await?;
    let none = || refused(ErrorCode::NoRequest, "no pending request");
    pending.ok_or_else(none)?;
    social.db(move |store| store.drop_request(me, None, None)).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/guilds/{id}/requests/{player}/answer`: a decline, by a member who answers the requests.
pub async fn answer_request(
    State(social): State<Social>,
    player: Player,
    Path((id, applicant)): Path<(String, String)>,
    text: String,
) -> Result<StatusCode, Refusal> {
    let (guild, applicant) = (guild_id(&id)?, address(&applicant)?);
    declined(&text)?;
    let facts = social.member_of(&player, guild).await?;
    Social::ranked(&facts, &player, GUILD_RIGHTS.answer)?;
    let now = social.now();
    let pending = social.db(move |store| store.request_of(applicant, now)).await?;
    let none = || refused(ErrorCode::NoRequest, "no pending request of this player");
    pending.filter(|r| r.guild == guild).ok_or_else(none)?;
    social
        .db(move |store| store.drop_request(applicant, Some(guild), None))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/guilds/{id}/invitations`.
pub async fn post_invitation(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    text: String,
) -> Result<StatusCode, Refusal> {
    let post = body(serde_json::from_str(&text), "not an invitation")?;
    social.invite(player, guild_id(&id)?, post).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/guilds/{id}/invitations`: one page, the latest first.
pub async fn invitations(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
) -> Result<Response, Refusal> {
    let items = social.guild_invitations(&player, guild_id(&id)?).await?;
    answer(serde_json::to_string(&Page { items, next: None }))
}

/// `GET /v1/me/invitations`: one page, the latest first.
pub async fn my_invitations(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    let items = social.my_invitations(&player).await?;
    answer(serde_json::to_string(&Page { items, next: None }))
}

/// `POST /v1/me/invitations/{guild}/answer`: a decline; `not-found` for no open invitation of that guild.
pub async fn answer_invitation(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    text: String,
) -> Result<StatusCode, Refusal> {
    let guild = guild_id(&id)?;
    declined(&text)?;
    let (now, me) = (social.now(), player.account);
    let open = social
        .db(move |store| store.invitations(Some(guild), Some(me), now))
        .await?;
    let none = || refused(ErrorCode::NotFound, "no invitation of this guild");
    open.first().ok_or_else(none)?;
    social.db(move |store| store.drop_invitation(guild, me, None)).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/me/guild`.
pub async fn me(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    answer(serde_json::to_string(&social.my_guild(&player).await?))
}
