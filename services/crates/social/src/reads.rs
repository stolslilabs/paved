//! The read marks and the Chat tab's overview (#1233 part 10; `ChatSource`'s `overview`, `markRead`, `seeNotice` and
//! `visitChat`, game-core's `unreadMessages` and `chatBadge`). A read mark is the conversation's last message id when
//! the player read it: a message is unread when it comes after it, is another's, is not deleted and is of an author
//! the player neither blocks nor mutes. The World's unread messages are counted, never badged; the guild's and the
//! private conversations' join the overview and its badge with S4 (#1234).

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::wire::chat::{ChatKind, ChatOverview, ChatRow, ConversationSummary};
use rusqlite::{Connection, OptionalExtension, params};

use crate::refusal::Refusal;
use crate::store::{hex, sql};
use crate::world::{self, WORLD, answer};
use crate::{Player, Social};

/// The World's messages `?1` has not read (`unreadMessages`).
const UNREAD: &str = concat!(
    "SELECT count(*) FROM messages WHERE conversation = 'world' AND author <> ?1 AND deleted_at IS NULL \
     AND id > coalesce((SELECT message FROM reads WHERE player = ?1 AND conversation = 'world'), 0) AND ",
    world::shown!()
);

/// What `me` (`""` a guest) is shown of the World as one snapshot: the authors they hide (they block or mute), the
/// last message they see, their read mark, their unread count (0 for a guest) and the World's last event, which the
/// count includes.
#[derive(Default)]
pub(crate) struct Seen {
    pub hidden: std::collections::HashSet<String>,
    pub last: Option<ChatRow>,
    pub mark: i64,
    pub unread: u64,
    pub seq: u64,
}

pub(crate) fn seen(db: &Connection, me: &str) -> rusqlite::Result<Seen> {
    let snapshot = db.unchecked_transaction()?;
    let mut hidden = snapshot.prepare_cached(
        "SELECT blocked FROM blocks WHERE blocker = ?1 UNION SELECT muted FROM mutes WHERE muter = ?1",
    )?;
    let hidden = hidden.query_map([me], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
    let mark = "SELECT message FROM reads WHERE player = ?1 AND conversation = 'world'";
    let mark = snapshot
        .prepare_cached(mark)?
        .query_row([me], |r| r.get(0))
        .optional()?;
    Ok(Seen {
        hidden,
        last: world::last_row(&snapshot, me)?,
        mark: mark.unwrap_or(0),
        unread: unread(&snapshot, me)?,
        seq: crate::events::head(&snapshot, WORLD)?,
    })
}

/// `me`'s unread count of the World; 0 for a guest.
pub(crate) fn unread(db: &Connection, me: &str) -> rusqlite::Result<u64> {
    if me.is_empty() {
        return Ok(0);
    }
    let count: i64 = db.prepare_cached(UNREAD)?.query_row([me], |r| r.get(0))?;
    Ok(count.try_into().unwrap_or(0))
}

/// The World as the Chat tab lists it for `me`.
pub(crate) fn world_summary(last: Option<ChatRow>, unread: u64) -> ConversationSummary {
    ConversationSummary {
        id: WORLD.into(),
        kind: ChatKind::World,
        guild: None,
        other: None,
        last,
        unread,
    }
}

impl Social {
    /// `player`'s Chat tab: the World, no request and a badge of 0 until S4 (`chatBadge`: the World never badges).
    pub async fn overview(&self, player: Player) -> Result<ChatOverview, Refusal> {
        let me = hex(player.account);
        let (last, unread, notice_seen) = self
            .db(move |store| {
                store.read(|db| {
                    let snapshot = db.unchecked_transaction()?;
                    let notice = "SELECT notice_seen_at IS NOT NULL FROM players WHERE account = ?1";
                    let notice = snapshot.query_row(notice, [&me], |r| r.get(0)).optional()?;
                    let last = world::last_row(&snapshot, &me)?;
                    Ok((last, unread(&snapshot, &me)?, notice.unwrap_or(false)))
                })
            })
            .await?;
        Ok(ChatOverview {
            conversations: vec![world_summary(last, unread)],
            requests: Vec::new(),
            badge: 0,
            notice_seen,
        })
    }

    /// `player` read the World up to now: its last message is their mark (a mark never goes back). Their sockets read
    /// it again.
    pub async fn mark_read(&self, player: Player) -> Result<(), Refusal> {
        let me = hex(player.account);
        self.db(move |store| {
            store.write(|db| {
                db.execute(
                    "INSERT INTO reads (player, conversation, message) \
                     SELECT ?1, 'world', coalesce(max(id), 0) FROM messages WHERE conversation = 'world' \
                     ON CONFLICT (player, conversation) DO UPDATE SET message = max(message, excluded.message)",
                    [&me],
                )?;
                store.marked(&me);
                Ok(())
            })
        })
        .await
    }

    /// Keeps when `player` first did something (`column`, a time of `players`): now, unless kept before.
    async fn first(&self, player: Player, column: &'static str) -> Result<(), Refusal> {
        let (me, now) = (hex(player.account), self.now());
        let update = format!("UPDATE players SET {column} = coalesce({column}, ?2) WHERE account = ?1");
        self.db(move |store| store.write(|db| Ok(db.execute(&update, params![me, sql(now)]).map(drop)?)))
            .await
    }
}

/// `GET /v1/chat`: the Chat tab of the session's player.
pub async fn overview(State(social): State<Social>, player: Player) -> Result<Response, Refusal> {
    answer(serde_json::to_string(&social.overview(player).await?))
}

/// `POST /v1/conversations/world/read` (`markRead`).
pub async fn read(State(social): State<Social>, player: Player) -> Result<StatusCode, Refusal> {
    social.mark_read(player).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/me/notice-seen` (`seeNotice`): the private messages' notice is seen, for good.
pub async fn notice_seen(State(social): State<Social>, player: Player) -> Result<StatusCode, Refusal> {
    social.first(player, "notice_seen_at").await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/me/chat-visited` (`visitChat`): the first time the player opened the Chat tab is kept.
pub async fn chat_visited(State(social): State<Social>, player: Player) -> Result<StatusCode, Refusal> {
    social.first(player, "chat_visited_at").await?;
    Ok(StatusCode::NO_CONTENT)
}
