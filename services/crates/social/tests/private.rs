//! The key directory (#1234 part 1): a binding is taken when its version rises, or for the same key signed again; anyone
//! reads every version.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile, Writer, chain_id, refused};
use paved_protocol::e2e::KeyPair;
use paved_protocol::wire::chat::{KeyBinding, KeyBindings};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{MessagingKey, TypedMessage, U256};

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
