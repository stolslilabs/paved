//! The socket (#1233 part 6): a guest reads the World only and no frame writes; each reader's events carry their own
//! head; a deletion reaches every reader; a client cut off resumes with nothing missed and nothing twice, or is told to
//! resync when the gap is too large.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;
use std::time::Duration;

use common::{START, Server, TempFile, Writer};
use futures_util::{SinkExt, StreamExt};
use paved_protocol::Felt;
use paved_social::events::{EVENTS_KEPT, record};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, connect_async};

struct Client<'a>(&'a Server, WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>);

impl<'a> Client<'a> {
    /// A socket whose first frame is `first`.
    fn open(server: &'a Server, first: Value) -> Client<'a> {
        let url = format!("ws://{}/v1/socket", server.addr);
        let mut client = Client(server, server.runtime.block_on(connect_async(url)).unwrap().0);
        client.send(first);
        client
    }

    /// A player's socket following the World from `after`; its `subscribed` frame or refusal read.
    fn player(server: &'a Server, token: &str, after: Option<u64>) -> (Client<'a>, Value) {
        let mut client = Client::open(server, json!({ "type": "auth", "token": token }));
        client.send(json!({ "type": "subscribe", "conversation": "world", "after": after }));
        let first = client.next();
        (client, first)
    }

    fn send(&mut self, frame: Value) {
        self.0
            .runtime
            .block_on(self.1.send(Message::text(frame.to_string())))
            .unwrap();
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

    fn closed(&mut self) -> bool {
        self.within(Duration::from_secs(5)).is_none()
    }
}

fn kind_seq(frame: &Value) -> (&str, u64) {
    (frame["type"].as_str().unwrap(), frame["seq"].as_u64().unwrap_or(0))
}

fn delete(server: &Server, writer: &Writer, id: &str) {
    let path = format!("/v1/conversations/world/messages/{id}/delete");
    assert_eq!(server.request("POST", &path, Some(&writer.token)).0, 204);
}

#[test]
fn a_guest_reads_the_world_only_and_each_player_gets_their_own_head() {
    let file = TempFile::new("socket-heads");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    // Carol, at level 1 (the indexer's for a player it has no level of), may not write.
    let carol = server.session(Felt::from(0xca401u32), Felt::ONE);
    let mut guest = Client::open(&server, json!({ "type": "subscribe", "conversation": null }));
    assert_eq!(
        guest.next(),
        json!({ "type": "subscribed", "conversation": "world", "seq": 0 })
    );
    let mut players = [&alice.token, &bob.token, &carol].map(|token| Client::player(&server, token, None).0);

    let row = alice.write(&server, "first", 0);
    let [a, b, c] = players.each_mut().map(|s| s.next());
    let g = guest.next();
    let may = |e: &Value| {
        (
            e["message"]["may_delete"].as_bool(),
            e["message"]["may_report"].as_bool(),
        )
    };
    let (yes, no) = (Some(true), Some(false));
    assert_eq!([&a, &b, &c, &g].map(may), [(yes, no), (no, yes), (no, yes), (no, no)]);
    let refusals = [&a, &b, &c, &g].map(|e| e["head"]["write_refusal"].clone());
    assert_eq!(
        refusals,
        [Value::Null, Value::Null, json!("level-low"), json!("unauthenticated")]
    );
    assert_eq!(
        (kind_seq(&g), g["message"]["id"].as_str()),
        (("message", 1), Some(row.id.as_str()))
    );
    assert_eq!(
        (&a["head"]["next_send_at"], &b["head"]["next_send_at"]),
        (&json!(START + 5), &json!(START))
    );

    // The author's deletion reaches every reader, the head's last message shown deleted.
    delete(&server, &alice, &row.id);
    for socket in players.iter_mut().chain([&mut guest]) {
        let event = socket.next();
        assert_eq!(
            (kind_seq(&event), event["id"].as_str()),
            (("deleted", 2), Some(row.id.as_str()))
        );
        assert_eq!(event["head"]["conversation"]["last"]["body"], Value::Null);
    }

    // No other conversation, no late sign-in, and a frame that is none (a write) closes the socket.
    guest.send(json!({ "type": "subscribe", "conversation": "guild:1" }));
    assert_eq!(guest.next()["error"]["code"], "not-found");
    guest.send(json!({ "type": "auth", "token": alice.token }));
    assert_eq!(guest.next()["error"]["code"], "invalid");
    guest.send(json!({ "type": "post", "conversation": "world", "text": "hi" }));
    assert!(guest.closed());
    // A token that names no session is refused, and the socket closed.
    let (mut stranger, refused) = Client::player(&server, &"ab".repeat(32), None);
    assert_eq!(
        (refused["error"]["code"].as_str(), stranger.closed()),
        (Some("unauthenticated"), true)
    );
}

#[test]
fn a_client_cut_off_resumes_with_nothing_missed_and_nothing_twice() {
    let file = TempFile::new("socket-resume");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    let (mut socket, _) = Client::player(&server, &bob.token, None);
    alice.write(&server, "one", 0);
    assert_eq!(kind_seq(&socket.next()), ("message", 1));

    // The cut: what comes meanwhile is sent on the resume, as it reads now (the deleted message without its text).
    drop(socket);
    server.at(START + 10);
    let two = alice.write(&server, "two", 0);
    server.at(START + 20);
    alice.write(&server, "three", 0);
    delete(&server, &alice, &two.id);
    let (mut socket, subscribed) = Client::player(&server, &bob.token, Some(1));
    assert_eq!(
        subscribed,
        json!({ "type": "subscribed", "conversation": "world", "seq": 1 })
    );
    let missed = [socket.next(), socket.next(), socket.next()];
    assert_eq!(
        missed.each_ref().map(kind_seq),
        [("message", 2), ("message", 3), ("deleted", 4)]
    );
    assert_eq!(missed[0]["message"]["body"], Value::Null);
    assert_eq!(missed[1]["message"]["body"]["text"], "three");

    // Then live, each event once.
    server.at(START + 30);
    alice.write(&server, "four", 0);
    assert_eq!(kind_seq(&socket.next()), ("message", 5));
    assert_eq!(socket.within(Duration::from_millis(300)), None);

    // A resume past the last event, or from before the events kept, is told to read the page again.
    let resync = json!({ "type": "resync", "conversation": "world" });
    assert_eq!(Client::player(&server, &bob.token, Some(9)).1, resync);
    let events =
        |db: &mut rusqlite::Connection| (0..EVENTS_KEPT).try_for_each(|_| record(db, "world", 1, true).map(drop));
    server
        .runtime
        .block_on(server.social.db(move |s| s.write(|db| Ok(events(db)?))))
        .unwrap();
    // Events 6 to 1,005 are kept: a client holding 5 resumes, one holding 4 cannot.
    assert_eq!(Client::player(&server, &bob.token, Some(5)).1["type"], "subscribed");
    assert_eq!(Client::player(&server, &bob.token, Some(4)).1, resync);
}

#[test]
fn a_block_hides_its_author_from_the_blocker_live_on_resume_and_in_the_head() {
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
    assert_eq!(kind_seq(&seen), ("message", 2));
    // Nor on a resume, where the head's last is his own message, not hers written after it.
    server.at(START + 10);
    alice.write(&server, "hidden too", 0);
    let (mut resumed, _) = Client::player(&server, &bob.token, Some(0));
    let event = resumed.next();
    assert_eq!(kind_seq(&event), ("message", 2));
    assert_eq!(event["head"]["conversation"]["last"]["body"]["text"], "seen");
    assert_eq!(resumed.within(Duration::from_millis(300)), None);
    // Unblocked, her messages come again.
    block(false);
    server.at(START + 20);
    alice.write(&server, "shown", 0);
    let event = resumed.next();
    assert_eq!(event["message"]["body"]["text"], "shown");
    assert_eq!(event["head"]["conversation"]["last"]["body"]["text"], "shown");
    assert_eq!(socket.next()["message"]["body"]["text"], "shown");
}
