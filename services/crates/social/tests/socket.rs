//! The socket (#1233 parts 6 to 11): a guest reads the World only and no frame writes; each reader's events carry
//! their own head; a deletion reaches every reader; every socket reads the World's one broadcast, and one that leaves
//! it and comes back gets each event once; a block or a mute stops its author's messages to the reader at once, live
//! and on a resume, and the head counts what the reader has not read; a client cut off resumes with nothing missed and
//! nothing twice, or is told to resync when the gap is too large; the session is checked again: the level, presence
//! and its end.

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
        let subscribe = json!({ "type": "subscribe", "conversation": "world", "after": after });
        let mut client = Client::open(server, &[json!({ "type": "auth", "token": token }), subscribe]);
        let first = client.next();
        (client, first)
    }

    fn send(&mut self, frame: &Value) {
        let sent = self.1.send(Message::text(frame.to_string()));
        self.0.runtime.block_on(sent).unwrap();
    }

    /// The next frame; `None` once the socket is closed, or when nothing came for 5 seconds.
    fn within(&mut self) -> Option<Value> {
        self.within_for(Duration::from_secs(5))
    }

    /// The next frame; `None` once the socket is closed, or when nothing came for `wait`.
    fn within_for(&mut self, wait: Duration) -> Option<Value> {
        let next = self.1.next();
        let next = self
            .0
            .runtime
            .block_on(async { tokio::time::timeout(wait, next).await });
        match next.ok()?? {
            Ok(Message::Text(text)) => serde_json::from_str(&text).ok(),
            _ => None,
        }
    }

    fn next(&mut self) -> Value {
        self.within().expect("a frame")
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
    let subscribed = json!({ "type": "subscribed", "conversation": "world", "seq": 0 });
    let mut sockets = [&alice.token, &bob.token, &carol].map(|token| Client::player(&server, token, None));
    assert!(sockets.iter().all(|(_, first)| *first == subscribed));
    let mut guest = Client::open(&server, &[json!({ "type": "subscribe", "conversation": null })]);
    assert_eq!(guest.next(), subscribed);
    let id = alice.write(&server, "first", 0).id;
    let heads = sockets.each_mut().map(|(socket, _)| {
        let event = socket.next();
        let (message, head) = (&event["message"], &event["head"]);
        assert_eq!(
            (&event["seq"], &message["id"], &head["conversation"]["last"]["id"]),
            (&json!(1), &json!(id), &json!(id))
        );
        json!([
            message["may_delete"],
            message["may_report"],
            head["write_refusal"],
            head["next_send_at"]
        ])
    });
    let mine = json!([true, false, null, START + 5]);
    let others = [
        json!([false, true, null, START]),
        json!([false, true, "level-low", START]),
    ];
    assert_eq!(heads, [mine, others[0].clone(), others[1].clone()]);
    let g = guest.next();
    assert_eq!(
        (kind_seq(&g), &g["message"]["id"], &g["message"]["may_report"]),
        (("message", 1), &json!(id), &json!(false))
    );
    assert_eq!(g["head"]["write_refusal"], "unauthenticated");

    // The author's deletion reaches every reader, the head's last message shown deleted.
    delete(&server, &alice, &id);
    for socket in sockets.iter_mut().map(|(socket, _)| socket).chain([&mut guest]) {
        let event = socket.next();
        assert_eq!((kind_seq(&event), &event["id"]), (("deleted", 2), &json!(id)));
        assert_eq!(event["head"]["conversation"]["last"]["body"], Value::Null);
    }

    // No other conversation, no second sign-in, and a frame that is none (a write) closes the socket.
    let socket = &mut sockets[1].0;
    socket.send(&json!({ "type": "subscribe", "conversation": "guild:1" }));
    assert_eq!(socket.next()["error"]["code"], "not-found");
    socket.send(&json!({ "type": "auth", "token": alice.token }));
    assert_eq!(socket.next()["error"]["code"], "invalid");
    socket.send(&json!({ "type": "post", "conversation": "world", "text": "hi" }));
    assert_eq!(socket.within(), None);
    // A guest may not sign in late, nor write.
    guest.send(&json!({ "type": "auth", "token": alice.token }));
    assert_eq!(guest.next()["error"]["code"], "invalid");
    guest.send(&json!({ "type": "post", "conversation": "world", "text": "hi" }));
    assert_eq!(guest.within(), None);
    // A token that names no session is refused, and the socket closed.
    let mut stranger = Client::open(&server, &[json!({ "type": "auth", "token": "ab".repeat(32) })]);
    assert_eq!(
        (stranger.next()["error"]["code"].clone(), stranger.within()),
        (json!("unauthenticated"), None)
    );
}

#[test]
fn every_socket_reads_the_worlds_broadcast_and_one_that_leaves_and_comes_back_gets_each_event_once() {
    let file = TempFile::new("socket-fan-out");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    let world = json!({ "type": "subscribe", "conversation": "world" });
    let mut readers: Vec<Client> = (0..20)
        .map(|_| Client::open(&server, std::slice::from_ref(&world)))
        .collect();
    let (mut bobs, _) = Client::player(&server, &bob.token, None);
    readers
        .iter_mut()
        .for_each(|reader| assert_eq!(reader.next()["type"], "subscribed"));
    let one = alice.write(&server, "one", 0).id;
    for reader in readers.iter_mut().chain([&mut bobs]) {
        assert_eq!(kind_seq(&reader.next()), ("message", 1));
    }

    // Bob leaves the World: nothing reaches him, the other readers go on.
    bobs.send(&json!({ "type": "unsubscribe", "conversation": "world" }));
    assert_eq!(bobs.within_for(Duration::from_millis(300)), None);
    server.at(START + 10);
    alice.write(&server, "two", 0);
    delete(&server, &alice, &one);
    assert_eq!(bobs.within_for(Duration::from_millis(300)), None);
    for reader in &mut readers {
        assert_eq!(
            [reader.next(), reader.next()].each_ref().map(kind_seq),
            [("message", 2), ("deleted", 3)]
        );
    }

    // He comes back from where he left: what he missed, then live, each event once.
    bobs.send(&json!({ "type": "subscribe", "conversation": "world", "after": 1 }));
    let back = [bobs.next(), bobs.next(), bobs.next()];
    assert_eq!(
        back.each_ref().map(kind_seq),
        [("subscribed", 1), ("message", 2), ("deleted", 3)]
    );
    server.at(START + 20);
    alice.write(&server, "three", 0);
    for reader in readers.iter_mut().chain([&mut bobs]) {
        assert_eq!(kind_seq(&reader.next()), ("message", 4));
        assert_eq!(reader.within_for(Duration::from_millis(100)), None);
    }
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
    assert_eq!(socket.within_for(Duration::from_millis(300)), None);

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
    // Bob blocks Alice once subscribed: her next message is not sent to him, on that socket or one opened after.
    let (mut socket, _) = Client::player(&server, &bob.token, None);
    block(true);
    let (mut later, _) = Client::player(&server, &bob.token, None);
    alice.write(&server, "hidden", 0);
    bob.write(&server, "seen", 0);
    for socket in [&mut socket, &mut later] {
        let seen = socket.next();
        assert_eq!(
            (&seen["seq"], &seen["message"]["body"]["text"]),
            (&json!(2), &json!("seen"))
        );
    }
    // Nor her deletion, live or on a resume, where the head's last is his own message, not hers written after it.
    server.at(START + 10);
    let hidden = alice.write(&server, "hidden too", 0);
    delete(&server, &alice, &hidden.id);
    server.at(START + 15);
    alice.write(&server, "hidden last", 0);
    let (mut resumed, _) = Client::player(&server, &bob.token, Some(0));
    let event = resumed.next();
    assert_eq!(kind_seq(&event), ("message", 2));
    assert_eq!(event["head"]["conversation"]["last"]["body"]["text"], "seen");
    assert_eq!(resumed.within_for(Duration::from_millis(300)), None);
    // Unblocked, her messages come again (the first frame since her deletion on the live socket), and her message is
    // the head's last.
    block(false);
    server.at(START + 20);
    alice.write(&server, "shown", 0);
    for socket in [&mut socket, &mut resumed] {
        let shown = socket.next();
        assert_eq!(
            (kind_seq(&shown), &shown["message"]["body"]["text"]),
            (("message", 6), &json!("shown"))
        );
        assert_eq!(shown["head"]["conversation"]["last"]["body"]["text"], "shown");
    }
}

#[test]
fn a_mute_hides_its_author_on_the_socket_and_the_heads_unread_count_follows_the_events() {
    let file = TempFile::new("socket-reads");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    let target = json!({ "target": alice.account.to_hex_string() }).to_string();
    let token = bob.token.clone();
    let write = |path: &str| assert_eq!(server.send("POST", path, Some(&token), &target).0, 204);
    let (mut socket, _) = Client::player(&server, &bob.token, None);
    let next = |socket: &mut Client| {
        let event = socket.next();
        let head = &event["head"]["conversation"];
        let text = head["last"]["body"]["text"].as_str().map(str::to_owned);
        (kind_seq(&event).1, head["unread"].as_u64().unwrap(), text)
    };
    // Another's message counts, one's own not; its deletion takes it back.
    let one = alice.write(&server, "one", 0);
    assert_eq!(next(&mut socket), (1, 1, Some("one".into())));
    bob.write(&server, "mine", 0);
    assert_eq!(next(&mut socket), (2, 1, Some("mine".into())));
    delete(&server, &alice, &one.id);
    assert_eq!(next(&mut socket), (3, 0, Some("mine".into())));
    // Marked read over HTTP: the next event's head has read it again.
    server.at(START + 10);
    alice.write(&server, "two", 0);
    assert_eq!(next(&mut socket), (4, 1, Some("two".into())));
    write("/v1/conversations/world/read");
    server.at(START + 20);
    alice.write(&server, "three", 0);
    assert_eq!(next(&mut socket), (5, 1, Some("three".into())));
    // Muted: her messages are not sent, nor counted, nor the head's last; on a resume neither, nothing counted twice.
    write("/v1/me/mute");
    server.at(START + 30);
    alice.write(&server, "hidden", 0);
    bob.write(&server, "after", 0);
    assert_eq!(next(&mut socket), (7, 0, Some("after".into())));
    let (mut resumed, _) = Client::player(&server, &bob.token, Some(0));
    assert_eq!(next(&mut resumed), (2, 0, Some("after".into())));
    assert_eq!(next(&mut resumed), (7, 0, Some("after".into())));
    // Unmuted: her messages since the mark count again, the one that comes with it once.
    write("/v1/me/unmute");
    server.at(START + 40);
    alice.write(&server, "shown", 0);
    for socket in [&mut socket, &mut resumed] {
        assert_eq!(next(socket), (8, 3, Some("shown".into())));
    }
}

#[test]
fn a_socket_checks_its_session_again_its_level_presence_and_end() {
    let file = TempFile::new("socket-session");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut alice = Writer::new(&server, 0, 2);
    // Carol, at level 1, follows the World.
    let carol = Felt::from(0xca401u32);
    let token = server.session(carol, Felt::ONE);
    let (mut socket, _) = Client::player(&server, &token, None);
    let subscribe = json!({ "type": "subscribe", "conversation": "world" });
    // At `at`, Carol sends `frame`, or Alice writes: what Carol's socket answers, and when Carol was last seen.
    let mut next = |at: u64, frame: Option<&Value>| {
        server.at(START + at);
        frame.map_or_else(|| drop(alice.write(&server, "hi", 0)), |frame| socket.send(frame));
        let query = "SELECT last_seen FROM players WHERE account = ?1";
        let seen = server
            .social
            .db(move |s| s.read(|db| Ok(db.query_row(query, [hex(carol)], |r| r.get::<_, i64>(0))?)));
        (socket.within(), server.runtime.block_on(seen).unwrap() - START as i64)
    };
    // Her frames are activity: presence is written once a minute, as a request's.
    assert_eq!(next(30, Some(&subscribe)).1, 0);
    assert_eq!(next(120, Some(&subscribe)).1, 120);
    // Past the level's minute she is at level 2: the head says she may write.
    server.indexer.0.lock().unwrap().insert(carol, 2);
    assert_eq!(next(181, None).0.unwrap()["head"]["write_refusal"], Value::Null);
    // She logs out (a request: she is seen at 181). Her next frame is refused, the socket closed, and no presence written.
    assert_eq!(server.request("POST", "/v1/logout", Some(&token)).0, 204);
    let (refused, seen) = next(300, Some(&subscribe));
    assert_eq!(
        (&refused.unwrap()["error"]["code"], seen),
        (&json!("unauthenticated"), 181)
    );
    assert_eq!(socket.within(), None);
}

#[test]
fn a_moderators_deletion_from_another_process_reaches_the_sockets_live_and_on_a_resume() {
    use paved_social::moderation::Moderator;
    use paved_social::store::Store;

    let file = TempFile::new("socket-moderator");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 5), Writer::new(&server, 1, 5));
    let (mut reader, first) = Client::player(&server, &bob.token, None);
    assert_eq!(kind_seq(&first), ("subscribed", 0));
    let first = alice.write(&server, "one", 0);
    assert_eq!(kind_seq(&reader.next()), ("message", 1));

    // The command line's own file and process: no broadcast. An idle reader gets the deletion within a few ticks.
    let store = Store::open(&file.0).unwrap();
    let ops = Moderator::new(&store, "ops", START).unwrap();
    assert!(ops.delete("world", first.id.parse().unwrap(), None).unwrap().is_ok());
    let deleted = reader
        .within_for(Duration::from_secs(10))
        .expect("the deletion, read from the file");
    assert_eq!((kind_seq(&deleted), &deleted["id"]), (("deleted", 2), &json!(first.id)));

    // A deletion followed at once by a message: the message's gap is filled first, in order.
    server.at(START + 10);
    let second = alice.write(&server, "two", 0);
    assert_eq!(kind_seq(&reader.next()), ("message", 3));
    assert!(ops.delete("world", second.id.parse().unwrap(), None).unwrap().is_ok());
    server.at(START + 20);
    alice.write(&server, "three", 0);
    let frames = [reader.next(), reader.next()];
    assert_eq!(frames.each_ref().map(kind_seq), [("deleted", 4), ("message", 5)]);
    assert_eq!(frames[0]["id"], json!(second.id));
    assert_eq!(reader.within_for(Duration::from_secs(6)), None, "nothing twice");

    // A resume from before the deletion replays it.
    let (mut resumed, first) = Client::player(&server, &bob.token, Some(3));
    assert_eq!(kind_seq(&first), ("subscribed", 3));
    assert_eq!(
        [resumed.next(), resumed.next()].each_ref().map(kind_seq),
        [("deleted", 4), ("message", 5)]
    );
}
