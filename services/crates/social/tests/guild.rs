//! A guild's epochs (#1234 part 4a1): published by members, each checked against the indexer's members at the epoch's
//! block; each refusal has its code; after a kick an epoch still wrapping the kicked member, or made before the kick, is
//! refused.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use common::{START, Server, TempFile, Writer, chain_id, refused};
use paved_protocol::e2e::{KeyPair, SymmetricKey};
use paved_protocol::epoch;
use paved_protocol::wire::chat::{EpochRecord, Wrap};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Epoch, Felt, TypedMessage, U256};
use paved_social::levels::GuildFacts;

const GUILD: u64 = 7;

/// The indexer's guild: `members` at the head `head`, its last membership change at `changed` (block, time).
fn guild(server: &Server, members: &[&Writer], head: u64, changed: (u64, u64)) {
    let mut members: Vec<_> = members.iter().map(|w| w.account).collect();
    members.sort();
    let facts = GuildFacts { head, members, changed };
    server.indexer.5.lock().unwrap().insert(GUILD, facts);
}

/// `creator`'s epoch `number` at `block`, its key wrapped for each of `members` (their key pairs).
fn make(
    creator: &Writer,
    number: u64,
    block: u128,
    members: &[(&Writer, &KeyPair)],
    at: u64,
) -> (EpochRecord, SymmetricKey) {
    let mut random = |out: &mut [u8]| out.fill(number as u8 + 3);
    let key = epoch::new_key(&mut random);
    let mut members = members.to_vec();
    members.sort_by_key(|(w, _)| w.account);
    let wraps: Vec<_> = members
        .iter()
        .map(|(w, k)| epoch::wrap(&key, GUILD.into(), number, w.account, &k.public(), &mut random).unwrap())
        .collect();
    let epoch = Epoch {
        guild: GUILD.into(),
        number: number.into(),
        block,
        members: epoch::members_hash(&wraps),
        wraps: epoch::wraps_hash(&wraps),
        key_commitment: U256::from_be_bytes(&epoch::key_commitment(&key, GUILD.into(), number).unwrap()),
        creator: creator.account,
        at,
    };
    let signature = creator.sign(epoch.message_hash(chain_id(), creator.account));
    let wraps = wraps
        .iter()
        .map(|w| Wrap {
            member: format!("{:#x}", w.member),
            key_version: w.version.into(),
            enc: STANDARD.encode(w.enc),
            ciphertext: STANDARD.encode(&w.ciphertext),
        })
        .collect();
    (
        EpochRecord {
            epoch,
            wraps,
            signature,
        },
        key,
    )
}

fn publish_epoch(server: &Server, creator: &Writer, record: &EpochRecord) -> (u16, String) {
    let body = serde_json::to_string(record).unwrap();
    server.send(
        "POST",
        &format!("/v1/guilds/{GUILD}/epochs"),
        Some(&creator.token),
        &body,
    )
}

fn carol(server: &Server) -> Writer {
    let mut carol = Writer::keyed(Felt::from(0xca201u32), Felt::from(0x5eed_u32));
    carol.token = server.session(carol.account, carol.key);
    carol
}

#[test]
fn members_publish_the_guilds_epochs_checked_against_the_indexer() {
    let file = TempFile::new("epochs");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob, carol) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1), carol(&server));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    guild(&server, &[&alice, &bob], 100, (90, START - 100));
    let first = make(&alice, 1, 95, &[(&alice, &ka), (&bob, &kb)], START).0;
    let mut wrong = first.clone();
    wrong.wraps.pop();
    assert_eq!(
        refused(publish_epoch(&server, &alice, &wrong)).1,
        ErrorCode::Invalid,
        "a wrap missing"
    );
    let mut forged = first.clone();
    forged.signature = bob.sign(Felt::ONE);
    assert_eq!(
        refused(publish_epoch(&server, &alice, &forged)).1,
        ErrorCode::BadSignature
    );
    let late = make(&alice, 1, 95, &[(&alice, &ka), (&bob, &kb)], START + 301).0;
    assert_eq!(
        refused(publish_epoch(&server, &alice, &late)).1,
        ErrorCode::Invalid,
        "outside 5 minutes"
    );
    let behind = make(&alice, 1, 101, &[(&alice, &ka), (&bob, &kb)], START).0;
    assert_eq!(
        refused(publish_epoch(&server, &alice, &behind)),
        (409, ErrorCode::ChainBehind)
    );
    let early = make(&alice, 1, 89, &[(&alice, &ka), (&bob, &kb)], START).0;
    assert_eq!(
        refused(publish_epoch(&server, &alice, &early)),
        (409, ErrorCode::EpochStale)
    );
    let theirs = make(&carol, 1, 95, &[(&alice, &ka), (&bob, &kb)], START).0;
    assert_eq!(
        refused(publish_epoch(&server, &carol, &theirs)).1,
        ErrorCode::NotInGuild
    );
    assert_eq!(publish_epoch(&server, &alice, &first).0, 204);
    let second = make(&bob, 1, 96, &[(&alice, &ka), (&bob, &kb)], START).0;
    assert_eq!(
        refused(publish_epoch(&server, &bob, &second)),
        (409, ErrorCode::EpochTaken)
    );
    let third = make(&bob, 3, 96, &[(&alice, &ka), (&bob, &kb)], START).0;
    assert_eq!(
        refused(publish_epoch(&server, &bob, &third)).1,
        ErrorCode::Invalid,
        "a number skipped"
    );

    let path = "/v1/guilds/0/epochs";
    assert_eq!(
        refused(server.send("POST", path, Some(&bob.token), "{}")).1,
        ErrorCode::NotFound
    );
}

#[test]
fn after_a_kick_the_next_epoch_wraps_the_members_left() {
    let file = TempFile::new("kick");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob, carol) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1), carol(&server));
    let pairs = ["alice", "bob", "carol"].map(|l| KeyPair::labelled(l, 1).unwrap());
    let [ka, kb, kc] = &pairs;
    guild(&server, &[&alice, &bob, &carol], 100, (90, START - 100));
    let first = make(&alice, 1, 100, &[(&alice, ka), (&bob, kb), (&carol, kc)], START).0;
    assert_eq!(publish_epoch(&server, &alice, &first).0, 204);

    // Carol kicks Bob at block 110.
    guild(&server, &[&alice, &carol], 110, (110, START + 10));
    server.at(START + 20);
    let still_bob = make(&carol, 2, 110, &[(&alice, ka), (&bob, kb), (&carol, kc)], START + 20).0;
    assert_eq!(
        refused(publish_epoch(&server, &carol, &still_bob)).1,
        ErrorCode::Invalid,
        "still wraps for Bob"
    );
    let before = make(&carol, 2, 105, &[(&alice, ka), (&carol, kc)], START + 20).0;
    assert_eq!(
        refused(publish_epoch(&server, &carol, &before)).1,
        ErrorCode::EpochStale,
        "before the kick"
    );
    let second = make(&carol, 2, 110, &[(&alice, ka), (&carol, kc)], START + 20).0;
    assert_eq!(publish_epoch(&server, &carol, &second).0, 204);
}
