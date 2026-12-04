//! Writing in the World over HTTP (#1233 part 3): a signed message is kept filtered, with the text as signed; each
//! refusal has its code; a deletion does not lift the repeat refusal. Reading, deleting and reports are part 4: here a
//! deletion is written in the store as the service will write it.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile, chain_id, refused};
use paved_protocol::wire::chat::{ChatBody, ChatRow, WorldPost};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, Signature, TypedMessage, WorldMessage, string_hash, verify};
use serde_json::Value;
use starknet_curve::curve_params::{EC_ORDER, GENERATOR};
use starknet_types_core::curve::ProjectivePoint;
use starknet_types_core::felt::NonZeroFelt;

fn fixture(name: &str) -> Value {
    let path = format!("{}/../../fixtures/{name}.json", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// A player of the fixture's test keys, signed in, writing with their own counter.
struct Writer {
    account: Felt,
    key: Felt,
    private: Felt,
    token: String,
    counter: u128,
}

impl Writer {
    fn new(server: &Server, n: usize, level: u64) -> Writer {
        let key = &fixture("typed-data")["keys"][n];
        let felt = |name: &str| Felt::from_hex(key[name].as_str().unwrap()).unwrap();
        let (account, public) = (felt("address"), felt("publicKey"));
        server.indexer.0.lock().unwrap().insert(account, level);
        Writer {
            account,
            key: public,
            private: felt("privateKey"),
            token: server.session(account, public),
            counter: 0,
        }
    }

    /// Stark ECDSA, `s = k^-1 (hash + r * key) mod n`, with a nonce derived from the hash (the next one while `r` or
    /// `s^-1` is out of the range `protocol` takes).
    fn sign(&self, hash: Felt) -> Signature {
        let order = NonZeroFelt::from_felt_unchecked(EC_ORDER);
        let generator = ProjectivePoint::from_affine_unchecked(GENERATOR.x(), GENERATOR.y());
        let mut k = hash.mul_mod(&Felt::ONE, &order) + Felt::from(7u8);
        loop {
            let r = (&generator * k).to_affine().unwrap().x();
            let k_inv = k.mod_inverse(&order).unwrap();
            // Both terms are below n: their sum mod n, with no wrap at the field's prime.
            let (a, b) = (
                k_inv.mul_mod(&hash, &order),
                k_inv.mul_mod(&r.mul_mod(&self.private, &order), &order),
            );
            let s = if a >= EC_ORDER - b { a - (EC_ORDER - b) } else { a + b };
            let signature = Signature { r, s };
            if verify(self.key, hash, &signature) {
                return signature;
            }
            k += Felt::ONE;
        }
    }

    /// The signed message of `text`, answering `reply_to` (0 for none), at `at`, the counter risen.
    fn post(&mut self, text: &str, reply_to: u64, at: u64) -> WorldPost {
        self.counter += 1;
        let message = WorldMessage {
            conversation: "world".into(),
            sender: self.account,
            text_hash: string_hash(text),
            reply_to: reply_to.into(),
            at,
            counter: self.counter,
        };
        let signature = self.sign(message.message_hash(chain_id(), self.account));
        WorldPost {
            message,
            text: text.into(),
            signature,
        }
    }

    fn send(&self, server: &Server, post: &WorldPost) -> (u16, String) {
        server.send(
            "POST",
            "/v1/conversations/world",
            Some(&self.token),
            &serde_json::to_string(post).unwrap(),
        )
    }

    /// The refusal of `post`'s arguments, signed and sent.
    fn refused(&mut self, server: &Server, (text, reply_to, at): (&str, u64, u64)) -> (u16, ErrorCode) {
        let post = self.post(text, reply_to, at);
        refused(self.send(server, &post))
    }

    /// Writes `text` now; the row kept.
    fn write(&mut self, server: &Server, text: &str, reply_to: u64) -> ChatRow {
        let post = self.post(text, reply_to, server.clock.load(Ordering::SeqCst));
        let (status, body) = self.send(server, &post);
        assert_eq!(status, 200, "{body}");
        serde_json::from_str(&body).unwrap()
    }
}

fn text(row: &ChatRow) -> Option<(&str, Option<&str>)> {
    match &row.body {
        Some(ChatBody::Text { text, reply_to }) => Some((text, reply_to.as_deref())),
        _ => None,
    }
}

#[test]
fn a_signed_message_is_kept_filtered_with_the_text_as_signed() {
    let file = TempFile::new("world-kept");
    let words = vec!["darn".to_string(), "heck".to_string()];
    let server = Server::with_words(&file, Arc::new(AtomicU64::new(START)), words);
    let mut alice = Writer::new(&server, 0, 2);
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
}

#[test]
fn each_refusal_has_its_code() {
    let file = TempFile::new("world-refusals");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut carol) = (Writer::new(&server, 0, 2), Writer::new(&server, 1, 1));
    let code = |w: &Writer, post: &WorldPost| refused(w.send(&server, post));

    assert_eq!(carol.refused(&server, ("hi", 0, START)), (422, ErrorCode::LevelLow));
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
    delete(&server, &first.id);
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

/// Deletes message `id` in the store as the author's deletion will (part 4): its texts and signature go, its
/// `repeat_key` stays.
fn delete(server: &Server, id: &str) {
    let id: i64 = id.parse().unwrap();
    let deleted = server.social.db(move |store| {
        store.write(|db| {
            db.execute(
                "UPDATE messages SET text = NULL, original = NULL, signature_r = NULL, signature_s = NULL, \
                 deleted_at = ?2 WHERE id = ?1",
                rusqlite::params![id, START as i64],
            )?;
            Ok(())
        })
    });
    server.runtime.block_on(deleted).unwrap();
}

#[test]
fn deleting_ones_last_message_does_not_lift_the_repeat_refusal() {
    let file = TempFile::new("world-repeat");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut alice = Writer::new(&server, 0, 2);
    let row = alice.write(&server, "same text", 0);
    delete(&server, &row.id);
    server.at(START + 5);
    assert_eq!(
        alice.refused(&server, ("Same  TEXT", 0, START + 5)),
        (422, ErrorCode::Repeat)
    );
    assert_eq!(originals(&server), [None], "the text itself is gone");
}
