//! The socket (#1233 part 6): the first frame signs in and no frame writes; each player's events carry their own head;
//! a block stops its author's messages to the blocker at once.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;
use std::time::Duration;

use common::{START, Server, TempFile, Writer};
use futures_util::{SinkExt, StreamExt};
use paved_protocol::Felt;
use paved_social::store::hex;
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, connect_async};

struct Client<'a>(&'a Server, WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>);

impl<'a> Client<'a> {
    /// A socket that sends `frames` first.
    fn open(server: &'a Server, frames: &[Value]) -> Client<'a> {
        let url = format!("ws://{}/v1/socket", server.addr);
        let mut client = Client(server, server.runtime.block_on(connect_async(url)).unwrap().0);
        frames.iter().for_each(|frame| client.send(frame));
        client
    }

    /// A player's socket following the World, its first answer read.
    fn player(server: &'a Server, token: &str, after: Option<u64>) -> (Client<'a>, Value) {
        let auth = json!({ "type": "auth", "token": token });
        let mut client = Client::open(
            server,
            &[
                auth,
                json!({ "type": "subscribe", "conversation": "world", "after": after }),
            ],
        );
        let first = client.next();
        (client, first)
    }

    fn send(&mut self, frame: &Value) {
        let sent = self.1.send(Message::text(frame.to_string()));
        self.0.runtime.block_on(sent).unwrap();
    }

    /// The next frame; `None` once the socket is closed, or when nothing came for a while.
    fn within(&mut self, wait: Duration) -> Option<Value> {
        let next = self
            .0
            .runtime
            .block_on(async { tokio::time::timeout(wait, self.1.next()).await });
        match next.ok()?? {
            Ok(Message::Text(text)) => serde_json::from_str(&text).ok(),
            _ => None,
        }
    }

    fn next(&mut self) -> Value {
        self.within(Duration::from_secs(5)).expect("a frame")
    }
}

#[test]
fn each_player_gets_their_own_head_and_no_frame_writes() {
    let file = TempFile::new("socket-heads");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    // Carol, at level 1 (the indexer's for a player it has no level of), may not write.
    let carol = server.session(Felt::from(0xca401u32), Felt::ONE);
    let mut sockets = [&alice.token, &bob.token, &carol].map(|token| {
        let (socket, subscribed) = Client::player(&server, token, None);
        assert_eq!(
            subscribed,
            json!({ "type": "subscribed", "conversation": "world", "seq": 0 })
        );
        socket
    });
    let id = alice.write(&server, "first", 0).id;
    let events = sockets.each_mut().map(|s| s.next());
    let heads = events.each_ref().map(|e| {
        let (message, head) = (&e["message"], &e["head"]);
        (
            &message["may_delete"],
            &message["may_report"],
            &head["write_refusal"],
            &head["next_send_at"],
        )
    });
    let (yes, no, now) = (json!(true), json!(false), json!(START));
    assert_eq!(
        heads,
        [
            (&yes, &no, &Value::Null, &json!(START + 5)),
            (&no, &yes, &Value::Null, &now),
            (&no, &yes, &json!("level-low"), &now),
        ]
    );
    for event in &events {
        assert_eq!((&event["seq"], &event["message"]["id"]), (&json!(1), &json!(id)));
        assert_eq!(event["head"]["conversation"]["last"]["id"], json!(id));
    }

    // No other conversation, no second sign-in, no resume yet, and a frame that is none (a write) closes the socket.
    let socket = &mut sockets[1];
    let refusals = [
        ("subscribe", "conversation", "guild:1"),
        ("auth", "token", alice.token.as_str()),
    ];
    for ((kind, field, value), code) in refusals.into_iter().zip(["not-found", "invalid"]) {
        socket.send(&json!({ "type": kind, field: value }));
        assert_eq!(socket.next()["error"]["code"], code);
    }
    let resync = json!({ "type": "resync", "conversation": "world" });
    assert_eq!(Client::player(&server, &bob.token, Some(1)).1, resync);
    socket.send(&json!({ "type": "post", "conversation": "world", "text": "hi" }));
    assert_eq!(socket.within(Duration::from_secs(5)), None);
    // A guest (a first frame that is not `auth`), or a token that names no session, is refused and closed.
    let mut guest = Client::open(&server, &[json!({ "type": "subscribe", "conversation": "world" })]);
    let (mut stranger, refused) = Client::player(&server, &"ab".repeat(32), None);
    assert_eq!(
        [guest.next(), refused].map(|r| r["error"]["code"].clone()),
        [json!("unauthenticated"), json!("unauthenticated")]
    );
    assert_eq!(
        [&mut guest, &mut stranger].map(|s| s.within(Duration::from_secs(5))),
        [None, None]
    );
}

#[test]
fn a_block_stops_its_author_s_messages_to_an_open_socket() {
    let file = TempFile::new("socket-blocks");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    let (b, a) = (bob.account, alice.account);
    let block = |on: bool| {
        let write = server
            .social
            .db(move |s| if on { s.block(b, a, START) } else { s.unblock(b, a) });
        server.runtime.block_on(write).unwrap().unwrap();
    };
    // Bob blocks Alice once subscribed: her next message is not sent to him.
    let (mut socket, _) = Client::player(&server, &bob.token, None);
    block(true);
    alice.write(&server, "hidden", 0);
    bob.write(&server, "seen", 0);
    let seen = socket.next();
    assert_eq!(
        (&seen["seq"], &seen["message"]["body"]["text"]),
        (&json!(2), &json!("seen"))
    );
    // Unblocked, her messages come again.
    block(false);
    server.at(START + 10);
    alice.write(&server, "shown", 0);
    let shown = socket.next();
    assert_eq!(
        (&shown["seq"], &shown["message"]["body"]["text"]),
        (&json!(3), &json!("shown"))
    );
}

/// Carol, at level 1, signed in and following the World.
fn carol(server: &Server) -> (Felt, Client<'_>) {
    let carol = Felt::from(0xca401u32);
    (carol, Client::player(server, &server.session(carol, Felt::ONE), None).0)
}

#[test]
fn a_head_tells_the_write_refusal_of_the_player_s_level_now() {
    let file = TempFile::new("socket-level");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut alice = Writer::new(&server, 0, 2);
    let (carol, mut socket) = carol(&server);
    alice.write(&server, "low", 0);
    assert_eq!(socket.next()["head"]["write_refusal"], "level-low");
    // Past the level's minute she is at level 2: she may write.
    server.indexer.0.lock().unwrap().insert(carol, 2);
    server.at(START + 61);
    alice.write(&server, "up", 0);
    assert_eq!(socket.next()["head"]["write_refusal"], Value::Null);
}

#[test]
fn a_player_s_frames_keep_their_presence_once_a_minute() {
    let file = TempFile::new("socket-presence");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (carol, mut socket) = carol(&server);
    let last_seen = || {
        let query = "SELECT last_seen FROM players WHERE account = ?1";
        let read = server
            .social
            .db(move |s| s.read(|db| Ok(db.query_row(query, [hex(carol)], |r| r.get::<_, i64>(0))?)));
        server.runtime.block_on(read).unwrap()
    };
    // A frame within the minute writes nothing; one past it does.
    for (at, seen) in [(30, 0), (120, 120)] {
        server.at(START + at);
        socket.send(&json!({ "type": "subscribe", "conversation": "world" }));
        assert_eq!(socket.next()["type"], "subscribed");
        assert_eq!(last_seen(), START as i64 + seen);
    }
}
