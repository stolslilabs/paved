//! A guild's description and announcements, and the joined read of its page (S5, #1235 part 2; `social.md` 6.3, game-core's
//! `guild.ts`). Both texts are the service's, written by a member whose rank is read from the indexer at its served head
//! (the head is kept with the write, #1235's proposal 2): the description (150 characters) by the ranks with the
//! settings' right (the Leader), an announcement (500 characters, plain text, the 20 latest kept) by a Veteran or above,
//! edited or deleted by its author or the Leader (`editAnnouncementRefusal`). A member's read mark counts their unread
//! announcements: those after it by someone else (`unreadAnnouncements`). `GET /v1/guilds/{id}` joins the indexer's guild
//! (its envelope, card and members) with the service's parts the bearer may see, so the client makes one call.
//!
//! Each text is signed by its author (`social.md` 6.3) as a `WorldMessage` on `guild:<id>:announcements` (or
//! `guild:<id>:description`): the text's hash, `reply_to` the announcement edited or deleted, a time within 5 minutes and
//! a counter that rises for each author and guild, so a signed text cannot be replayed or moved to another guild or
//! announcement. The service checks the form, then game-core's refusals, then the signature, and keeps the message and
//! its signature with the text.

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::wire::guild::{Announcement, AnnouncementPost, Announcements, GuildDescription, GuildPage};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, TypedMessage, string_hash};
use rusqlite::{Connection, OptionalExtension, params};

use crate::guild_requests::{body, guild_id, refused};
use crate::private::invalid;
use crate::refusal::Refusal;
use crate::rules::{GUILD_ANNOUNCEMENT_MAX, GUILD_DESCRIPTION_MAX, GUILD_RIGHTS};
use crate::store::{self, Store, hex, sql, time};
use crate::world::{SKEW_S, answer};
use crate::{Player, Social};

/// The announcements a guild keeps: its latest (game-core's `GUILD_ANNOUNCEMENTS_KEPT`).
pub const ANNOUNCEMENTS_KEPT: u32 = 20;

/// The Leader's rank: edits and deletes every announcement.
const LEADER: u8 = 4;

/// The kinds of guild text, the last part of the conversation their `WorldMessage` names (`guild:<id>:<kind>`).
const ANNOUNCEMENTS: &str = "announcements";
const DESCRIPTION: &str = "description";

const ANNOUNCEMENT: &str = "SELECT id, author, author_name, text, at, edited_at FROM guild_announcements";

fn announcement_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<Announcement> {
    Ok(Announcement {
        id: time(r.get(0)?),
        author: r.get(1)?,
        author_name: r.get(2)?,
        text: r.get(3)?,
        at: time(r.get(4)?),
        edited_at: r.get::<_, Option<i64>>(5)?.map(time),
    })
}

fn announcement(db: &Connection, guild: u64, id: u64) -> rusqlite::Result<Option<Announcement>> {
    let query = format!("{ANNOUNCEMENT} WHERE guild = ?1 AND id = ?2");
    db.prepare_cached(&query)?
        .query_row([sql(guild), sql(id)], announcement_row)
        .optional()
}

/// A guild text's signature as kept: its author, the counter it raises, its `WorldMessage` and its signature as JSON.
pub struct SignedText {
    pub author: Felt,
    pub counter: u128,
    pub message: String,
    pub signature: String,
}

impl SignedText {
    pub fn of(post: &AnnouncementPost) -> store::Result<SignedText> {
        let json = |written: serde_json::Result<String>| written.map_err(|e| store::Error::Refused(e.to_string()));
        Ok(SignedText {
            author: post.message.sender,
            counter: post.message.counter,
            message: json(serde_json::to_string(&post.message))?,
            signature: json(serde_json::to_string(&post.signature))?,
        })
    }
}

/// A signed write's outcome: done, or nothing written because its counter did not rise (a replay).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Written<T> {
    Done(T),
    Replayed,
}

/// Raises `signed`'s author's counter in `guild`: false, and nothing changed, when it does not rise.
fn raise(db: &Connection, guild: u64, signed: &SignedText) -> rusqlite::Result<bool> {
    let query = "SELECT counter FROM guild_text_counters WHERE guild = ?1 AND author = ?2";
    let last: Option<String> = db
        .query_row(query, params![sql(guild), hex(signed.author)], |r| r.get(0))
        .optional()?;
    if last
        .and_then(|c| c.parse::<u128>().ok())
        .is_some_and(|c| c >= signed.counter)
    {
        return Ok(false);
    }
    db.prepare_cached("INSERT OR REPLACE INTO guild_text_counters VALUES (?1, ?2, ?3)")?
        .execute(params![sql(guild), hex(signed.author), signed.counter.to_string()])?;
    Ok(true)
}

impl Store {
    /// `guild`'s description, `None` while none was written.
    pub fn description(&self, guild: u64) -> store::Result<Option<GuildDescription>> {
        self.read(|db| {
            let query = "SELECT text, edited_at FROM guild_descriptions WHERE guild = ?1";
            let row = |r: &rusqlite::Row<'_>| {
                Ok(GuildDescription {
                    text: r.get(0)?,
                    edited_at: Some(time(r.get(1)?)),
                })
            };
            Ok(db.prepare_cached(query)?.query_row([sql(guild)], row).optional()?)
        })
    }

    /// Writes `guild`'s description with its signature, its author's rank checked at the indexer's block `head`.
    pub fn keep_description(
        &self,
        guild: u64,
        signed: &SignedText,
        text: &str,
        now: u64,
        head: u64,
    ) -> store::Result<Written<()>> {
        self.write(|db| {
            let tx = db.transaction()?;
            if !raise(&tx, guild, signed)? {
                return Ok(Written::Replayed);
            }
            tx.prepare_cached("INSERT OR REPLACE INTO guild_descriptions VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)")?
                .execute(params![
                    sql(guild),
                    text,
                    hex(signed.author),
                    sql(now),
                    sql(head),
                    signed.message,
                    signed.signature
                ])?;
            tx.commit()?;
            Ok(Written::Done(()))
        })
    }

    /// `guild`'s announcements, the newest first.
    pub fn announcements(&self, guild: u64) -> store::Result<Vec<Announcement>> {
        self.read(|db| {
            let query = format!("{ANNOUNCEMENT} WHERE guild = ?1 ORDER BY at DESC, id DESC LIMIT ?2");
            let mut statement = db.prepare_cached(&query)?;
            let rows = statement.query_map(params![sql(guild), ANNOUNCEMENTS_KEPT], announcement_row)?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// `guild`'s announcement `id`, `None` for none.
    pub fn announcement(&self, guild: u64, id: u64) -> store::Result<Option<Announcement>> {
        self.read(|db| Ok(announcement(db, guild, id)?))
    }

    /// Keeps the signed announcement `text` (`name` its author's name now), checked at the indexer's block `head`, and
    /// drops the guild's past its `ANNOUNCEMENTS_KEPT` latest: the one kept.
    pub fn post_announcement(
        &self,
        guild: u64,
        (signed, name): (&SignedText, Option<String>),
        text: &str,
        now: u64,
        head: u64,
    ) -> store::Result<Written<Announcement>> {
        self.write(|db| {
            let tx = db.transaction()?;
            if !raise(&tx, guild, signed)? {
                return Ok(Written::Replayed);
            }
            tx.prepare_cached(
                "INSERT INTO guild_announcements (guild, author, author_name, text, at, head, message, signature) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            )?
            .execute(params![
                sql(guild),
                hex(signed.author),
                name,
                text,
                sql(now),
                sql(head),
                signed.message,
                signed.signature
            ])?;
            let id = time(tx.last_insert_rowid());
            tx.prepare_cached(
                "DELETE FROM guild_announcements WHERE guild = ?1 AND id NOT IN \
                 (SELECT id FROM guild_announcements WHERE guild = ?1 ORDER BY at DESC, id DESC LIMIT ?2)",
            )?
            .execute(params![sql(guild), ANNOUNCEMENTS_KEPT])?;
            let kept = announcement(&tx, guild, id)?;
            tx.commit()?;
            let kept = kept.ok_or_else(|| store::Error::Refused("the announcement was not kept".into()))?;
            Ok(Written::Done(kept))
        })
    }

    /// Replaces announcement `id`'s text with the signed `text` (`None`: deletes it), checked at the indexer's block
    /// `head`: the one edited (`None` once deleted, or for none).
    pub fn edit_announcement(
        &self,
        (guild, id): (u64, u64),
        signed: &SignedText,
        text: Option<&str>,
        now: u64,
        head: u64,
    ) -> store::Result<Written<Option<Announcement>>> {
        self.write(|db| {
            let tx = db.transaction()?;
            if !raise(&tx, guild, signed)? {
                return Ok(Written::Replayed);
            }
            if let Some(text) = text {
                tx.prepare_cached(
                    "UPDATE guild_announcements SET text = ?3, edited_at = ?4, head = ?5, message = ?6, \
                     signature = ?7 WHERE guild = ?1 AND id = ?2",
                )?
                .execute(params![
                    sql(guild),
                    sql(id),
                    text,
                    sql(now),
                    sql(head),
                    signed.message,
                    signed.signature
                ])?;
            } else {
                tx.prepare_cached("DELETE FROM guild_announcements WHERE guild = ?1 AND id = ?2")?
                    .execute([sql(guild), sql(id)])?;
            }
            let edited = announcement(&tx, guild, id)?;
            tx.commit()?;
            Ok(Written::Done(edited))
        })
    }

    /// `player`'s unread announcements of `guild`: after their read mark, by someone else.
    pub fn unread_announcements(&self, guild: u64, player: Felt) -> store::Result<u64> {
        self.read(|db| {
            let query = "SELECT count(*) FROM guild_announcements WHERE guild = ?1 AND author != ?2 AND at > \
                         coalesce((SELECT read_at FROM guild_reads WHERE guild = ?1 AND player = ?2), 0)";
            Ok(time(
                db.query_row(query, params![sql(guild), hex(player)], |r| r.get(0))?,
            ))
        })
    }

    /// Marks `guild`'s announcements read by `player` at `now`.
    pub fn read_announcements(&self, guild: u64, player: Felt, now: u64) -> store::Result<()> {
        self.write(|db| {
            db.prepare_cached("INSERT OR REPLACE INTO guild_reads VALUES (?1, ?2, ?3)")?
                .execute(params![sql(guild), hex(player), sql(now)])?;
            Ok(())
        })
    }
}

/// Why an announcement's text is refused (game-core's `announcementTextRefusal`): blank, or over 500 characters; and
/// `invalid` for spaces around it. The service keeps a text as its author signed it, never changed: the client trims it
/// before signing (as the mock keeps it), so the text kept is always the one whose hash the kept message signs.
fn text_refusal(text: &str) -> Result<(), Refusal> {
    if text.trim().is_empty() {
        return Err(refused(ErrorCode::AnnouncementEmpty, "an announcement with no text"));
    }
    if text.trim() != text {
        return Err(invalid("an announcement is signed trimmed"));
    }
    if text.encode_utf16().count() > GUILD_ANNOUNCEMENT_MAX as usize {
        return Err(refused(
            ErrorCode::AnnouncementLength,
            "an announcement of at most 500 characters",
        ));
    }
    Ok(())
}

fn rank_refused() -> Refusal {
    refused(ErrorCode::Rank, "not a rank that may")
}

impl Social {
    /// `guild`'s description: "" and never edited while none was written.
    async fn description_of(&self, guild: u64) -> Result<GuildDescription, Refusal> {
        let kept = self.db(move |store| store.description(guild)).await?;
        Ok(kept.unwrap_or(GuildDescription {
            text: String::new(),
            edited_at: None,
        }))
    }

    /// The form of `post`, a text of `guild`'s `kind` (`announcements` or `description`) aimed at `reply_to`: a
    /// `WorldMessage` of `player`'s, on `guild:<id>:<kind>`, of the text sent, within `SKEW_S` of now.
    fn text_form(
        &self,
        player: &Player,
        (guild, kind, reply_to): (u64, &str, u64),
        post: &AnnouncementPost,
    ) -> Result<(), Refusal> {
        let m = &post.message;
        if m.conversation != format!("guild:{guild}:{kind}") || m.reply_to != Felt::from(reply_to) {
            return Err(invalid("signed for another guild, text or announcement"));
        }
        if m.sender != player.account {
            return Err(invalid("a text signed by the session's account"));
        }
        if string_hash(&post.text) != m.text_hash {
            return Err(invalid("the text is not the one signed"));
        }
        if m.at.abs_diff(self.now()) > SKEW_S {
            return Err(invalid("the text's time is not within 5 minutes of the service's"));
        }
        Ok(())
    }

    /// `post`'s signature, checked with `player`'s key: its form as kept.
    async fn signed_text(&self, player: &Player, post: &AnnouncementPost) -> Result<SignedText, Refusal> {
        let hash = post.message.message_hash(self.inner.login.chain_id, player.account);
        self.signed_by(player, hash, post.signature).await?;
        SignedText::of(post).map_err(Refusal::from)
    }

    /// Writes `guild`'s signed description, for a member with the settings' right at the indexer's head.
    pub async fn describe(
        &self,
        player: &Player,
        guild: u64,
        post: AnnouncementPost,
    ) -> Result<GuildDescription, Refusal> {
        self.text_form(player, (guild, DESCRIPTION, 0), &post)?;
        let facts = self.member_of(player, guild).await?;
        if facts.rank(player.account) < Some(GUILD_RIGHTS.settings) {
            return Err(rank_refused());
        }
        if post.text.encode_utf16().count() > GUILD_DESCRIPTION_MAX as usize {
            return Err(refused(
                ErrorCode::DescriptionLength,
                "a description of at most 150 characters",
            ));
        }
        let signed = self.signed_text(player, &post).await?;
        let (now, head) = (self.now(), facts.head);
        let written = self
            .db(move |store| store.keep_description(guild, &signed, &post.text, now, head))
            .await?;
        written_or_replayed(written)?;
        self.description_of(guild).await
    }

    /// `guild`'s announcements and `me`'s unread count.
    async fn news(&self, guild: u64, me: Felt) -> Result<Announcements, Refusal> {
        let announcements = self.db(move |store| store.announcements(guild)).await?;
        let unread = self.db(move |store| store.unread_announcements(guild, me)).await?;
        Ok(Announcements { announcements, unread })
    }

    /// `guild`'s announcements, for one of its members.
    pub async fn announcements(&self, player: &Player, guild: u64) -> Result<Announcements, Refusal> {
        self.member_of(player, guild).await?;
        self.news(guild, player.account).await
    }

    /// Posts `player`'s signed announcement (game-core's `postAnnouncementRefusal`), its text as signed.
    pub async fn announce(&self, player: &Player, guild: u64, post: AnnouncementPost) -> Result<Announcement, Refusal> {
        self.text_form(player, (guild, ANNOUNCEMENTS, 0), &post)?;
        let facts = self.member_of(player, guild).await?;
        if facts.rank(player.account) < Some(GUILD_RIGHTS.post) {
            return Err(rank_refused());
        }
        text_refusal(&post.text)?;
        let signed = self.signed_text(player, &post).await?;
        let name = self.facts(player.account).await?.name;
        let (text, now, head) = (post.text, self.now(), facts.head);
        let written = self
            .db(move |store| store.post_announcement(guild, (&signed, name), &text, now, head))
            .await?;
        written_or_replayed(written)
    }

    /// Edits announcement `id` with `post`'s signed text, or deletes it (`delete`, the text signed ""; game-core's
    /// `editAnnouncementRefusal`): the one edited.
    pub async fn edit_announcement(
        &self,
        player: &Player,
        (guild, id): (u64, u64),
        post: AnnouncementPost,
        delete: bool,
    ) -> Result<Option<Announcement>, Refusal> {
        self.text_form(player, (guild, ANNOUNCEMENTS, id), &post)?;
        if delete && !post.text.is_empty() {
            return Err(invalid("a deletion signs the empty text"));
        }
        let text = (!delete).then_some(post.text.clone());
        let facts = self.member_of(player, guild).await?;
        let kept = self.db(move |store| store.announcement(guild, id)).await?;
        let kept = kept.ok_or_else(|| refused(ErrorCode::NotFound, "no such announcement"))?;
        let rank = facts.rank(player.account);
        if rank < Some(GUILD_RIGHTS.post) {
            return Err(rank_refused());
        }
        if rank < Some(LEADER) && kept.author != hex(player.account) {
            return Err(refused(ErrorCode::NotAuthor, "another member's announcement"));
        }
        if let Some(text) = &text {
            text_refusal(text)?;
        }
        let signed = self.signed_text(player, &post).await?;
        let (now, head) = (self.now(), facts.head);
        let written = self
            .db(move |store| store.edit_announcement((guild, id), &signed, text.as_deref(), now, head))
            .await?;
        written_or_replayed(written)
    }

    /// Marks `guild`'s announcements read by one of its members.
    pub async fn read_news(&self, player: &Player, guild: u64) -> Result<(), Refusal> {
        self.member_of(player, guild).await?;
        let (now, me) = (self.now(), player.account);
        self.db(move |store| store.read_announcements(guild, me, now)).await
    }

    /// `me`'s unread announcements of `guild`.
    pub(crate) async fn unread(&self, guild: u64, me: Felt) -> Result<u64, Refusal> {
        self.db(move |store| store.unread_announcements(guild, me)).await
    }

    /// `guild`'s page as `viewer` (`None`: anyone) sees it.
    pub async fn guild_view(&self, viewer: Option<&Player>, guild: u64) -> Result<GuildPage, Refusal> {
        let facts = self.guild(guild).await?;
        let read = facts.answer.clone();
        let indexer = read.ok_or_else(|| Refusal::internal(&"a guild read with no indexer answer"))?;
        let description = self.description_of(guild).await?;
        let me = viewer.map(|v| v.account);
        let rank = me.and_then(|me| facts.rank(me));
        let (mut page, now) = (
            GuildPage {
                guild: indexer,
                description,
                announcements: None,
                invitations: None,
                requests: None,
                badge: 0,
            },
            self.now(),
        );
        let (Some(me), Some(rank)) = (me, rank) else {
            return Ok(page);
        };
        let news = self.news(guild, me).await?;
        if rank >= GUILD_RIGHTS.invite {
            let kept = self.db(move |store| store.invitations(Some(guild), None, now)).await?;
            page.invitations = Some(self.invitation_rows(kept).await?);
        }
        if rank >= GUILD_RIGHTS.answer {
            page.requests = Some(self.request_rows(guild).await?);
        }
        let held = self.db(move |store| store.invitations(None, Some(me), now)).await?;
        let held = self.invitation_rows(held).await?.len() as u64;
        let requests = page.requests.as_ref().map_or(0, Vec::len) as u64;
        page.badge = held + news.unread + requests;
        page.announcements = Some(news);
        Ok(page)
    }
}

/// A signed write's result: `invalid` for a replay (its counter did not rise).
fn written_or_replayed<T>(written: Written<T>) -> Result<T, Refusal> {
    match written {
        Written::Done(kept) => Ok(kept),
        Written::Replayed => Err(invalid("the counter must rise")),
    }
}

/// An announcement's number of a path.
fn announcement_id(text: &str) -> Result<u64, Refusal> {
    let id = text.parse::<u64>().ok().filter(|n| (1..=i64::MAX as u64).contains(n));
    id.ok_or_else(|| refused(ErrorCode::NotFound, "no such announcement"))
}

/// `GET /v1/guilds/{id}`: the joined read; a bearer is optional.
pub async fn page(
    State(social): State<Social>,
    viewer: Option<Player>,
    Path(id): Path<String>,
) -> Result<Response, Refusal> {
    let page = social.guild_view(viewer.as_ref(), guild_id(&id)?).await?;
    answer(serde_json::to_string(&page))
}

/// `GET /v1/guilds/{id}/description`: anyone's; `not-found` for no live guild.
pub async fn description(State(social): State<Social>, Path(id): Path<String>) -> Result<Response, Refusal> {
    let guild = guild_id(&id)?;
    social.guild(guild).await?;
    answer(serde_json::to_string(&social.description_of(guild).await?))
}

/// `PUT /v1/guilds/{id}/description`: an `AnnouncementPost`, answered with the description kept.
pub async fn describe(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    text: String,
) -> Result<Response, Refusal> {
    let post = body(serde_json::from_str(&text), "not a signed description")?;
    let kept = social.describe(&player, guild_id(&id)?, post).await?;
    answer(serde_json::to_string(&kept))
}

/// `GET /v1/guilds/{id}/announcements`.
pub async fn announcements(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
) -> Result<Response, Refusal> {
    answer(serde_json::to_string(
        &social.announcements(&player, guild_id(&id)?).await?,
    ))
}

/// `POST /v1/guilds/{id}/announcements`: answered with the announcement kept.
pub async fn post(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    text: String,
) -> Result<Response, Refusal> {
    let post: AnnouncementPost = body(serde_json::from_str(&text), "not an announcement")?;
    answer(serde_json::to_string(
        &social.announce(&player, guild_id(&id)?, post).await?,
    ))
}

/// `PUT /v1/guilds/{id}/announcements/{n}`: answered with the announcement edited.
pub async fn edit(
    State(social): State<Social>,
    player: Player,
    Path((id, n)): Path<(String, String)>,
    text: String,
) -> Result<Response, Refusal> {
    let post: AnnouncementPost = body(serde_json::from_str(&text), "not an announcement")?;
    let at = (guild_id(&id)?, announcement_id(&n)?);
    let edited = social.edit_announcement(&player, at, post, false).await?;
    let none = || refused(ErrorCode::NotFound, "no such announcement");
    answer(serde_json::to_string(&edited.ok_or_else(none)?))
}

/// `POST /v1/guilds/{id}/announcements/{n}/delete`: an `AnnouncementPost` signing the empty text.
pub async fn delete(
    State(social): State<Social>,
    player: Player,
    Path((id, n)): Path<(String, String)>,
    text: String,
) -> Result<StatusCode, Refusal> {
    let post: AnnouncementPost = body(serde_json::from_str(&text), "not a signed deletion")?;
    let at = (guild_id(&id)?, announcement_id(&n)?);
    social.edit_announcement(&player, at, post, true).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/guilds/{id}/announcements/read`.
pub async fn read(State(social): State<Social>, player: Player, Path(id): Path<String>) -> Result<StatusCode, Refusal> {
    social.read_news(&player, guild_id(&id)?).await?;
    Ok(StatusCode::NO_CONTENT)
}
