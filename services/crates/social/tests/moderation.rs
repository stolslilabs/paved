//! Moderation (#1236 part 1): a sealed report enters the queue only with its franking proofs, and shows the moderator
//! exactly what it revealed; the World's reports show the original signed text; a moderator's deletion, World mute and ban
//! hold, each visible to its player with its end; the word list is the database's; every action is logged, and the log
//! is never edited.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use common::{START, Server, TempFile, Writer, chain_id, now, publish, refused};
use paved_protocol::e2e::{self, Header, KeyPair, Scope};
use paved_protocol::franking::sealed_hash;
use paved_protocol::wire::chat::{ChatBody, ConversationPage, SealedEnvelope, SealedPost};
use paved_protocol::wire::social::{ErrorCode, SocialError, WordList};
use paved_protocol::{Felt, Message, TypedMessage, U256};
use paved_social::moderation::{self, BAN, MUTE, Moderator};
use paved_social::store::Store;
use serde_json::{Value, json};

/// Every test seal's franking key: the tests' randomness fills every byte with 9.
const FRANKING_KEY: &str = "0909090909090909090909090909090909090909090909090909090909090909";

fn conversation(a: &Writer, b: &Writer) -> String {
    let [x, y] = [e2e::player_key(a.account), e2e::player_key(b.account)];
    if x < y {
        format!("dm:{x}:{y}")
    } else {
        format!("dm:{y}:{x}")
    }
}

/// `text` sealed by `from` to `to` at `at`, the counter risen.
fn seal(from: &mut Writer, to: &Writer, (mine, theirs): (&KeyPair, &KeyPair), text: &str, at: u64) -> SealedEnvelope {
    from.counter += 1;
    let id = conversation(from, to);
    let versions = e2e::private_versions(&id, from.account, 1, 1).unwrap();
    let header = Header {
        conversation: id.clone(),
        sender: from.account,
        scope: Scope::Private { versions },
        at,
        counter: from.counter as u64,
        reply_to: None,
    };
    let key = e2e::conversation_key(&id, from.account, mine, &theirs.public()).unwrap();
    let sealed = e2e::seal(&key, &header, text, &mut |out: &mut [u8]| out.fill(9)).unwrap();
    let message = Message {
        conversation: id,
        sender: from.account,
        epoch: 0,
        sender_version: 1,
        reader_version: 1,
        at,
        counter: from.counter,
        sealed: sealed_hash(&sealed.nonce, &sealed.ciphertext),
        commitment: U256::from_be_bytes(&sealed.commitment),
    };
    let signature = from.sign(message.message_hash(chain_id(), from.account));
    SealedEnvelope {
        message,
        reply_to: None,
        nonce: STANDARD.encode(sealed.nonce),
        ciphertext: STANDARD.encode(&sealed.ciphertext),
        signature,
    }
}

fn report(server: &Server, by: &Writer, conversation: &str, message: &str, revealed: Value) -> (u16, String) {
    let body = json!({ "conversation": conversation, "message": message, "reason": "scam", "revealed": revealed });
    server.send("POST", "/v1/reports", Some(&by.token), &body.to_string())
}

fn shown(id: &str, text: &str) -> Value {
    json!({ "id": id, "text": text, "franking_key": FRANKING_KEY })
}

fn page(server: &Server, me: &Writer, path: &str) -> ConversationPage {
    let (status, body) = server.request("GET", path, Some(&me.token));
    assert_eq!(status, 200, "{body}");
    serde_json::from_str(&body).unwrap()
}

#[test]
fn a_sealed_report_enters_the_queue_with_its_proofs_only_and_shows_exactly_what_it_revealed() {
    let file = TempFile::new("moderation-sealed");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));
    let mut ids = Vec::new();
    for n in 1..=7 {
        let at = START + 2 * n;
        server.at(at);
        let envelope = seal(&mut alice, &bob, (&ka, &kb), &format!("message {n}"), at);
        let body = serde_json::to_string(&SealedPost { envelope }).unwrap();
        let (status, body) = server.send(
            "POST",
            &format!("/v1/conversations/{}", conversation(&alice, &bob)),
            Some(&alice.token),
            &body,
        );
        assert_eq!(status, 200, "{body}");
        ids.push(
            serde_json::from_str::<Value>(&body).unwrap()["id"]
                .as_str()
                .unwrap()
                .to_owned(),
        );
    }
    let dm = conversation(&alice, &bob);
    let path = format!("/v1/conversations/{dm}");
    let rows = page(&server, &bob, &path).messages;
    assert!(rows.iter().all(|r| r.may_report), "bob may report alice's messages");
    assert!(
        page(&server, &alice, &path).messages.iter().all(|r| !r.may_report),
        "not one's own"
    );

    // The reported message (the 7th) and the 5 before it.
    let window = |change: &dyn Fn(usize, &mut Value)| {
        let mut shown: Vec<Value> = (1..=6).map(|n| shown(&ids[n], &format!("message {}", n + 1))).collect();
        for (n, value) in shown.iter_mut().enumerate() {
            change(n, value);
        }
        Value::Array(shown)
    };
    let forged = |revealed: Value| refused(report(&server, &bob, &dm, &ids[6], revealed));
    let invalid = (400, ErrorCode::Invalid);
    assert_eq!(
        forged(window(&|n, v| if n == 2 {
            v["text"] = "I never wrote this".into()
        })),
        invalid,
        "another text"
    );
    let other_key = "0a".repeat(32);
    assert_eq!(
        forged(window(&|n, v| if n == 5 {
            v["franking_key"] = other_key.clone().into()
        })),
        invalid,
        "another key"
    );
    assert_eq!(
        forged(window(&|n, v| if n == 0 {
            v["franking_key"] = "09".into()
        })),
        invalid,
        "not a key"
    );
    assert_eq!(
        forged(window(&|n, v| if n == 0 {
            *v = shown(&ids[0], "message 1")
        })),
        invalid,
        "outside the window"
    );
    assert_eq!(
        forged(window(&|n, v| if n == 0 {
            *v = shown(&ids[6], "message 7")
        })),
        invalid,
        "twice"
    );
    assert_eq!(
        forged(json!([shown(&ids[5], "message 6")])),
        invalid,
        "the reported message is not revealed"
    );
    assert_eq!(
        forged(json!([shown(&ids[6], "message 7"), { "id": ids[5] }])),
        invalid,
        "no key"
    );
    let store = Store::open(&file.0).unwrap();
    assert_eq!(
        moderation::reports(&store, true).unwrap(),
        Vec::<Value>::new(),
        "nothing forged entered"
    );

    // The other refusals, in game-core's order.
    assert_eq!(
        refused(report(&server, &alice, &dm, &ids[6], json!([]))),
        (422, ErrorCode::SelfTarget)
    );
    assert_eq!(
        refused(report(&server, &bob, &dm, "999", json!([]))),
        (404, ErrorCode::NotFound)
    );
    let carol = Writer::keyed(Felt::from(0xca201u32), Felt::from(77u32));
    let carol = Writer {
        token: server.session(carol.account, carol.key),
        ..carol
    };
    assert_eq!(
        refused(report(&server, &carol, &dm, &ids[6], window(&|_, _| {}))),
        (404, ErrorCode::NotFound),
        "not hers"
    );

    // Proved: the queue holds the revealed texts, and the moderator reads those and no other.
    let (status, body) = report(&server, &bob, &dm, &ids[6], window(&|_, _| {}));
    assert_eq!(status, 204, "{body}");
    assert_eq!(
        refused(report(&server, &bob, &dm, &ids[6], window(&|_, _| {}))),
        (422, ErrorCode::ReportedAlready)
    );
    let queue = moderation::reports(&store, false).unwrap();
    assert_eq!(queue.len(), 1);
    assert_eq!(
        (&queue[0]["conversation"], &queue[0]["message"], &queue[0]["reason"]),
        (&json!(dm), &json!(ids[6]), &json!("scam"))
    );
    let id = queue[0]["id"].as_i64().unwrap();
    let view = moderation::report(&store, id).unwrap().unwrap();
    let texts: Vec<&str> = view["revealed"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(
        texts,
        [
            "message 2",
            "message 3",
            "message 4",
            "message 5",
            "message 6",
            "message 7"
        ]
    );
    let text = view.to_string();
    assert!(
        !text.contains("message 1\"") && !text.contains(FRANKING_KEY),
        "no other message, no key: {text}"
    );
    assert_eq!(
        view["revealed"][0]["author"],
        json!(paved_social::store::hex(alice.account))
    );

    // A smaller reveal (the reported message alone) is a proof too.
    let (status, body) = report(&server, &bob, &dm, &ids[5], json!([shown(&ids[5], "message 6")]));
    assert_eq!(status, 204, "{body}");

    // The moderator deletes the reported message: its readers see "Message deleted", and the report keeps its text.
    let ops = Moderator::new(&store, "ops", now(&server)).unwrap();
    let message = ids[6].parse().unwrap();
    assert_eq!(
        ops.delete(&dm, message, Some(id)).unwrap().unwrap(),
        json!({ "deleted": format!("{dm}#{message}") })
    );
    assert!(ops.delete(&dm, message, None).unwrap().is_err(), "deleted already");
    let last = page(&server, &bob, &path).messages.pop().unwrap();
    assert_eq!((last.body, last.may_report), (None, false));
    assert_eq!(
        refused(report(&server, &bob, &dm, &ids[6], json!([]))),
        (422, ErrorCode::Deleted)
    );
    assert_eq!(
        moderation::report(&store, id).unwrap().unwrap()["revealed"][5]["text"],
        "message 7"
    );
    assert_eq!(
        ops.handle(id, Some("scam confirmed")).unwrap().unwrap(),
        json!({ "handled": id })
    );
    assert!(ops.handle(id, None).unwrap().is_err(), "handled already");
    assert_eq!(
        moderation::reports(&store, false).unwrap().len(),
        1,
        "the other report is still open"
    );
}

#[test]
fn a_world_report_shows_the_original_signed_text_and_the_messages_around_it() {
    let file = TempFile::new("moderation-world");
    let server = Server::with_words(&file, Arc::new(AtomicU64::new(START)), vec!["scam".into()]);
    let (mut alice, mut bob) = (Writer::new(&server, 0, 5), Writer::new(&server, 1, 5));
    for n in 0..4 {
        server.at(START + 10 * n);
        alice.write(&server, &format!("hello {n}"), 0);
    }
    server.at(START + 40);
    let reported = bob.write(&server, "a scam link", 0);
    server.at(START + 50);
    alice.write(&server, "after", 0);
    let body = json!({ "conversation": "world", "message": reported.id, "reason": "scam" });
    assert_eq!(
        server
            .send("POST", "/v1/reports", Some(&alice.token), &body.to_string())
            .0,
        204
    );
    let revealing =
        json!({ "conversation": "world", "message": reported.id, "reason": "scam", "revealed": [shown("1", "x")] });
    assert_eq!(
        refused(server.send("POST", "/v1/reports", Some(&alice.token), &revealing.to_string())).1,
        ErrorCode::Invalid
    );

    let store = Store::open(&file.0).unwrap();
    let id = moderation::reports(&store, false).unwrap()[0]["id"].as_i64().unwrap();
    let view = moderation::report(&store, id).unwrap().unwrap();
    let message = &view["reported"];
    assert_eq!(
        (&message["original"], &message["text"]),
        (&json!("a scam link"), &json!("a ••• link"))
    );
    assert_eq!(
        message["text_hash"],
        json!(paved_social::store::hex(paved_protocol::string_hash("a scam link")))
    );
    assert!(message["signature"]["r"].is_string() && message["signature"]["s"].is_string());
    let around: Vec<&str> = view["around"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(around, ["hello 0", "hello 1", "hello 2", "hello 3", "after"]);

    // Deleted by a moderator: served deleted, its original, filtered text and signature kept for the open report.
    let ops = Moderator::new(&store, "ops", now(&server)).unwrap();
    let message: i64 = reported.id.parse().unwrap();
    assert!(ops.delete("world", message, Some(id)).unwrap().is_ok());
    let world = page(&server, &alice, "/v1/conversations/world");
    let row = world.messages.iter().find(|r| r.id == reported.id).unwrap();
    assert_eq!(row.body, None);
    let kept = &moderation::report(&store, id).unwrap().unwrap()["reported"];
    assert_eq!(
        (&kept["original"], &kept["text"]),
        (&json!("a scam link"), &json!("a ••• link"))
    );
    assert!(kept["deleted_at"].is_u64() && kept["signature"]["r"].is_string());
}

#[test]
fn a_mute_refuses_world_writes_until_its_end_and_a_ban_ends_the_sessions_and_refuses_logins() {
    let file = TempFile::new("moderation-sanctions");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, bob) = (Writer::new(&server, 0, 5), Writer::new(&server, 1, 5));
    let store = Store::open(&file.0).unwrap();
    let ops = Moderator::new(&store, "ops", START).unwrap();
    let end = START + 3_600;
    assert!(
        ops.sanction(alice.account, MUTE, None, None).unwrap().is_err(),
        "a mute has an end"
    );
    assert!(
        ops.sanction(alice.account, MUTE, Some(START), None).unwrap().is_err(),
        "an end ahead"
    );
    let muted = ops
        .sanction(alice.account, MUTE, Some(end), Some("spam"))
        .unwrap()
        .unwrap();
    assert_eq!(muted["until"], json!(end));

    // Visible with its end: on the World's page, and in the refusal.
    let world = page(&server, &alice, "/v1/conversations/world");
    assert_eq!((world.write_refusal, world.next_send_at), (Some(ErrorCode::Muted), end));
    let post = alice.post("hello", 0, START);
    let (status, body) = alice.send(&server, &post);
    let error: SocialError = serde_json::from_str(&body).unwrap();
    assert_eq!((status, error.code, error.retry_at), (403, ErrorCode::Muted, Some(end)));
    assert_eq!(
        page(&server, &bob, "/v1/conversations/world").write_refusal,
        None,
        "bob writes"
    );
    // It ends by itself.
    server.at(end);
    assert_eq!(page(&server, &alice, "/v1/conversations/world").write_refusal, None);
    alice.write(&server, "back", 0);

    // A ban with an end: the sessions end, a login is refused with the end, until it is lifted.
    let ops = Moderator::new(&store, "ops", end).unwrap();
    let ban = ops.sanction(bob.account, BAN, Some(end + 600), None).unwrap().unwrap();
    assert_eq!(ban["sessions_ended"], json!(1));
    assert_eq!(
        refused(server.request("GET", "/v1/me/follows", Some(&bob.token))),
        (401, ErrorCode::Unauthenticated)
    );
    let login = |server: &Server| {
        server
            .runtime
            .block_on(server.social.start_session(bob.account, bob.key))
    };
    let error = login(&server).unwrap_err().0;
    assert_eq!((error.code, error.retry_at), (ErrorCode::Banned, Some(end + 600)));
    assert!(ops.lift(bob.account, BAN, Some("appeal")).unwrap().is_ok());
    assert!(ops.lift(bob.account, BAN, None).unwrap().is_err(), "none in force");
    assert!(login(&server).is_ok());
    // With no end.
    assert!(ops.sanction(bob.account, BAN, None, None).unwrap().is_ok());
    server.at(end + 86_400 * 365);
    let error = login(&server).unwrap_err().0;
    assert_eq!((error.code, error.retry_at), (ErrorCode::Banned, None));

    // Every action is logged with its moderator; the log refuses an edit.
    let actions: Vec<String> = moderation::log(&store, 50)
        .unwrap()
        .iter()
        .map(|e| format!("{} {}", e["moderator"].as_str().unwrap(), e["action"].as_str().unwrap()))
        .collect();
    assert_eq!(actions, ["ops mute", "ops ban", "ops unban", "ops ban"]);
    for edit in [
        "UPDATE moderation_log SET moderator = 'x'",
        "DELETE FROM moderation_log",
    ] {
        let refused = store.write(|db| Ok(db.execute(edit, [])?));
        assert!(refused.unwrap_err().to_string().contains("never edited"), "{edit}");
    }
}

#[test]
fn the_word_list_is_the_databases_seeded_once_and_managed_by_the_moderators() {
    let file = TempFile::new("moderation-words");
    let clock = Arc::new(AtomicU64::new(START));
    let server = Server::with_words(&file, clock.clone(), vec!["scam".into(), "spam".into()]);
    let words =
        |server: &Server| serde_json::from_str::<WordList>(&server.request("GET", "/v1/words", None).1).unwrap();
    let seeded = words(&server);
    assert_eq!(seeded.words, ["scam", "spam"]);

    let store = Store::open(&file.0).unwrap();
    let ops = Moderator::new(&store, "ops", START).unwrap();
    assert!(Moderator::new(&store, " ", START).is_err(), "a moderator is named");
    assert!(ops.add_word("scam").unwrap().is_err(), "listed already");
    assert!(ops.add_word("").unwrap().is_err());
    assert!(ops.add_word("phish").unwrap().is_ok());
    assert!(ops.remove_word("spam").unwrap().is_ok());
    assert!(ops.remove_word("spam").unwrap().is_err(), "not listed");
    let managed = words(&server);
    assert_eq!(managed.words, ["scam", "phish"]);
    assert_ne!(managed.version, seeded.version);
    let mut alice = Writer::new(&server, 0, 5);
    let row = alice.write(&server, "no phish here, no spam", 0);
    let Some(ChatBody::Text { text, .. }) = row.body else {
        panic!("a text")
    };
    assert_eq!(text, "no ••• here, no spam");
    drop(server);

    // A restart with the file's list keeps the moderators' list, even once emptied.
    let again = Server::with_words(&file, clock.clone(), vec!["scam".into(), "spam".into()]);
    assert_eq!(words(&again).words, ["scam", "phish"]);
    assert!(ops.remove_word("scam").unwrap().is_ok() && ops.remove_word("phish").unwrap().is_ok());
    drop(again);
    let emptied = Server::with_words(&file, clock, vec!["scam".into()]);
    assert_eq!((words(&emptied).version, words(&emptied).words.len()), (0, 0));
}
