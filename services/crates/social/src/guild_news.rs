//! A guild's description and announcements, and the joined read of its page (S5, #1235 part 2; `social.md` 6.3, game-core's
//! `guild.ts`). Both texts are the service's, written by a member whose rank is read from the indexer at its served head
//! (the head is kept with the write, #1235's proposal 2): the description (150 characters) by the ranks with the
//! settings' right (the Leader), an announcement (500 characters, plain text, the 20 latest kept) by a Veteran or above,
//! edited or deleted by its author or the Leader (`editAnnouncementRefusal`). A member's read mark counts their unread
//! announcements: those after it by someone else (`unreadAnnouncements`). `GET /v1/guilds/{id}` joins the indexer's guild
//! (its envelope, card and members) with the service's parts the bearer may see, so the client makes one call.

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::Felt;
use paved_protocol::wire::guild::{Announcement, AnnouncementPost, Announcements, GuildDescription, GuildPage};
use paved_protocol::wire::social::ErrorCode;
use rusqlite::{Connection, OptionalExtension, params};

use crate::guild_requests::{body, guild_id, refused};
use crate::refusal::Refusal;
use crate::rules::{GUILD_ANNOUNCEMENT_MAX, GUILD_DESCRIPTION_MAX, GUILD_RIGHTS};
use crate::store::{self, Store, hex, sql, time};
use crate::world::answer;
use crate::{Player, Social};

/// The announcements a guild keeps: its latest (game-core's `GUILD_ANNOUNCEMENTS_KEPT`).
pub const ANNOUNCEMENTS_KEPT: u32 = 20;

/// The Leader's rank: edits and deletes every announcement.
const LEADER: u8 = 4;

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

    /// Writes `guild`'s description, by `author` whose rank was checked at the indexer's block `head`.
    pub fn keep_description(&self, guild: u64, author: Felt, text: &str, now: u64, head: u64) -> store::Result<()> {
        self.write(|db| {
            db.prepare_cached("INSERT OR REPLACE INTO guild_descriptions VALUES (?1, ?2, ?3, ?4, ?5)")?
                .execute(params![sql(guild), text, hex(author), sql(now), sql(head)])?;
            Ok(())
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

    /// Keeps `author`'s announcement `text` (`name` their name now), checked at the indexer's block `head`, and drops
    /// the guild's past its `ANNOUNCEMENTS_KEPT` latest: the one kept.
    pub fn post_announcement(
        &self,
        guild: u64,
        (author, name): (Felt, Option<String>),
        text: &str,
        now: u64,
        head: u64,
    ) -> store::Result<Announcement> {
        self.write(|db| {
            let tx = db.transaction()?;
            tx.prepare_cached(
                "INSERT INTO guild_announcements (guild, author, author_name, text, at, head) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            )?
            .execute(params![sql(guild), hex(author), name, text, sql(now), sql(head)])?;
            let id = time(tx.last_insert_rowid());
            tx.prepare_cached(
                "DELETE FROM guild_announcements WHERE guild = ?1 AND id NOT IN \
                 (SELECT id FROM guild_announcements WHERE guild = ?1 ORDER BY at DESC, id DESC LIMIT ?2)",
            )?
            .execute(params![sql(guild), ANNOUNCEMENTS_KEPT])?;
            let kept = announcement(&tx, guild, id)?;
            tx.commit()?;
            kept.ok_or_else(|| store::Error::Refused("the announcement was not kept".into()))
        })
    }

    /// Replaces announcement `id`'s text (`None`: deletes it), checked at the indexer's block `head`: the one edited.
    pub fn edit_announcement(
        &self,
        guild: u64,
        id: u64,
        text: Option<&str>,
        now: u64,
        head: u64,
    ) -> store::Result<Option<Announcement>> {
        self.write(|db| {
            let Some(text) = text else {
                db.prepare_cached("DELETE FROM guild_announcements WHERE guild = ?1 AND id = ?2")?
                    .execute([sql(guild), sql(id)])?;
                return Ok(None);
            };
            db.prepare_cached(
                "UPDATE guild_announcements SET text = ?3, edited_at = ?4, head = ?5 WHERE guild = ?1 AND id = ?2",
            )?
            .execute(params![sql(guild), sql(id), text, sql(now), sql(head)])?;
            Ok(announcement(db, guild, id)?)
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

/// Why an announcement's text is refused (game-core's `announcementTextRefusal`): blank, or over 500 characters.
fn text_refusal(text: &str) -> Result<(), Refusal> {
    if text.trim().is_empty() {
        return Err(refused(ErrorCode::AnnouncementEmpty, "an announcement with no text"));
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

    /// Writes `guild`'s description, for a member with the settings' right at the indexer's head.
    pub async fn describe(&self, player: &Player, guild: u64, text: String) -> Result<GuildDescription, Refusal> {
        let facts = self.member_of(player, guild).await?;
        if facts.rank(player.account) < Some(GUILD_RIGHTS.settings) {
            return Err(rank_refused());
        }
        if text.encode_utf16().count() > GUILD_DESCRIPTION_MAX as usize {
            return Err(refused(
                ErrorCode::DescriptionLength,
                "a description of at most 150 characters",
            ));
        }
        let (now, author, head) = (self.now(), player.account, facts.head);
        self.db(move |store| store.keep_description(guild, author, &text, now, head))
            .await?;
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

    /// Posts `player`'s announcement (game-core's `postAnnouncementRefusal`), its text trimmed.
    pub async fn announce(&self, player: &Player, guild: u64, text: &str) -> Result<Announcement, Refusal> {
        let facts = self.member_of(player, guild).await?;
        if facts.rank(player.account) < Some(GUILD_RIGHTS.post) {
            return Err(rank_refused());
        }
        text_refusal(text)?;
        let author = (player.account, self.facts(player.account).await?.name);
        let (text, now, head) = (text.trim().to_owned(), self.now(), facts.head);
        self.db(move |store| store.post_announcement(guild, author, &text, now, head))
            .await
    }

    /// Edits (`text`) or deletes (`None`) announcement `id` (game-core's `editAnnouncementRefusal`): the one edited.
    pub async fn edit_announcement(
        &self,
        player: &Player,
        (guild, id): (u64, u64),
        text: Option<String>,
    ) -> Result<Option<Announcement>, Refusal> {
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
        let (text, now, head) = (text.map(|t| t.trim().to_owned()), self.now(), facts.head);
        self.db(move |store| store.edit_announcement(guild, id, text.as_deref(), now, head))
            .await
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

/// `PUT /v1/guilds/{id}/description`: `{ "text" }`, answered with the description kept.
pub async fn describe(
    State(social): State<Social>,
    player: Player,
    Path(id): Path<String>,
    text: String,
) -> Result<Response, Refusal> {
    let post: GuildDescription = body(serde_json::from_str(&text), "not a description")?;
    let kept = social.describe(&player, guild_id(&id)?, post.text).await?;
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
        &social.announce(&player, guild_id(&id)?, &post.text).await?,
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
    let edited = social.edit_announcement(&player, at, Some(post.text)).await?;
    let none = || refused(ErrorCode::NotFound, "no such announcement");
    answer(serde_json::to_string(&edited.ok_or_else(none)?))
}

/// `POST /v1/guilds/{id}/announcements/{n}/delete`.
pub async fn delete(
    State(social): State<Social>,
    player: Player,
    Path((id, n)): Path<(String, String)>,
) -> Result<StatusCode, Refusal> {
    let at = (guild_id(&id)?, announcement_id(&n)?);
    social.edit_announcement(&player, at, None).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/guilds/{id}/announcements/read`.
pub async fn read(State(social): State<Social>, player: Player, Path(id): Path<String>) -> Result<StatusCode, Refusal> {
    social.read_news(&player, guild_id(&id)?).await?;
    Ok(StatusCode::NO_CONTENT)
}
