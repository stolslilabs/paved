//! The socket (#1233 part 5; `social.md` 5.2, `services.md` 8): `GET /v1/socket`, one per open client, for messages
//! only. Its first frame is `auth` with the session's token (never in the URL); a socket whose first frame is another
//! is a guest's and reads the World only. No frame writes: a message is sent over HTTP. Each conversation has one
//! broadcast in the process (`Hub`), and each event a sequence number of its conversation, kept in the store, so that a
//! client that reconnects with `after` is sent what it missed, or told to `resync` when the gap passes `EVENTS_KEPT`. A
//! reader `BACKLOG` events behind, or whose frame waits `SEND` to go, is dropped; a ping every `PING` keeps the socket,
//! one silent for two is closed. Guilds and private conversations join with S4 (#1234).
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::extract::State;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::response::Response;
use futures_util::stream::{BoxStream, SelectAll, StreamExt, unfold};
use paved_protocol::wire::chat::{ChatHead, ChatKind, ChatRow, ConversationSummary};
use paved_protocol::wire::social::{ClientFrame, ErrorCode, ServerFrame};
use rusqlite::{Connection, OptionalExtension, params};
use tokio::sync::broadcast::{self, error::RecvError};
use tokio::time::{Instant, interval, timeout};

use crate::refusal::Refusal;
use crate::store::hex;
use crate::world::{self, WORLD};
use crate::{Player, Social};

/// The events kept per conversation: a resume from further back is told to `resync`.
pub const EVENTS_KEPT: u64 = 1_000;
/// The events a conversation's broadcast holds for its slowest reader.
pub const BACKLOG: usize = 256;
/// The first frame comes within this.
const FIRST_FRAME: Duration = Duration::from_secs(10);
const PING: Duration = Duration::from_secs(30);
const SEND: Duration = Duration::from_secs(10);
/// A client's frame, at most (bytes).
const FRAME_MAX: usize = 4_096;

/// An event as every reader of its conversation shares it, its rows as a guest sees them; each socket makes it its
/// reader's (`Reader::frame`).
#[derive(Debug)]
pub struct Event {
    pub conversation: String,
    pub seq: u64,
    pub kind: Kind,
    /// The conversation's last message after the event.
    pub last: Option<ChatRow>,
    /// After a message, when its author may write next.
    pub next_send_at: Option<u64>,
}

#[derive(Debug)]
pub enum Kind {
    Message(ChatRow),
    Deleted(String),
}

/// The broadcasts, one per conversation followed.
#[derive(Default)]
pub struct Hub(Mutex<HashMap<String, broadcast::Sender<Arc<Event>>>>);

impl Hub {
    fn senders(&self) -> std::sync::MutexGuard<'_, HashMap<String, broadcast::Sender<Arc<Event>>>> {
        self.0.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Sends `event` to its conversation's readers. Called under the store's writer, so events go out in `seq` order.
    pub fn publish(&self, event: Event) {
        if let Some(sender) = self.senders().get(&event.conversation) {
            let _ = sender.send(Arc::new(event));
        }
    }

    fn subscribe(&self, conversation: &str) -> broadcast::Receiver<Arc<Event>> {
        let mut senders = self.senders();
        let sender = senders.entry(conversation.to_owned());
        sender.or_insert_with(|| broadcast::channel(BACKLOG).0).subscribe()
    }
}

/// Numbers an event of `conversation` about `message` (in the writer's transaction): its `seq`. Drops the events past
/// the latest `EVENTS_KEPT`.
pub fn record(db: &Connection, conversation: &str, message: i64, deleted: bool) -> rusqlite::Result<u64> {
    let seq = head(db, conversation)? + 1;
    db.prepare_cached("INSERT INTO events (conversation, seq, message, deleted) VALUES (?1, ?2, ?3, ?4)")?
        .execute(params![conversation, seq as i64, message, deleted])?;
    db.prepare_cached("DELETE FROM events WHERE conversation = ?1 AND seq <= ?2")?
        .execute(params![conversation, seq.saturating_sub(EVENTS_KEPT) as i64])?;
    Ok(seq)
}

/// The last `seq` of `conversation`, 0 before its first event.
fn head(db: &Connection, conversation: &str) -> rusqlite::Result<u64> {
    let seq: Option<i64> = db
        .prepare_cached("SELECT max(seq) FROM events WHERE conversation = ?1")?
        .query_row([conversation], |r| r.get(0))?;
    Ok(seq.unwrap_or(0).try_into().unwrap_or(0))
}

/// The World's events after `after`, as they read now (a message since deleted has no body: its deletion follows);
/// `None` when some are no longer kept, or `after` is past the last.
fn since(db: &Connection, after: u64) -> rusqlite::Result<Option<Vec<Event>>> {
    let oldest: Option<i64> = db.query_row("SELECT min(seq) FROM events WHERE conversation = ?1", [WORLD], |r| {
        r.get(0)
    })?;
    let last = head(db, WORLD)?;
    if after > last || oldest.is_some_and(|oldest| after + 1 < oldest as u64) {
        return Ok(None);
    }
    let latest = world::last_row(db, "")?;
    let mut events = db
        .prepare_cached("SELECT seq, message, deleted FROM events WHERE conversation = ?1 AND seq > ?2 ORDER BY seq")?;
    let mut message = db.prepare_cached(&format!("{} AND id = ?2", world::ROWS))?;
    let rows = events.query_map(params![WORLD, after as i64], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get(2)?))
    });
    let mut out = Vec::new();
    for found in rows? {
        let (seq, id, deleted): (i64, i64, bool) = found?;
        let kind = match deleted {
            true => Some(Kind::Deleted(id.to_string())),
            false => message
                .query_row(params!["", id], |r| world::row("", r))
                .optional()?
                .map(Kind::Message),
        };
        let (conversation, seq, last) = (WORLD.to_owned(), seq as u64, latest.clone());
        out.extend(kind.map(|kind| Event {
            conversation,
            seq,
            kind,
            last,
            next_send_at: None,
        }));
    }
    Ok(Some(out))
}

/// `GET /v1/socket`.
pub async fn socket(State(social): State<Social>, upgrade: WebSocketUpgrade) -> Response {
    upgrade.max_message_size(FRAME_MAX).on_upgrade(move |ws| async move {
        if let Err(why) = run(social, ws).await {
            tracing::debug!(why, "a socket was closed");
        }
    })
}

type Events = SelectAll<BoxStream<'static, Result<Arc<Event>, RecvError>>>;

/// The reader of one socket: who, what they follow (the last `seq` sent of each), and their head's own parts.
struct Reader {
    social: Social,
    /// The player's address, `""` a guest.
    me: String,
    write_refusal: Option<ErrorCode>,
    next_send_at: u64,
    followed: HashMap<String, u64>,
    streamed: HashSet<String>,
}

async fn run(social: Social, mut ws: WebSocket) -> Result<(), &'static str> {
    let first = timeout(FIRST_FRAME, read(&mut ws))
        .await
        .map_err(|_| "no first frame")?;
    let mut reader = Reader {
        social: social.clone(),
        me: String::new(),
        write_refusal: Some(ErrorCode::Unauthenticated),
        next_send_at: 0,
        followed: HashMap::new(),
        streamed: HashSet::new(),
    };
    let mut events = Events::new();
    match first? {
        ClientFrame::Auth { token } => match social.player(&token).await {
            Ok(player) => reader.sign_in(player).await,
            Err(refusal) => {
                send(&mut ws, &ServerFrame::Error { error: refusal.0 }).await?;
                return Err("refused");
            }
        },
        frame => reader.handle(&mut ws, &mut events, frame).await?,
    }
    let (mut ping, mut seen) = (interval(PING), Instant::now());
    loop {
        tokio::select! {
            frame = read(&mut ws) => {
                seen = Instant::now();
                reader.handle(&mut ws, &mut events, frame?).await?;
            }
            event = events.next(), if !events.is_empty() => match event {
                Some(Ok(event)) => reader.forward(&mut ws, &event).await?,
                Some(Err(RecvError::Lagged(_))) => return Err("a slow reader"),
                _ => {}
            },
            _ = ping.tick() => {
                if seen.elapsed() > 2 * PING {
                    return Err("silent");
                }
                timeout(SEND, ws.send(Message::Ping(Default::default()))).await.map_err(|_| "a slow reader")?.map_err(|_| "gone")?;
            }
        }
    }
}

/// The client's next frame (a pong is answered by the socket and skipped).
async fn read(ws: &mut WebSocket) -> Result<ClientFrame, &'static str> {
    loop {
        match ws.recv().await {
            Some(Ok(Message::Text(text))) => return serde_json::from_str(&text).map_err(|_| "not a frame"),
            Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
            _ => return Err("gone"),
        }
    }
}

async fn send(ws: &mut WebSocket, frame: &ServerFrame) -> Result<(), &'static str> {
    let text = serde_json::to_string(frame).map_err(|_| "a frame failed")?;
    timeout(SEND, ws.send(Message::Text(text.into())))
        .await
        .map_err(|_| "a slow reader")?
        .map_err(|_| "gone")
}

impl Reader {
    async fn sign_in(&mut self, player: Player) {
        let me = hex(player.account);
        self.write_refusal = match self.social.level(player.account).await {
            Ok(level) => world::level_refusal(level),
            Err(refusal) => Some(refusal.0.code),
        };
        let owned = me.clone();
        let sent = self.social.db(move |s| s.read(|db| Ok(world::sent(db, &owned)?))).await;
        self.next_send_at = sent
            .map(|sent| world::next_send_at(&sent, self.social.now()))
            .unwrap_or(0);
        self.me = me;
    }

    async fn handle(
        &mut self,
        ws: &mut WebSocket,
        events: &mut Events,
        frame: ClientFrame,
    ) -> Result<(), &'static str> {
        let refused = |code, detail: &str| ServerFrame::Error {
            error: Refusal::new(code, detail).0,
        };
        let (conversation, after) = match frame {
            ClientFrame::Auth { .. } => {
                return send(ws, &refused(ErrorCode::Invalid, "auth is the first frame only")).await;
            }
            ClientFrame::Unsubscribe { conversation } => {
                self.followed.remove(conversation.as_deref().unwrap_or(WORLD));
                return Ok(());
            }
            ClientFrame::Subscribe { conversation, after } => (conversation.unwrap_or_else(|| WORLD.into()), after),
        };
        // The World only until S4: any other id names no conversation this reader may read.
        if conversation != WORLD {
            return send(ws, &refused(ErrorCode::NotFound, "no such conversation")).await;
        }
        // The broadcast before the store, so that nothing falls between the two (an event in both is sent once).
        if self.streamed.insert(conversation.clone()) {
            let receiver = self.social.inner.hub.subscribe(&conversation);
            events.push(
                unfold(receiver, |mut receiver| async move {
                    match receiver.recv().await {
                        Err(RecvError::Closed) => None,
                        next => Some((next, receiver)),
                    }
                })
                .boxed(),
            );
        }
        let missed = self
            .social
            .db(move |s| {
                s.read(|db| {
                    Ok(match after {
                        Some(after) => since(db, after)?.map(|events| (after, events)),
                        None => Some((head(db, WORLD)?, Vec::new())),
                    })
                })
            })
            .await;
        let Some((seq, missed)) = missed.map_err(|_| "the store failed")? else {
            self.followed.remove(&conversation);
            return send(ws, &ServerFrame::Resync { conversation }).await;
        };
        self.followed.insert(conversation.clone(), seq);
        send(ws, &ServerFrame::Subscribed { conversation, seq }).await?;
        for event in missed {
            self.forward(ws, &event).await?;
        }
        Ok(())
    }

    /// Sends `event` if its conversation is followed and it is past the last sent.
    async fn forward(&mut self, ws: &mut WebSocket, event: &Event) -> Result<(), &'static str> {
        let fresh = self
            .followed
            .get_mut(&event.conversation)
            .filter(|last| event.seq > **last);
        let Some(last) = fresh else { return Ok(()) };
        *last = event.seq;
        let frame = self.frame(event);
        send(ws, &frame).await
    }

    /// A message as this reader is served it (a report's mark aside: the page tells it).
    fn mine(&self, mut row: ChatRow) -> ChatRow {
        let (live, mine) = (row.body.is_some(), row.author.address == self.me);
        row.may_delete = mine && live;
        row.may_report = !self.me.is_empty() && !mine && live;
        row
    }

    fn frame(&mut self, event: &Event) -> ServerFrame {
        if let (Kind::Message(row), Some(next)) = (&event.kind, event.next_send_at)
            && row.author.address == self.me
        {
            self.next_send_at = next;
        }
        let head = Box::new(ChatHead {
            conversation: ConversationSummary {
                id: event.conversation.clone(),
                kind: ChatKind::World,
                guild: None,
                other: None,
                last: event.last.clone().map(|row| self.mine(row)),
                unread: 0,
            },
            standing: None,
            awaits_reply: false,
            write_refusal: self.write_refusal.clone(),
            next_send_at: self.next_send_at.max(self.social.now()),
        });
        let (conversation, seq) = (event.conversation.clone(), event.seq);
        match &event.kind {
            Kind::Message(row) => ServerFrame::Message {
                message: Box::new(self.mine(row.clone())),
                seq,
                head,
            },
            Kind::Deleted(id) => ServerFrame::Deleted {
                conversation,
                id: id.clone(),
                seq,
                head,
            },
        }
    }
}
