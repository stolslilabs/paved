//! The World over HTTP (#1233): a signed message is kept filtered, paged to guests and players; each refusal has its
//! code; the author deletes, another player reports; a deletion does not lift the repeat refusal; a level that cannot be
//! read is a page's write refusal.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile, Writer, chain_id, refused};
use paved_protocol::TypedMessage;
use paved_protocol::wire::chat::{ChatBody, ChatRow, ConversationPage, WorldPost};
use paved_protocol::wire::social::ErrorCode;
use serde_json::json;

fn page(server: &Server, query: &str, token: Option<&str>) -> ConversationPage {
    let (status, body) = server.request("GET", &format!("/v1/conversations/world{query}"), token);
    assert_eq!(status, 200, "{body}");
    serde_json::from_str(&body).unwrap()
}

fn text(row: &ChatRow) -> Option<(&str, Option<&str>)> {
    match &row.body {
        Some(ChatBody::Text { text, reply_to }) => Some((text, reply_to.as_deref())),
        _ => None,
    }
}

#[test]
fn a_signed_message_is_kept_filtered_and_served_to_guests_and_players() {
    let file = TempFile::new("world-kept");
    let words = vec!["darn".to_string(), "heck".to_string()];
    let server = Server::with_words(&file, Arc::new(AtomicU64::new(START)), words);
    let (mut alice, bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 5));
    let row = alice.write(&server, "  Darn   it, heck!  ", 0);
    assert_eq!(text(&row), Some(("••• it, •••!", None)));
    assert_eq!(
        (row.at, row.author.level, row.may_delete, row.may_report),
        (START, 2, true, false)
    );
    assert_eq!(row.author.address, format!("0x{:064x}", alice.account));
    let signed = Some("  Darn   it, heck!  ".to_string());
    assert_eq!(originals(&server), [signed], "the text as signed, for the moderators");
    assert_eq!(
        refused(server.send("POST", "/v1/conversations/world", Some(&alice.token), "{}")),
        (400, ErrorCode::Invalid),
        "not a World message"
    );

    let guest = page(&server, "", None);
    assert_eq!(
        guest.messages,
        [ChatRow {
            may_delete: false,
            ..row.clone()
        }]
    );
    assert_eq!(
        (guest.write_refusal, guest.before.as_deref()),
        (Some(ErrorCode::Unauthenticated), None)
    );
    assert_eq!(guest.conversation.last.as_ref().map(|r| &r.id), Some(&row.id));
    let mine = page(&server, "", Some(&alice.token));
    assert_eq!(
        (mine.messages[0].may_delete, mine.messages[0].may_report),
        (true, false)
    );
    assert_eq!((mine.write_refusal, mine.next_send_at), (None, START + 5));
    let theirs = page(&server, "", Some(&bob.token));
    assert_eq!(
        (theirs.messages[0].may_delete, theirs.messages[0].may_report),
        (false, true)
    );
    assert_eq!(theirs.next_send_at, START);
    let other = "ab".repeat(32);
    assert_eq!(
        refused(server.request("GET", "/v1/conversations/world", Some(&other))).0,
        401
    );
    assert_eq!(
        refused(server.request("GET", "/v1/conversations/world?after=1", None)),
        (400, ErrorCode::Invalid)
    );
}

#[test]
fn each_refusal_has_its_code() {
    let file = TempFile::new("world-refusals");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut carol) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 1));
    let code = |w: &Writer, post: &WorldPost| refused(w.send(&server, post));

    assert_eq!(carol.refused(&server, ("hi", 0, START)), (422, ErrorCode::LevelLow));
    let low = page(&server, "", Some(&carol.token));
    assert_eq!(low.write_refusal, Some(ErrorCode::LevelLow));
    assert_eq!(alice.refused(&server, (" \n ", 0, START)), (422, ErrorCode::Empty));
    assert_eq!(
        alice.refused(&server, (&"é".repeat(201), 0, START)),
        (422, ErrorCode::TooLong)
    );
    let guest = server.send(
        "POST",
        "/v1/conversations/world",
        None,
        &serde_json::to_string(&alice.post("hi", 0, START)).unwrap(),
    );
    assert_eq!(refused(guest), (401, ErrorCode::Unauthenticated));

    // The signed form: another's signature, a text not signed, a time off by more than 5 minutes, another conversation.
    let mut post = alice.post("hi", 0, START);
    post.signature = carol.sign(post.message.message_hash(chain_id(), alice.account));
    assert_eq!(code(&alice, &post), (401, ErrorCode::BadSignature));
    let mut post = alice.post("hi", 0, START);
    post.text = "hello".into();
    assert_eq!(code(&alice, &post), (400, ErrorCode::Invalid));
    assert_eq!(
        alice.refused(&server, ("hi", 0, START - 301)),
        (400, ErrorCode::Invalid)
    );
    assert_eq!(
        carol.refused(&server, ("hi", 0, START + 301)),
        (400, ErrorCode::Invalid)
    );
    assert_eq!(
        code(&carol, &alice.post("hi", 0, START)),
        (400, ErrorCode::Invalid),
        "signed by another account"
    );

    // The rates and the repeat, on the service's clock; a replayed counter.
    let first = alice.write(&server, "Hello there", 0);
    let replay = alice.post("again", 0, START);
    alice.counter -= 2;
    assert_eq!(
        alice.refused(&server, ("again", 0, START)),
        (400, ErrorCode::Invalid),
        "the counter must rise"
    );
    alice.counter += 2;
    let (status, body) = alice.send(&server, &replay);
    assert_eq!(refused((status, body)), (429, ErrorCode::TooFast));
    server.at(START + 5);
    assert_eq!(
        alice.refused(&server, ("hello  THERE", 0, START + 5)),
        (422, ErrorCode::Repeat)
    );
    for n in 1..10 {
        server.at(START + 5 * n);
        alice.write(&server, &format!("m{n}"), 0);
    }
    server.at(START + 50);
    assert_eq!(
        alice.refused(&server, ("m10", 0, START + 50)),
        (429, ErrorCode::PerMinute)
    );
    assert_eq!(page(&server, "", Some(&alice.token)).next_send_at, START + 60);

    // A reply's target: of the World, not deleted.
    let id: u64 = first.id.parse().unwrap();
    server.at(START + 60);
    let reply = alice.write(&server, "a reply", id);
    assert_eq!(text(&reply), Some(("a reply", Some(first.id.as_str()))));
    server.at(START + 65);
    assert_eq!(
        alice.refused(&server, ("to none", 999, START + 65)),
        (404, ErrorCode::NotFound)
    );
    let deleted = server.request(
        "POST",
        &format!("/v1/conversations/world/messages/{id}/delete"),
        Some(&alice.token),
    );
    assert_eq!(deleted.0, 204);
    assert_eq!(
        alice.refused(&server, ("to a deleted one", id, START + 65)),
        (422, ErrorCode::Deleted)
    );

    // The indexer down: a level kept a minute serves, then `chain-unavailable`.
    server.indexer.1.store(true, Ordering::SeqCst);
    let reads = server.indexer.2.load(Ordering::SeqCst);
    server.at(START + 70);
    alice.write(&server, "still kept", 0);
    assert_eq!(server.indexer.2.load(Ordering::SeqCst), reads, "read from the cache");
    server.at(START + 200);
    assert_eq!(
        alice.refused(&server, ("now unknown", 0, START + 200)),
        (503, ErrorCode::ChainUnavailable)
    );
}

#[test]
fn pages_hold_50_oldest_first_and_name_the_older_page() {
    let file = TempFile::new("world-pages");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    // Kept as the service keeps a message (`post_world`'s row), with no signature to check: the pages read the rows.
    let fill = server.social.db(|store| {
        store.write(|db| {
            for n in 0..120 {
                db.execute(
                    "INSERT INTO messages (conversation, author, author_level, at, text, original, signed_at, counter, repeat_key) \
                     VALUES ('world', ?1, 3, ?2, 'message', 'message', ?2, ?3, x'00')",
                    rusqlite::params![format!("0x{:064x}", n % 2 + 1), START as i64 + 3 * n, n.to_string()],
                )?;
            }
            Ok(())
        })
    });
    server.runtime.block_on(fill).unwrap();
    let ids: Vec<String> = (1..=120).map(|id: u32| id.to_string()).collect();
    let mut read = Vec::new();
    let mut query = String::new();
    for size in [50, 50, 20] {
        let page = page(&server, &query, None);
        assert_eq!(page.messages.len(), size);
        assert_eq!(page.conversation.last.as_ref().map(|r| &r.id), ids.last());
        read.splice(0..0, page.messages.iter().map(|m| m.id.clone()));
        match page.before {
            Some(before) => query = format!("?before={before}"),
            None => assert_eq!(size, 20),
        }
    }
    assert_eq!(read, ids);
}

/// The `original` column of each message, by id.
fn originals(server: &Server) -> Vec<Option<String>> {
    let read = server.social.db(|store| {
        store.read(|db| {
            let mut rows = db.prepare("SELECT original FROM messages ORDER BY id")?;
            Ok(rows.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?)
        })
    });
    server.runtime.block_on(read).unwrap()
}

#[test]
fn the_author_deletes_and_another_player_reports_once() {
    let file = TempFile::new("world-delete");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 2));
    let (reported, other) = (bob.write(&server, "reported", 0), alice.write(&server, "other", 0));
    server.at(START + 5);
    let plain = bob.write(&server, "plain", 0);
    let delete = |w: &Writer, id: &str| {
        let path = format!("/v1/conversations/world/messages/{id}/delete");
        server.request("POST", &path, Some(&w.token))
    };
    let report = |w: &Writer, conversation: &str, id: &str, reason: &str| {
        let body = json!({ "conversation": conversation, "message": id, "reason": reason, "revealed": [] });
        server.send("POST", "/v1/reports", Some(&w.token), &body.to_string())
    };

    assert_eq!(refused(delete(&alice, &reported.id)), (422, ErrorCode::NotAuthor));
    assert_eq!(refused(delete(&alice, "77")), (404, ErrorCode::NotFound));
    assert_eq!(refused(delete(&alice, "x")), (404, ErrorCode::NotFound));
    assert_eq!(
        refused(report(&alice, "world", &other.id, "spam")),
        (422, ErrorCode::SelfTarget)
    );
    assert_eq!(
        refused(report(&alice, "world", &reported.id, "boring")),
        (422, ErrorCode::Reason)
    );
    assert_eq!(
        refused(report(&alice, "guild:1", &reported.id, "spam")),
        (404, ErrorCode::NotFound)
    );
    assert_eq!(report(&alice, "world", &reported.id, "scam").0, 204);
    assert_eq!(
        refused(report(&alice, "world", &reported.id, "spam")),
        (422, ErrorCode::ReportedAlready)
    );
    assert!(
        !page(&server, "", Some(&alice.token)).messages[0].may_report,
        "reported already"
    );

    // Deleted by their author: served with no body to everyone, refused twice; a report keeps the signed text for the
    // moderators, and a message with none loses it.
    assert_eq!(delete(&bob, &reported.id).0, 204);
    assert_eq!(delete(&bob, &plain.id).0, 204);
    assert_eq!(refused(delete(&bob, &reported.id)), (422, ErrorCode::Deleted));
    assert_eq!(
        refused(report(&alice, "world", &plain.id, "spam")),
        (422, ErrorCode::Deleted)
    );
    let served = page(&server, "", None).messages;
    assert_eq!((served[0].body.as_ref(), served[0].may_delete), (None, false));
    assert_eq!(text(&served[1]), Some(("other", None)));
    assert_eq!(served[2].body, None);
    assert_eq!(
        originals(&server),
        [Some("reported".to_string()), Some("other".to_string()), None]
    );
}

#[test]
fn deleting_ones_last_message_does_not_lift_the_repeat_refusal() {
    let file = TempFile::new("world-repeat");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut alice = Writer::new(&server, 0, 2);
    let row = alice.write(&server, "same text", 0);
    let path = format!("/v1/conversations/world/messages/{}/delete", row.id);
    assert_eq!(server.request("POST", &path, Some(&alice.token)).0, 204);
    server.at(START + 5);
    assert_eq!(
        alice.refused(&server, ("Same  TEXT", 0, START + 5)),
        (422, ErrorCode::Repeat)
    );
    assert_eq!(originals(&server), [None], "the text itself is gone");
}

#[test]
fn a_level_that_cannot_be_read_is_the_pages_write_refusal() {
    let file = TempFile::new("world-level-down");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut carol = Writer::new(&server, 1, 1);
    server.indexer.1.store(true, Ordering::SeqCst);
    let page = page(&server, "", Some(&carol.token));
    assert_eq!(page.write_refusal, Some(ErrorCode::ChainUnavailable));
    assert_eq!(
        carol.refused(&server, ("hi", 0, START)),
        (503, ErrorCode::ChainUnavailable)
    );
}
