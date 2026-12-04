//! The socket's route (#1233 part 6; `social.md` 5.2, `services.md` 8): `GET /v1/socket`, one per open client, for
//! messages only. Its first frame is `auth` with the session's token (never in the URL): a guest reads the World over
//! HTTP (#1233, open point 1). The session is checked again on each frame of the player's and before an event once a
//! minute old, as a request's. No frame writes: a message is sent over HTTP. A socket follows one conversation, the
//! World until S4 (#1234), from the store's last event (`events`). The deletions, the guests' sockets and the resume
//! are a later part: until then a subscription with `after` is told to `resync`. A reader `BACKLOG` events behind, or
//! whose frame waits `WAIT` to go, is dropped. A blocked author's messages are not sent to the blocker.
use std::collections::HashSet;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use axum::extract::State;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::response::Response;
use paved_protocol::wire::chat::{ChatHead, ChatKind, ChatRow, ConversationSummary};
use paved_protocol::wire::social::{ClientFrame, ErrorCode, ServerFrame};
use tokio::sync::broadcast::{self, Receiver, error::RecvError};
use tokio::time::timeout;

use crate::Social;
use crate::events;
use crate::levels::LEVEL_KEPT_S;
use crate::refusal::Refusal;
use crate::rules::CHAT_WORLD_MIN_LEVEL;
use crate::store::hex;
use crate::world::{self, WORLD};

/// The events the broadcast holds for its slowest reader.
pub const BACKLOG: usize = 256;
/// The first frame comes within this, and a frame goes within this.
const WAIT: Duration = Duration::from_secs(10);
/// A client's frame, at most (bytes).
const FRAME_MAX: usize = 4_096;

/// A new message of the World: its `seq`, its row as a guest sees it, and when its author may write next.
#[derive(Debug)]
pub struct Event(pub u64, pub ChatRow, pub u64);

/// The World's broadcast. Events are sent under the store's writer after their commit, so they go out in `seq` order.
pub type Hub = broadcast::Sender<Arc<Event>>;

/// `GET /v1/socket`.
pub async fn socket(State(social): State<Social>, upgrade: WebSocketUpgrade) -> Response {
    upgrade.max_message_size(FRAME_MAX).on_upgrade(move |ws| async move {
        if let Err(why) = run(social, ws).await {
            tracing::debug!(why, "a socket was closed");
        }
    })
}

/// One socket's reader: their session's token, who they are and their head's own parts as of the last check of their
/// session (`checked_at`), the authors they block (read at the store's block count kept), and the broadcast with the
/// last `seq` sent while they follow.
struct Reader {
    social: Social,
    token: String,
    me: String,
    write_refusal: Option<ErrorCode>,
    next_send_at: u64,
    checked_at: u64,
    blocked: (HashSet<String>, u64),
    followed: Option<(Receiver<Arc<Event>>, u64)>,
}

async fn run(social: Social, mut ws: WebSocket) -> Result<(), &'static str> {
    let token = match timeout(WAIT, read(&mut ws)).await.map_err(|_| "no first frame")?? {
        Some(ClientFrame::Auth { token }) => token,
        _ => String::new(),
    };
    let (me, write_refusal, blocked, followed) = (String::new(), None, (HashSet::new(), 0), None);
    let mut reader = Reader {
        social,
        token,
        me,
        write_refusal,
        next_send_at: 0,
        checked_at: 0,
        blocked,
        followed,
    };
    reader.check(&mut ws, true).await?;
    loop {
        let event = async {
            match &mut reader.followed {
                Some((receiver, _)) => receiver.recv().await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            frame = read(&mut ws) => {
                // Any frame of the player's, a ping included, is activity (`services.md` 8.1).
                let frame = frame?;
                reader.check(&mut ws, true).await?;
                if let Some(frame) = frame {
                    reader.handle(&mut ws, frame).await?;
                }
            }
            event = event => match event {
                Ok(event) => reader.forward(&mut ws, &event).await?,
                Err(RecvError::Lagged(_)) => return Err("a slow reader"),
                Err(RecvError::Closed) => return Err("the service stops"),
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
    /// most once a minute; before an event it is only read. An ended session is refused and the socket closed.
    async fn check(&mut self, ws: &mut WebSocket, active: bool) -> Result<(), &'static str> {
        let (token, now) = (self.token.clone(), self.social.now());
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
        self.write_refusal = match self.social.level(account).await {
            Ok(level) => (level < u64::from(CHAT_WORLD_MIN_LEVEL)).then_some(ErrorCode::LevelLow),
            Err(refusal) => Some(refusal.0.code),
        };
        let me = hex(account);
        let owned = me.clone();
        let sent = self.social.db(move |s| s.read(|db| Ok(world::sent(db, &owned)?))).await;
        self.next_send_at = sent.map_or(0, |sent| world::next_send_at(&sent, now));
        (self.me, self.checked_at) = (me, now);
        Ok(())
    }

    async fn handle(&mut self, ws: &mut WebSocket, frame: ClientFrame) -> Result<(), &'static str> {
        let refused = |code, detail: &str| ServerFrame::Error {
            error: Refusal::new(code, detail).0,
        };
        let (conversation, after) = match frame {
            ClientFrame::Auth { .. } => {
                return send(ws, &refused(ErrorCode::Invalid, "auth is the first frame only")).await;
            }
            ClientFrame::Unsubscribe { .. } => {
                self.followed = None;
                return Ok(());
            }
            ClientFrame::Subscribe { conversation, after } => (conversation.unwrap_or_else(|| WORLD.into()), after),
        };
        // The World only until S4: any other id names no conversation this reader may read.
        if conversation != WORLD {
            return send(ws, &refused(ErrorCode::NotFound, "no such conversation")).await;
        }
        self.followed = None;
        if after.is_some() {
            return send(ws, &ServerFrame::Resync { conversation }).await;
        }
        // The broadcast before the store, so that nothing falls between the two (an event in both is sent once).
        let receiver = self.social.inner.hub.subscribe();
        let seq = self.read().await?;
        self.followed = Some((receiver, seq));
        send(ws, &ServerFrame::Subscribed { conversation, seq }).await
    }

    fn block_count(&self) -> u64 {
        self.social.inner.store.blocks_changed.load(Ordering::SeqCst)
    }

    /// Reads the authors the player blocks: the World's last `seq`.
    async fn read(&mut self) -> Result<u64, &'static str> {
        let (me, count) = (self.me.clone(), self.block_count());
        let read = self.social.db(move |s| {
            s.read(|db| {
                let mut blocked = db.prepare_cached("SELECT blocked FROM blocks WHERE blocker = ?1")?;
                let blocked = blocked.query_map([&me], |r| r.get(0))?.collect::<rusqlite::Result<_>>();
                Ok((events::head(db, WORLD)?, blocked?))
            })
        });
        let (seq, blocked) = read.await.map_err(|_| "the store failed")?;
        self.blocked = (blocked, count);
        Ok(seq)
    }

    /// Sends `event` if the World is followed, it is past the last sent and its author is not blocked; the player's
    /// blocks are read again first when some were written since.
    async fn forward(&mut self, ws: &mut WebSocket, Event(seq, row, next): &Event) -> Result<(), &'static str> {
        let Some((_, sent)) = self.followed.as_mut().filter(|(_, sent)| seq > sent) else {
            return Ok(());
        };
        *sent = *seq;
        if self.block_count() != self.blocked.1 {
            self.read().await?;
        }
        if self.blocked.0.contains(&row.author.address) {
            return Ok(());
        }
        if self.social.now() >= self.checked_at + LEVEL_KEPT_S {
            self.check(ws, false).await?;
        }
        if row.author.address == self.me {
            self.next_send_at = *next;
        }
        let summary = ConversationSummary {
            id: WORLD.into(),
            kind: ChatKind::World,
            guild: None,
            other: None,
            last: Some(self.mine(row.clone())),
            unread: 0,
        };
        let head = Box::new(ChatHead {
            conversation: summary,
            standing: None,
            awaits_reply: false,
            write_refusal: self.write_refusal.clone(),
            next_send_at: self.next_send_at.max(self.social.now()),
        });
        let (message, seq) = (Box::new(self.mine(row.clone())), *seq);
        send(ws, &ServerFrame::Message { message, seq, head }).await
    }

    /// A new message as this reader is served it.
    fn mine(&self, mut row: ChatRow) -> ChatRow {
        (row.may_delete, row.may_report) = (row.author.address == self.me, row.author.address != self.me);
        row
    }
}
