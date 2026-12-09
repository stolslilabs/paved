//! The read marks and the overview (#1233 part 10): the World's unread messages are another's, not deleted, of an
//! author the reader neither mutes nor blocks, after their read mark; the overview and the page count them, the badge
//! never does; the notice and the first visit of the Chat tab are kept once. All of it is a player's only.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use common::{START, Server, TempFile, Writer, refused};
use paved_protocol::Felt;
use paved_protocol::wire::chat::{ChatKind, ChatOverview, ConversationPage};
use paved_protocol::wire::social::ErrorCode;
use paved_social::store::hex;
use serde_json::json;

fn overview(server: &Server, token: &str) -> ChatOverview {
    let (status, body) = server.request("GET", "/v1/chat", Some(token));
    assert_eq!(status, 200, "{body}");
    serde_json::from_str(&body).unwrap()
}

/// The World's unread count in the overview, checked equal to the page's, and its last message's text.
fn unread(server: &Server, token: &str) -> (u64, Option<String>) {
    let overview = overview(server, token);
    let [world] = &overview.conversations[..] else {
        panic!("the World only until S4")
    };
    let page = server.request("GET", "/v1/conversations/world", Some(token)).1;
    let page: ConversationPage = serde_json::from_str(&page).unwrap();
    assert_eq!(
        (world, overview.badge),
        (&page.conversation, 0),
        "the World never badges"
    );
    let text = world
        .last
        .as_ref()
        .and_then(|last| serde_json::to_value(&last.body).ok());
    (
        world.unread,
        text.and_then(|body| body["text"].as_str().map(str::to_owned)),
    )
}

fn post(server: &Server, token: &str, path: &str, target: Option<Felt>) -> u16 {
    let body = target.map_or(String::new(), |t| json!({ "target": t.to_hex_string() }).to_string());
    server.send("POST", path, Some(token), &body).0
}

/// `sql`'s value for Carol, read from the store.
fn query(server: &Server, sql: &'static str) -> Option<i64> {
    let me = hex(Felt::from(0xca401u32));
    let read = server
        .social
        .db(move |s| s.read(|db| Ok(db.query_row(sql, [me], |r| r.get(0))?)));
    server.runtime.block_on(read).unwrap()
}

#[test]
fn the_world_counts_what_a_player_has_not_read_until_they_mark_it() {
    let file = TempFile::new("reads");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 2));
    let carol = server.session(Felt::from(0xca401u32), Felt::ONE);

    let first = overview(&server, &carol);
    assert_eq!(first.conversations[0].kind, ChatKind::World);
    assert_eq!((first.requests.len(), first.badge, first.notice_seen), (0, 0, false));
    assert_eq!(unread(&server, &carol), (0, None));

    // Others' messages are unread, one's own never.
    let one = alice.write(&server, "one", 0);
    bob.write(&server, "two", 0);
    assert_eq!(unread(&server, &carol), (2, Some("two".into())));
    assert_eq!(unread(&server, &alice.token), (1, Some("two".into())));

    // A muted or blocked author's are not counted (nor shown last), until unmuted; a deleted message is not.
    assert_eq!(post(&server, &carol, "/v1/me/mute", Some(bob.account)), 204);
    assert_eq!(unread(&server, &carol), (1, Some("one".into())));
    assert_eq!(post(&server, &carol, "/v1/me/unmute", Some(bob.account)), 204);
    assert_eq!(post(&server, &carol, "/v1/me/block", Some(alice.account)), 204);
    assert_eq!(unread(&server, &carol), (1, Some("two".into())));
    assert_eq!(post(&server, &carol, "/v1/me/unblock", Some(alice.account)), 204);
    let path = format!("/v1/conversations/world/messages/{}/delete", one.id);
    assert_eq!(server.request("POST", &path, Some(&alice.token)).0, 204);
    assert_eq!(unread(&server, &carol).0, 1);

    // Marked read, then a new message: one unread again. A mark never goes back.
    assert_eq!(post(&server, &carol, "/v1/conversations/world/read", None), 204);
    assert_eq!(unread(&server, &carol), (0, Some("two".into())));
    server.at(START + 10);
    alice.write(&server, "three", 0);
    assert_eq!(unread(&server, &carol).0, 1);
    assert_eq!(
        unread(&server, &bob.token).0,
        1,
        "Bob never marked: Alice's deleted message is not counted"
    );
    let mark = "SELECT message FROM reads WHERE player = ?1";
    let marked = query(&server, mark);
    assert_eq!(post(&server, &carol, "/v1/conversations/world/read", None), 204);
    let again = query(&server, mark);
    assert!(again > marked);

    // The notice, and the first visit of the Chat tab, are kept once.
    assert_eq!(
        [0; 2].map(|_| post(&server, &carol, "/v1/me/notice-seen", None)),
        [204; 2]
    );
    assert!(overview(&server, &carol).notice_seen);
    assert!(!overview(&server, &alice.token).notice_seen);
    assert_eq!(post(&server, &carol, "/v1/me/chat-visited", None), 204);
    server.at(START + 60);
    assert_eq!(post(&server, &carol, "/v1/me/chat-visited", None), 204);
    let visited = query(&server, "SELECT chat_visited_at FROM players WHERE account = ?1");
    assert_eq!(visited, Some(START as i64 + 10));

    // A guest has none of it.
    for (method, path) in [
        ("GET", "/v1/chat"),
        ("POST", "/v1/conversations/world/read"),
        ("POST", "/v1/me/notice-seen"),
        ("POST", "/v1/me/chat-visited"),
    ] {
        assert_eq!(
            refused(server.request(method, path, None)),
            (401, ErrorCode::Unauthenticated)
        );
    }
}
