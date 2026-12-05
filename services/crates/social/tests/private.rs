//! The key directory and the private conversations (#1234 parts 1 to 3): a binding is taken when its version rises; two clients
//! (the `protocol` crate) exchange sealed messages, none kept in clear; each refusal has its code; a stranger's first
//! message waits as a request and a declined one refuses the next; friends talk directly; a year's retention.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use common::{START, Server, TempFile, Writer, chain_id, refused};
use paved_protocol::e2e::{self, Header, KeyPair, Scope, Sealed};
use paved_protocol::franking::sealed_hash;
use paved_protocol::wire::chat::{
    ChatBody, ChatRow, ConversationPage, KeyBinding, KeyBindings, PrivateStanding, SealedEnvelope, SealedPost,
};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, Message, MessagingKey, TypedMessage, U256};

fn now(server: &Server) -> u64 {
    server.clock.load(Ordering::SeqCst)
}

fn binding(writer: &Writer, key: &KeyPair, time: u64) -> String {
    let binding = MessagingKey {
        account: writer.account,
        public_key: U256::from_be_bytes(&key.public().bytes),
        key_version: key.public().version.into(),
        time,
    };
    let signature = writer.sign(binding.message_hash(chain_id(), writer.account));
    let accepted_at = None;
    serde_json::to_string(&KeyBinding {
        binding,
        signature,
        accepted_at,
    })
    .unwrap()
}

fn publish(server: &Server, writer: &Writer, key: &KeyPair) -> u16 {
    server
        .send(
            "POST",
            "/v1/keys",
            Some(&writer.token),
            &binding(writer, key, now(server)),
        )
        .0
}

fn conversation(a: &Writer, b: &Writer) -> String {
    let [x, y] = [e2e::player_key(a.account), e2e::player_key(b.account)];
    if x < y {
        format!("dm:{x}:{y}")
    } else {
        format!("dm:{y}:{x}")
    }
}

/// What a client sends: `text` sealed by `from` to `to` (their keys `mine` and `theirs`) at `at`, the counter risen.
fn seal(from: &mut Writer, to: &Writer, (mine, theirs): (&KeyPair, &KeyPair), text: &str, at: u64) -> SealedEnvelope {
    from.counter += 1;
    let id = conversation(from, to);
    let header = header(
        &id,
        from.account,
        mine.public().version,
        theirs.public().version,
        at,
        from.counter,
    );
    let key = e2e::conversation_key(&id, from.account, mine, &theirs.public()).unwrap();
    let sealed = e2e::seal(&key, &header, text, &mut |out: &mut [u8]| out.fill(9)).unwrap();
    let message = Message {
        conversation: id,
        sender: from.account,
        epoch: 0,
        sender_version: mine.public().version.into(),
        reader_version: theirs.public().version.into(),
        at,
        counter: from.counter,
        sealed: sealed_hash(&sealed.nonce, &sealed.ciphertext),
        commitment: U256::from_be_bytes(&sealed.commitment),
    };
    let signature = from.sign(message.message_hash(chain_id(), from.account));
    let (nonce, ciphertext) = (STANDARD.encode(sealed.nonce), STANDARD.encode(&sealed.ciphertext));
    SealedEnvelope {
        message,
        reply_to: None,
        nonce,
        ciphertext,
        signature,
    }
}

fn header(id: &str, sender: Felt, mine: u64, theirs: u64, at: u64, counter: u128) -> Header {
    let versions = e2e::private_versions(id, sender, mine, theirs).unwrap();
    let counter = counter as u64;
    Header {
        conversation: id.into(),
        sender,
        scope: Scope::Private { versions },
        at,
        counter,
        reply_to: None,
    }
}

fn send(server: &Server, from: &Writer, envelope: SealedEnvelope) -> (u16, String) {
    let path = format!("/v1/conversations/{}", envelope.message.conversation);
    let body = serde_json::to_string(&SealedPost { envelope }).unwrap();
    server.send("POST", &path, Some(&from.token), &body)
}

fn page(server: &Server, me: &Writer, other: &Writer) -> ConversationPage {
    let path = format!("/v1/conversations/{}", conversation(me, other));
    let (status, body) = server.request("GET", &path, Some(&me.token));
    assert_eq!(status, 200, "{body}");
    serde_json::from_str(&body).unwrap()
}

fn answer(server: &Server, me: &Writer, other: &Writer, accept: bool) -> (u16, String) {
    let path = format!("/v1/conversations/{}/answer", conversation(me, other));
    server.send("POST", &path, Some(&me.token), &format!(r#"{{"accept":{accept}}}"#))
}

#[test]
fn the_directory_takes_a_rising_version_or_the_same_key_signed_again() {
    let file = TempFile::new("keys");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let (v1, other_v1, v2) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("x", 1).unwrap(),
        KeyPair::labelled("alice", 2).unwrap(),
    );
    assert_eq!(publish(&server, &alice, &v1), 204);
    server.at(START + 5);
    assert_eq!(publish(&server, &alice, &v1), 204, "the same key signed again");
    let post = |w: &Writer, body: &str| refused(server.send("POST", "/v1/keys", Some(&w.token), body));
    assert_eq!(
        post(&alice, &binding(&alice, &other_v1, START)),
        (400, ErrorCode::Invalid),
        "another key, same version"
    );
    assert_eq!(
        post(&alice, &binding(&alice, &v2, START + 400)),
        (400, ErrorCode::Invalid),
        "outside 5 minutes"
    );
    assert_eq!(
        post(&bob, &binding(&alice, &v2, START)),
        (400, ErrorCode::Invalid),
        "another account's"
    );
    let mut forged: KeyBinding = serde_json::from_str(&binding(&bob, &v2, START)).unwrap();
    forged.signature = alice.sign(forged.binding.message_hash(chain_id(), bob.account));
    assert_eq!(
        post(&bob, &serde_json::to_string(&forged).unwrap()).1,
        ErrorCode::BadSignature
    );
    server.at(START + 10);
    assert_eq!(publish(&server, &alice, &v2), 204);
    assert_eq!(publish(&server, &alice, &v1), 400, "a version never goes back");

    let (status, body) = server.request("GET", &format!("/v1/keys/{:#x}", alice.account), None);
    let read: KeyBindings = serde_json::from_str(&body).unwrap();
    assert_eq!((status, read.address), (200, format!("0x{:064x}", alice.account)));
    let versions: Vec<_> = read
        .bindings
        .iter()
        .map(|b| (b.binding.key_version, b.binding.time, b.accepted_at))
        .collect();
    let resigned = (1, START + 5, Some(START + 5));
    assert_eq!(
        versions,
        [resigned, (2, START + 10, Some(START + 10))],
        "a re-signing is taken anew"
    );
    let (_, body) = server.request("GET", &format!("/v1/keys/{:#x}", bob.account), None);
    assert!(serde_json::from_str::<KeyBindings>(&body).unwrap().bindings.is_empty());
}

#[test]
fn two_clients_talk_in_private_a_strangers_message_waits_as_a_request_and_no_text_is_kept() {
    let file = TempFile::new("private");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    assert_eq!(publish(&server, &alice, &ka), 204);
    let first = seal(&mut alice, &bob, (&ka, &kb), "hello bob", START);
    assert_eq!(refused(send(&server, &alice, first)).1, ErrorCode::NoKey);
    assert_eq!(publish(&server, &bob, &kb), 204);
    let first = seal(&mut alice, &bob, (&ka, &kb), "hello bob", START);
    let (status, body) = send(&server, &alice, first.clone());
    assert_eq!(status, 200, "{body}");
    let row: ChatRow = serde_json::from_str(&body).unwrap();

    let theirs = page(&server, &bob, &alice);
    assert_eq!(
        (theirs.standing, theirs.awaits_reply),
        (Some(PrivateStanding::Request), false)
    );
    assert_eq!(theirs.messages, [row]);
    let Some(ChatBody::Sealed { envelope }) = &theirs.messages[0].body else {
        panic!("sealed")
    };
    let m = &envelope.message;
    let key = e2e::conversation_key(&m.conversation, bob.account, &kb, &ka.public()).unwrap();
    let sealed = Sealed {
        nonce: STANDARD.decode(&envelope.nonce).unwrap().try_into().unwrap(),
        ciphertext: STANDARD.decode(&envelope.ciphertext).unwrap(),
        commitment: m.commitment.to_be_bytes(),
    };
    let header = header(&m.conversation, m.sender, 1, 1, m.at, m.counter);
    assert_eq!(
        e2e::open(&key, &header, &sealed).unwrap().text,
        "hello bob",
        "bob opens it"
    );
    let mine = page(&server, &alice, &bob);
    assert_eq!(
        (mine.standing, mine.awaits_reply, mine.next_send_at),
        (Some(PrivateStanding::Open), true, START + 2)
    );

    // The refusals, each with its code.
    let mut refusal = |change: &dyn Fn(&mut SealedEnvelope), at: u64| {
        let mut envelope = seal(&mut alice, &bob, (&ka, &kb), "again", at);
        change(&mut envelope);
        refused(send(&server, &alice, envelope))
    };
    assert_eq!(refusal(&|_| {}, START), (429, ErrorCode::TooFast));
    server.at(START + 2);
    assert_eq!(
        refusal(&|e| e.ciphertext = STANDARD.encode([0; 1039]), START + 2).1,
        ErrorCode::Invalid,
        "a size"
    );
    assert_eq!(
        refusal(&|_| {}, START + 2 - 301).1,
        ErrorCode::Invalid,
        "a time outside the window"
    );
    assert_eq!(
        refusal(&|e| e.signature = bob.sign(Felt::ONE), START + 2).1,
        ErrorCode::BadSignature
    );
    assert_eq!(
        refused(send(&server, &alice, first.clone())).1,
        ErrorCode::Invalid,
        "a stale counter"
    );

    assert_eq!(answer(&server, &alice, &bob, false).0, 422, "not a request for alice");
    assert_eq!(answer(&server, &bob, &alice, false).0, 204);
    assert_eq!(page(&server, &bob, &alice).standing, Some(PrivateStanding::Declined));
    let next = seal(&mut alice, &bob, (&ka, &kb), "please", START + 2);
    assert_eq!(refused(send(&server, &alice, next)), (422, ErrorCode::Declined));
    let reply = seal(&mut bob, &alice, (&kb, &ka), "fine", START + 2);
    assert_eq!(send(&server, &bob, reply).0, 200, "writing clears the decline");
    assert_eq!(page(&server, &bob, &alice).standing, Some(PrivateStanding::Open));
    let next = seal(&mut alice, &bob, (&ka, &kb), "thanks", START + 2);
    assert_eq!(send(&server, &alice, next).0, 200);

    // The order of the checks: the interval answers before the counter, the signature before both.
    let replay = |envelope: &SealedEnvelope| refused(send(&server, &alice, envelope.clone()));
    assert_eq!(
        replay(&first),
        (429, ErrorCode::TooFast),
        "a replay within the interval"
    );
    server.at(START + 4);
    let mut forged = first.clone();
    forged.signature = bob.sign(Felt::ONE);
    assert_eq!(
        replay(&forged).1,
        ErrorCode::BadSignature,
        "a stale counter badly signed"
    );
    assert_eq!(replay(&first).1, ErrorCode::Invalid, "a stale counter");

    let mut kept = Vec::new();
    for suffix in ["", "-wal"] {
        kept.extend(std::fs::read(format!("{}{suffix}", file.0.display())).unwrap_or_default());
    }
    for text in ["hello bob", "fine", "thanks"] {
        assert!(
            !kept.windows(text.len()).any(|w| w == text.as_bytes()),
            "{text} kept in clear"
        );
    }

    server.at(START + 365 * 86_400 + 2);
    bob.token = server.session(bob.account, bob.key);
    assert!(page(&server, &bob, &alice).messages.is_empty(), "kept a year");
}

#[test]
fn friends_talk_directly_and_a_block_refuses_either_way() {
    let file = TempFile::new("private-friends");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));
    let (a, b) = (format!("0x{:064x}", alice.account), format!("0x{:064x}", bob.account));
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let follow = "INSERT INTO follows (follower, followed, at, signature_r, signature_s) VALUES (?1, ?2, 0, '0x1', '0x1'), (?2, ?1, 0, '0x1', '0x1')";
    db.execute(follow, [&a, &b]).unwrap();
    assert_eq!(page(&server, &bob, &alice).standing, Some(PrivateStanding::Open));
    let message = seal(&mut alice, &bob, (&ka, &kb), "hi friend", START);
    assert_eq!(send(&server, &alice, message).0, 200);
    let theirs = page(&server, &bob, &alice);
    assert_eq!(
        (theirs.standing, theirs.messages.len()),
        (Some(PrivateStanding::Open), 1)
    );
    assert!(!page(&server, &alice, &bob).awaits_reply);
    assert_eq!(answer(&server, &bob, &alice, true).0, 422, "no request between friends");

    db.execute("INSERT INTO blocks VALUES (?1, ?2, 0)", [&b, &a]).unwrap();
    server.at(START + 2);
    let message = seal(&mut alice, &bob, (&ka, &kb), "hi?", START + 2);
    assert_eq!(refused(send(&server, &alice, message.clone())).1, ErrorCode::Blocked);
    let reply = seal(&mut bob, &alice, (&kb, &ka), "hi", START + 2);
    assert_eq!(refused(send(&server, &bob, reply)).1, ErrorCode::Blocking);
    let theirs = page(&server, &bob, &alice);
    assert_eq!(
        (theirs.write_refusal, theirs.messages.len()),
        (Some(ErrorCode::Blocking), 0)
    );
    let other = format!("/v1/conversations/dm:0x1:{}", e2e::player_key(bob.account));
    assert_eq!(
        refused(server.request("GET", &other, Some(&alice.token))).1,
        ErrorCode::NotFound
    );
    let body = serde_json::to_string(&SealedPost { envelope: message }).unwrap();
    let elsewhere = refused(server.send("POST", &other, Some(&alice.token), &body));
    assert_eq!(elsewhere.1, ErrorCode::NotFound, "not alice's conversation");
}

#[test]
fn a_request_pages_back_lapses_after_a_year_and_once_accepted_is_open() {
    let file = TempFile::new("private-requests");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));
    let mut sent = Vec::new();
    for i in 0..51 {
        server.at(START + 2 * i);
        let message = seal(&mut alice, &bob, (&ka, &kb), &format!("m{i}"), START + 2 * i);
        let (status, body) = send(&server, &alice, message);
        assert_eq!(status, 200, "{body}");
        sent.push(serde_json::from_str::<ChatRow>(&body).unwrap());
    }

    // Bob reads the request 50 at a time, oldest first, back to the first message.
    let theirs = page(&server, &bob, &alice);
    assert_eq!(theirs.standing, Some(PrivateStanding::Request));
    assert_eq!(theirs.messages, sent[1..]);
    assert_eq!(theirs.conversation.last.as_ref(), sent.last());
    let path = format!("/v1/conversations/{}?before={}", conversation(&bob, &alice), sent[1].id);
    let (status, body) = server.request("GET", &path, Some(&bob.token));
    assert_eq!(status, 200, "{body}");
    let older: ConversationPage = serde_json::from_str(&body).unwrap();
    assert_eq!((older.messages, older.before), (sent[..1].to_vec(), None));
    assert_eq!(theirs.before.as_deref(), Some(sent[1].id.as_str()));

    // Unanswered, the request lapses with its messages a year after the last.
    let later = START + 100 + 365 * 86_400;
    server.at(later);
    (alice.token, bob.token) = (
        server.session(alice.account, alice.key),
        server.session(bob.account, bob.key),
    );
    let theirs = page(&server, &bob, &alice);
    assert_eq!(
        (theirs.standing, theirs.messages.len()),
        (Some(PrivateStanding::None), 0)
    );
    assert_eq!(answer(&server, &bob, &alice, true).0, 422, "no request waits");

    let again = seal(&mut alice, &bob, (&ka, &kb), "still there?", later);
    assert_eq!(send(&server, &alice, again).0, 200);
    assert!(page(&server, &alice, &bob).awaits_reply);
    assert_eq!(answer(&server, &bob, &alice, true).0, 204);
    assert_eq!(page(&server, &bob, &alice).standing, Some(PrivateStanding::Open));
    assert!(!page(&server, &alice, &bob).awaits_reply, "bob accepted");
    assert_eq!(
        answer(&server, &bob, &alice, false).0,
        422,
        "accepted, no longer a request"
    );
}
