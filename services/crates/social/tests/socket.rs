//! The socket (#1233 part 5): a guest reads the World only and no frame writes; a player's events carry their own head;
//! a deletion reaches every reader; a client cut off resumes with no message missed and none twice, or is told to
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
use paved_social::socket::{EVENTS_KEPT, record};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, connect_async};

struct Client(WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>);

impl Client {
    /// A socket whose first frame is `first`.
    fn open(server: &Server, first: Value) -> Client {
        let url = format!("ws://{}/v1/socket", server.addr);
        let mut client = Client(server.runtime.block_on(connect_async(url)).unwrap().0);
        client.send(server, first);
        client
    }

    /// A player's socket, following the World from `after`.
    fn player(server: &Server, token: &str, after: Option<u64>) -> Client {
        let mut client = Client::open(server, json!({ "type": "auth", "token": token }));
        client.send(
            server,
            json!({ "type": "subscribe", "conversation": "world", "after": after }),
        );
        client
    }

    fn send(&mut self, server: &Server, frame: Value) {
        server
            .runtime
            .block_on(self.0.send(Message::text(frame.to_string())))
            .unwrap();
    }

    /// The next frame, `None` once the socket is closed or within `wait` nothing came.
    fn within(&mut self, server: &Server, wait: Duration) -> Option<Value> {
        server.runtime.block_on(async {
            loop {
                match tokio::time::timeout(wait, self.0.next()).await.ok()?? {
                    Ok(Message::Text(text)) => return serde_json::from_str(&text).ok(),
                    Ok(Message::Ping(_) | Message::Pong(_)) => continue,
                    _ => return None,
                }
            }
        })
    }

    fn next(&mut self, server: &Server) -> Value {
        self.within(server, Duration::from_secs(5)).expect("a frame")
    }

    /// Nothing more comes for a while.
    fn quiet(&mut self, server: &Server) {
        assert_eq!(self.within(server, Duration::from_millis(300)), None);
    }
}

fn kind_seq(frame: &Value) -> (&str, u64) {
    (frame["type"].as_str().unwrap(), frame["seq"].as_u64().unwrap_or(0))
}

#[test]
fn a_guest_reads_the_world_only_and_no_frame_writes() {
    let file = TempFile::new("socket-guest");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut alice = Writer::new(&server, 0, 2);
    let mut guest = Client::open(&server, json!({ "type": "subscribe", "conversation": null }));
    assert_eq!(
        guest.next(&server),
        json!({ "type": "subscribed", "conversation": "world", "seq": 0 })
    );

    let row = alice.write(&server, "hello", 0);
    let event = guest.next(&server);
    assert_eq!(kind_seq(&event), ("message", 1));
    assert_eq!(event["message"]["id"], row.id.as_str());
    assert_eq!(
        (
            event["message"]["may_delete"].as_bool(),
            event["message"]["may_report"].as_bool()
        ),
        (Some(false), Some(false))
    );
    assert_eq!(event["head"]["write_refusal"], "unauthenticated");
    assert_eq!(event["head"]["conversation"]["last"]["id"], row.id.as_str());

    // No other conversation, no late sign-in, and a frame that is none (a write) closes the socket.
    guest.send(&server, json!({ "type": "subscribe", "conversation": "guild:1" }));
    assert_eq!(guest.next(&server)["error"]["code"], "not-found");
    guest.send(&server, json!({ "type": "auth", "token": alice.token }));
    assert_eq!(guest.next(&server)["error"]["code"], "invalid");
    guest.send(
        &server,
        json!({ "type": "post", "conversation": "world", "text": "hi" }),
    );
    assert_eq!(guest.within(&server, Duration::from_secs(5)), None);

    // A token that names no session is refused, and the socket closed.
    let mut stranger = Client::open(&server, json!({ "type": "auth", "token": "ab".repeat(32) }));
    assert_eq!(stranger.next(&server)["error"]["code"], "unauthenticated");
    assert_eq!(stranger.within(&server, Duration::from_secs(5)), None);
}

#[test]
fn each_reader_gets_their_own_head_and_a_deletion_reaches_every_reader() {
    let file = TempFile::new("socket-heads");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    // Carol, at level 1 (the indexer's for a player it has no level of), may not write.
    let carol = server.session(Felt::from(0xca401u32), Felt::ONE);
    let mut sockets = [&alice.token, &bob.token, &carol].map(|token| Client::player(&server, token, None));
    for socket in &mut sockets {
        assert_eq!(kind_seq(&socket.next(&server)), ("subscribed", 0));
    }
    let row = alice.write(&server, "first", 0);
    let [a, b, c] = sockets.each_mut().map(|s| s.next(&server));
    let may = |e: &Value| {
        (
            e["message"]["may_delete"].as_bool().unwrap(),
            e["message"]["may_report"].as_bool().unwrap(),
        )
    };
    assert_eq!(
        (may(&a), may(&b), may(&c)),
        ((true, false), (false, true), (false, true))
    );
    assert_eq!(a["head"]["next_send_at"], START + 5, "the author's rate limit");
    assert_eq!(b["head"]["next_send_at"], START);
    assert_eq!(
        [&a, &b, &c].map(|e| e["head"]["write_refusal"].clone()),
        [Value::Null, Value::Null, json!("level-low")]
    );

    assert_eq!(
        server
            .request(
                "POST",
                &format!("/v1/conversations/world/messages/{}/delete", row.id),
                Some(&alice.token)
            )
            .0,
        204
    );
    for socket in &mut sockets {
        let event = socket.next(&server);
        assert_eq!(kind_seq(&event), ("deleted", 2));
        assert_eq!(
            (event["conversation"].as_str(), event["id"].as_str()),
            (Some("world"), Some(row.id.as_str()))
        );
        assert_eq!(
            event["head"]["conversation"]["last"]["body"],
            Value::Null,
            "shown deleted"
        );
        socket.quiet(&server);
    }
}

#[test]
fn a_client_cut_off_resumes_with_nothing_missed_and_nothing_twice() {
    let file = TempFile::new("socket-resume");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    let mut socket = Client::player(&server, &bob.token, None);
    assert_eq!(kind_seq(&socket.next(&server)), ("subscribed", 0));
    alice.write(&server, "one", 0);
    assert_eq!(kind_seq(&socket.next(&server)), ("message", 1));

    // The cut: what comes meanwhile is sent on the resume, as it reads now (the deleted message without its text).
    drop(socket);
    server.at(START + 10);
    let two = alice.write(&server, "two", 0);
    server.at(START + 20);
    alice.write(&server, "three", 0);
    server.request(
        "POST",
        &format!("/v1/conversations/world/messages/{}/delete", two.id),
        Some(&alice.token),
    );
    let mut socket = Client::player(&server, &bob.token, Some(1));
    assert_eq!(
        socket.next(&server),
        json!({ "type": "subscribed", "conversation": "world", "seq": 1 })
    );
    let missed: Vec<Value> = (0..3).map(|_| socket.next(&server)).collect();
    assert_eq!(
        missed.iter().map(kind_seq).collect::<Vec<_>>(),
        [("message", 2), ("message", 3), ("deleted", 4)]
    );
    assert_eq!(missed[0]["message"]["body"], Value::Null);
    assert_eq!(missed[1]["message"]["body"]["text"], "three");

    // Then live, each event once.
    server.at(START + 30);
    alice.write(&server, "four", 0);
    assert_eq!(kind_seq(&socket.next(&server)), ("message", 5));
    socket.quiet(&server);

    // A resume past the last event, or from before the events kept, is told to read the page again.
    let mut ahead = Client::player(&server, &bob.token, Some(9));
    assert_eq!(
        ahead.next(&server),
        json!({ "type": "resync", "conversation": "world" })
    );
    let kept = server.social.db(|store| {
        store.write(|db| {
            for _ in 0..EVENTS_KEPT {
                record(db, "world", 1, true)?;
            }
            Ok(())
        })
    });
    server.runtime.block_on(kept).unwrap();
    // Events 6 to 1,005 are kept: a client holding 5 resumes, one holding 4 cannot.
    let mut behind = Client::player(&server, &bob.token, Some(4));
    assert_eq!(
        behind.next(&server),
        json!({ "type": "resync", "conversation": "world" })
    );
}
