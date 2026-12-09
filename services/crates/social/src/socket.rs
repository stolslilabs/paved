//! The socket's route (#1233 parts 6 to 8; `social.md` 5.2, `services.md` 8): `GET /v1/socket`, one per open client,
//! for messages only. Its first frame is `auth` with the session's token (never in the URL); a socket whose first frame
//! is another is a guest's, which reads the World only. The session is checked again on each frame of the player's and
//! before an event once a minute old, as a request's. No frame writes: a message is sent over HTTP. Each conversation
//! has one broadcast in the process (`Hub`, part 9), which every socket following it reads: the World, and with S4
//! (#1234) the player's guild and their private conversations; until then the World is the only one a socket may
//! follow, its messages and deletions. A client that reconnects with `after` is
//! sent what it missed from the store's events (`events`, part 5), or told to `resync` past their window. A reader
//! `BACKLOG` events behind, or whose frame waits `WAIT` to go, is dropped. A blocked or muted author's messages are
//! not sent to the blocker or the muter, nor shown as their head's last; the head's unread count follows the events from
//! a snapshot of the store (part 10), read again when the player's blocks, mutes or read mark change.
use std::collections::{HashMap, HashSet};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use axum::extract::State;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::response::Response;
use futures_util::stream::{BoxStream, SelectAll, StreamExt, unfold};
use paved_protocol::wire::chat::{ChatHead, ChatRow};
use paved_protocol::wire::social::{ClientFrame, ErrorCode, ServerFrame};
use tokio::sync::broadcast::{self, Receiver, error::RecvError, error::SendError};
use tokio::time::timeout;

use crate::Social;
use crate::events::{self, Kind, Stored};
use crate::levels::LEVEL_KEPT_S;
use crate::moderation::{MUTE, sanction};
use crate::reads::{self, Seen};
use crate::refusal::Refusal;
use crate::rules::CHAT_WORLD_MIN_LEVEL;
use crate::store::hex;
use crate::world::{self, WORLD};

/// The events a conversation's broadcast holds for its slowest reader.
pub const BACKLOG: usize = 256;
/// The first frame comes within this, and a frame goes within this.
const WAIT: Duration = Duration::from_secs(10);
/// How often a socket looks for the World's events another process wrote (a moderator's deletion).
const CATCH_UP_EVERY: Duration = Duration::from_secs(2);
/// A client's frame, at most (bytes).
const FRAME_MAX: usize = 4_096;

/// An event as every reader of its conversation shares it, its row as a guest sees it; each socket makes it its
/// reader's (`ChatEvent`).
#[derive(Debug)]
pub struct Event {
    pub conversation: String,
    pub seq: u64,
    pub kind: Kind,
    /// After a message, when its author may write next.
    pub next_send_at: Option<u64>,
}

/// The broadcasts, one per conversation a socket follows. A conversation's is made by its first reader and dropped by
/// the first event that finds no reader left. Its events are sent under the store's writer, after their commit, so
/// they go out in `seq` order; an event of a conversation no socket follows is sent to none.
#[derive(Clone, Default)]
pub struct Hub(Arc<Mutex<HashMap<String, broadcast::Sender<Arc<Event>>>>>);

impl Hub {
    fn senders(&self) -> MutexGuard<'_, HashMap<String, broadcast::Sender<Arc<Event>>>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Sends `event` to its conversation's readers.
    fn publish(&self, event: Event) {
        let mut senders = self.senders();
        if let Some(sender) = senders.get(&event.conversation)
            && let Err(SendError(event)) = sender.send(Arc::new(event))
        {
            senders.remove(&event.conversation);
        }
    }

    /// A reader of `conversation`'s events from now on.
    fn subscribe(&self, conversation: &str) -> Receiver<Arc<Event>> {
        let mut senders = self.senders();
        let sender = senders.entry(conversation.to_owned());
        sender.or_insert_with(|| broadcast::channel(BACKLOG).0).subscribe()
    }

    pub(crate) fn message(&self, conversation: &str, seq: u64, row: ChatRow, next_send_at: u64) {
        self.publish(Event {
            conversation: conversation.to_owned(),
            seq,
            kind: Kind::Message(row),
            next_send_at: Some(next_send_at),
        });
    }

    pub(crate) fn deleted(&self, conversation: &str, seq: u64, id: i64, author: String) {
        self.publish(Event {
            conversation: conversation.to_owned(),
            seq,
            kind: Kind::Deleted {
                id: id.to_string(),
                author,
            },
            next_send_at: None,
        });
    }
}

/// The broadcasts a socket reads, as one stream.
type Events = SelectAll<BoxStream<'static, Result<Arc<Event>, RecvError>>>;

/// `GET /v1/socket`.
pub async fn socket(State(social): State<Social>, upgrade: WebSocketUpgrade) -> Response {
    // A read buffer of one frame, not tungstenite's 128 KiB: most of a socket's memory otherwise (part 9's measure).
    let upgrade = upgrade.max_message_size(FRAME_MAX).read_buffer_size(FRAME_MAX);
    upgrade.on_upgrade(move |ws| async move {
        if let Err(why) = run(social, ws).await {
            tracing::debug!(why, "a socket was closed");
        }
    })
}

/// One socket's reader: their session's token (`None` a guest's), who they are (`""` a guest) and their head's own
/// parts as of the last check of their session (`checked_at`), what they are shown of the World (`Seen`, read at the
/// store's block count and their own mark count kept, its unread count since moved by the events after its `seq`), the
/// conversations they follow with the last `seq` sent of each, and those whose broadcast their socket reads (kept
/// after an `unsubscribe`, for a return).
struct Reader {
    social: Social,
    token: Option<String>,
    me: String,
    write_refusal: Option<ErrorCode>,
    next_send_at: u64,
    checked_at: u64,
    seen: (Seen, (u64, u64)),
    followed: HashMap<String, u64>,
    streamed: HashSet<String>,
    /// The World's last sent `seq` when a tick found the file's head past it.
    behind: Option<u64>,
}

async fn run(social: Social, mut ws: WebSocket) -> Result<(), &'static str> {
    let first = timeout(WAIT, read(&mut ws)).await.map_err(|_| "no first frame")??;
    let (token, first) = match first {
        Some(ClientFrame::Auth { token }) => (Some(token), None),
        frame => (None, frame),
    };
    let mut reader = Reader {
        social,
        token,
        me: String::new(),
        write_refusal: Some(ErrorCode::Unauthenticated),
        next_send_at: 0,
        checked_at: 0,
        seen: Default::default(),
        followed: HashMap::new(),
        streamed: HashSet::new(),
        behind: None,
    };
    let mut events = Events::new();
    let mut catch_up = tokio::time::interval(CATCH_UP_EVERY);
    catch_up.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    reader.check(&mut ws, true).await?;
    if let Some(frame) = first {
        reader.handle(&mut ws, &mut events, frame).await?;
    }
    loop {
        tokio::select! {
            frame = read(&mut ws) => {
                // Any frame of the player's, a ping included, is activity (`services.md` 8.1).
                let frame = frame?;
                reader.check(&mut ws, true).await?;
                if let Some(frame) = frame {
                    reader.handle(&mut ws, &mut events, frame).await?;
                }
            }
            _ = catch_up.tick() => reader.tick(&mut ws).await?,
            event = events.next(), if !events.is_empty() => match event {
                Some(Ok(event)) => reader.forward(&mut ws, &event).await?,
                Some(Err(RecvError::Lagged(_))) => return Err("a slow reader"),
                _ => return Err("the service stops"),
            },
        }
    }
}

/// The client's next frame; `None` for a ping or a pong (the socket's own).
async fn read(ws: &mut WebSocket) -> Result<Option<ClientFrame>, &'static str> {
    match ws.recv().await {
        Some(Ok(Message::Text(text))) => serde_json::from_str(&text).map(Some).map_err(|_| "not a frame"),
        Some(Ok(Message::Ping(_) | Message::Pong(_))) => Ok(None),
        _ => Err("gone"),
    }
}

async fn send(ws: &mut WebSocket, frame: &ServerFrame) -> Result<(), &'static str> {
    let text = serde_json::to_string(frame).map_err(|_| "a frame failed")?;
    let sent = timeout(WAIT, ws.send(Message::Text(text.into()))).await;
    sent.map_err(|_| "a slow reader")?.map_err(|_| "gone")
}

impl Reader {
    /// Checks the session again (it may have ended: a logout, its expiry, a key changed) and reads the player's level
    /// and rates again. On a frame of theirs (`active`) it is checked as a request's, which writes their presence at
    /// most once a minute; before an event it is only read. An ended session is refused and the socket closed. A guest
    /// has none to check.
    async fn check(&mut self, ws: &mut WebSocket, active: bool) -> Result<(), &'static str> {
        let (Some(token), now) = (self.token.clone(), self.social.now()) else {
            return Ok(());
        };
        let account = match active {
            true => self.social.player(&token).await.map(|player| player.account),
            false => self
                .social
                .db(move |s| s.session(&token, now))
                .await
                .and_then(|session| {
                    session
                        .map(|s| s.account)
                        .ok_or(Refusal::new(ErrorCode::Unauthenticated, "the session ended"))
                }),
        };
        let account = match account {
            Ok(account) => account,
            Err(refusal) => {
                return send(ws, &ServerFrame::Error { error: refusal.0 })
                    .await
                    .and(Err("refused"));
            }
        };
        let me = hex(account);
        let owned = me.clone();
        let sent = self
            .social
            .db(move |s| s.read(|db| Ok((world::sent(db, &owned)?, sanction(db, &owned, MUTE, now)?.flatten()))))
            .await;
        let muted = sent.as_ref().ok().and_then(|(_, muted)| *muted);
        self.write_refusal = match self.social.level(account).await {
            Ok(level) if level < u64::from(CHAT_WORLD_MIN_LEVEL) => Some(ErrorCode::LevelLow),
            Ok(_) => muted.map(|_| ErrorCode::Muted),
            Err(refusal) => Some(refusal.0.code),
        };
        self.next_send_at = sent.map_or(0, |(sent, _)| world::next_send_at(&sent, now).max(muted.unwrap_or(0)));
        (self.me, self.checked_at) = (me, now);
        Ok(())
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
            let stream = unfold(receiver, |mut receiver| async move {
                match receiver.recv().await {
                    Err(RecvError::Closed) => None,
                    next => Some((next, receiver)),
                }
            });
            events.push(stream.boxed());
        }
        // What the reader is shown first, then what they missed: an event of both moves no count twice.
        let (me, counts) = (self.me.clone(), self.counts());
        let read = self.social.db(move |s| {
            s.read(|db| {
                let seen = reads::seen(db, &me)?;
                let missed = match after {
                    Some(after) => events::world_since(db, after)?.map(|events| (after, events)),
                    None => Some((seen.seq, Vec::new())),
                };
                Ok((missed, seen))
            })
        });
        let (missed, seen) = read.await.map_err(|_| "the store failed")?;
        self.seen = (seen, counts);
        let Some((seq, missed)) = missed else {
            self.followed.remove(&conversation);
            return send(ws, &ServerFrame::Resync { conversation }).await;
        };
        self.followed.insert(conversation.clone(), seq);
        send(ws, &ServerFrame::Subscribed { conversation, seq }).await?;
        for Stored { seq, kind } in missed {
            self.forward(
                ws,
                &Event {
                    conversation: WORLD.into(),
                    seq,
                    kind,
                    next_send_at: None,
                },
            )
            .await?;
        }
        Ok(())
    }

    /// The store's block count and the reader's own mark count.
    fn counts(&self) -> (u64, u64) {
        let store = &self.social.inner.store;
        (store.blocks_changed.load(Ordering::SeqCst), store.marks_of(&self.me))
    }

    /// Sends `event`, first the World's events between the last sent and it when it skips some: those another process
    /// wrote (a moderator's deletion, `paved-services admin`), which no broadcast carries.
    async fn forward(&mut self, ws: &mut WebSocket, event: &Event) -> Result<(), &'static str> {
        if self
            .followed
            .get(&event.conversation)
            .is_some_and(|sent| event.seq > sent + 1)
        {
            self.catch_up(ws).await?;
        }
        self.deliver(ws, event).await
    }

    /// Sends the World's events after the last sent, read from the store (`resync` when they are no longer kept).
    async fn catch_up(&mut self, ws: &mut WebSocket) -> Result<(), &'static str> {
        let Some(&after) = self.followed.get(WORLD) else {
            return Ok(());
        };
        let read = self
            .social
            .db(move |s| s.read(|db| Ok(events::world_since(db, after)?)));
        let Some(missed) = read.await.map_err(|_| "the store failed")? else {
            self.followed.remove(WORLD);
            return send(
                ws,
                &ServerFrame::Resync {
                    conversation: WORLD.into(),
                },
            )
            .await;
        };
        for Stored { seq, kind } in missed {
            let event = Event {
                conversation: WORLD.into(),
                seq,
                kind,
                next_send_at: None,
            };
            self.deliver(ws, &event).await?;
        }
        Ok(())
    }

    /// Every `CATCH_UP_EVERY`: the World's events written by another process since the last sent, once the reader stayed
    /// behind the file's head a whole tick (an event of this process is broadcast at once: it is not read twice).
    async fn tick(&mut self, ws: &mut WebSocket) -> Result<(), &'static str> {
        let Some(&sent) = self.followed.get(WORLD) else {
            return Ok(());
        };
        let behind = matches!(self.social.world_head().await, Ok(head) if head > sent);
        let stalled = behind && self.behind == Some(sent);
        self.behind = behind.then_some(sent);
        match stalled {
            true => self.catch_up(ws).await,
            false => Ok(()),
        }
    }

    /// Sends `event` if its conversation is followed, it is past the last sent and its author (a deletion's too) is not
    /// hidden; what the player is shown is read again first when a block, or a mute or read mark of theirs, was
    /// written since. An event after the snapshot moves the unread count: another's message up, its deletion down.
    async fn deliver(&mut self, ws: &mut WebSocket, event: &Event) -> Result<(), &'static str> {
        let fresh = self.followed.get_mut(&event.conversation);
        let Some(sent) = fresh.filter(|sent| event.seq > **sent) else {
            return Ok(());
        };
        *sent = event.seq;
        let counts = if self.me.is_empty() { self.seen.1 } else { self.counts() };
        if counts != self.seen.1 {
            let me = self.me.clone();
            let read = self.social.db(move |s| s.read(|db| Ok(reads::seen(db, &me)?)));
            self.seen = (read.await.map_err(|_| "the store failed")?, counts);
        }
        let (seen, me) = (&mut self.seen.0, &self.me);
        let (author, id) = match &event.kind {
            Kind::Message(row) => (&row.author.address, row.id.parse::<i64>().unwrap_or(0)),
            Kind::Deleted { author, id } => (author, id.parse().unwrap_or(0)),
        };
        if seen.hidden.contains(author) {
            return Ok(());
        }
        let counted = !me.is_empty() && author != me && event.seq > seen.seq;
        match &event.kind {
            Kind::Message(row) => {
                if Some(id) >= seen.last.as_ref().and_then(|last| last.id.parse().ok()) {
                    seen.last = Some(row.clone());
                }
                seen.unread += u64::from(counted);
            }
            Kind::Deleted { id: deleted, .. } => {
                if let Some(last) = seen.last.as_mut().filter(|last| &last.id == deleted) {
                    last.body = None;
                }
                if counted && id > seen.mark {
                    seen.unread = seen.unread.saturating_sub(1);
                }
            }
        }
        if self.social.now() >= self.checked_at + LEVEL_KEPT_S {
            self.check(ws, false).await?;
        }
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
        let last = self.seen.0.last.clone().map(|row| self.mine(row));
        let head = Box::new(ChatHead {
            conversation: reads::world_summary(last, self.seen.0.unread),
            standing: None,
            awaits_reply: false,
            write_refusal: self.write_refusal.clone(),
            next_send_at: self.next_send_at.max(self.social.now()),
        });
        let seq = event.seq;
        match &event.kind {
            Kind::Message(row) => ServerFrame::Message {
                message: Box::new(self.mine(row.clone())),
                seq,
                head,
            },
            Kind::Deleted { id, .. } => ServerFrame::Deleted {
                conversation: WORLD.into(),
                id: id.clone(),
                seq,
                head,
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_conversation_has_one_broadcast_made_by_its_first_reader_and_dropped_after_its_last() {
        let hub = Hub::default();
        hub.deleted(WORLD, 1, 1, String::new());
        assert!(hub.senders().is_empty(), "no reader, no broadcast");
        let (mut first, mut second) = (hub.subscribe(WORLD), hub.subscribe(WORLD));
        let mut guild = hub.subscribe("guild:1");
        assert_eq!(hub.senders().len(), 2);
        hub.deleted(WORLD, 2, 7, String::new());
        let seq = |event: Result<Arc<Event>, _>| event.map(|event| (event.conversation.clone(), event.seq));
        assert_eq!(seq(first.try_recv()), Ok((WORLD.to_owned(), 2)));
        assert_eq!(seq(second.try_recv()), Ok((WORLD.to_owned(), 2)));
        assert!(guild.try_recv().is_err(), "another conversation's event");
        drop((first, second));
        hub.deleted(WORLD, 3, 7, String::new());
        assert_eq!(hub.senders().keys().collect::<Vec<_>>(), ["guild:1"]);
    }
}
