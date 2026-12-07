//! A guild's epochs (#1234 part 4a): published, read (in pages, or the current one) and requested by members, each
//! checked against the indexer's members at the epoch's block and the directory's key versions; a member opens their wrap
//! of an epoch the service served; each refusal has its code; after a kick an epoch still wrapping the kicked member, or
//! made before the kick, is refused, and after a key rotation one wrapping the old version; the next epoch falls due at
//! each trigger of `messaging-encryption.md` 6.2.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use common::{START, Server, TempFile, Writer, chain_id, publish, refused};
use paved_protocol::e2e::{KeyPair, SymmetricKey};
use paved_protocol::epoch;
use paved_protocol::wire::chat::{EpochRecord, Wrap};
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_protocol::{Epoch, Felt, TypedMessage, U256};
use paved_social::levels::GuildFacts;

const GUILD: u64 = 7;

/// The membership changes the indexer's log serves, the latest.
const LOG_KEPT: usize = 100;

/// The indexer's guild: `members` at the head `head`, its last membership change at `changed` (block, time), added to
/// its membership log (from its creation, the latest `LOG_KEPT` served).
fn guild(server: &Server, members: &[&Writer], head: u64, changed: (u64, u64)) {
    let mut members: Vec<_> = members.iter().map(|w| w.account).collect();
    members.sort();
    let mut guilds = server.indexer.5.lock().unwrap();
    let mut changes = guilds.get(&GUILD).map(|f| f.changes.clone()).unwrap_or_default();
    let mut whole = guilds.get(&GUILD).is_none_or(|f| f.whole);
    if changes.last() != Some(&changed) {
        changes.push(changed);
    }
    if changes.len() > LOG_KEPT {
        changes.drain(..changes.len() - LOG_KEPT);
        whole = false;
    }
    let facts = GuildFacts {
        head,
        members,
        changed,
        changes,
        whole,
    };
    guilds.insert(GUILD, facts);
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

fn epochs(server: &Server, me: &Writer, from: u64) -> (u16, String) {
    let path = format!("/v1/guilds/{GUILD}/epochs?from={from}");
    server.request("GET", &path, Some(&me.token))
}

fn numbers(answer: (u16, String)) -> Vec<u128> {
    assert_eq!(answer.0, 200, "{}", answer.1);
    let page: Page<EpochRecord> = serde_json::from_str(&answer.1).unwrap();
    page.items.iter().map(|r| r.epoch.number).collect()
}

fn current(server: &Server, me: &Writer) -> (u16, String) {
    server.request("GET", &format!("/v1/guilds/{GUILD}/epochs/current"), Some(&me.token))
}

fn current_number(answer: (u16, String)) -> u128 {
    assert_eq!(answer.0, 200, "{}", answer.1);
    serde_json::from_str::<EpochRecord>(&answer.1).unwrap().epoch.number
}

fn carol(server: &Server) -> Writer {
    let mut carol = Writer::keyed(Felt::from(0xca201u32), Felt::from(0x5eed_u32));
    carol.token = server.session(carol.account, carol.key);
    carol
}

#[test]
fn members_publish_and_read_the_guilds_epochs_checked_against_the_indexer() {
    let file = TempFile::new("epochs");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob, carol) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1), carol(&server));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    guild(&server, &[&alice, &bob], 100, (90, START - 100));
    assert!(numbers(epochs(&server, &bob, 1)).is_empty());
    assert_eq!(refused(current(&server, &bob)).1, ErrorCode::NotFound, "no epoch yet");
    let (first, key) = make(&alice, 1, 95, &[(&alice, &ka), (&bob, &kb)], START);
    assert_eq!(refused(publish_epoch(&server, &alice, &first)), (422, ErrorCode::NoKey));
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));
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

    // Bob reads the epoch and opens his wrap against the signed commitment; Carol, no member, reads none.
    let (_, body) = epochs(&server, &bob, 1);
    let page: Page<EpochRecord> = serde_json::from_str(&body).unwrap();
    assert_eq!((page.items.len(), page.next), (1, None));
    let record = &page.items[0];
    let w = record
        .wraps
        .iter()
        .find(|w| Felt::from_hex(&w.member).ok() == Some(bob.account))
        .unwrap();
    let wrap = epoch::Wrap {
        member: bob.account,
        version: 1,
        enc: STANDARD.decode(&w.enc).unwrap().try_into().unwrap(),
        ciphertext: STANDARD.decode(&w.ciphertext).unwrap(),
    };
    let commitment = record.epoch.key_commitment.to_be_bytes();
    let opened = epoch::open(&wrap, GUILD.into(), 1, &kb, &commitment).unwrap();
    assert_eq!(opened.as_bytes(), key.as_bytes());
    assert_eq!(current_number(current(&server, &bob)), 1);
    assert_eq!(refused(epochs(&server, &carol, 1)).1, ErrorCode::NotInGuild);
    assert_eq!(refused(current(&server, &carol)).1, ErrorCode::NotInGuild);
    for query in ["from=0", "from=x", "from=1&from=2", "to=1"] {
        let path = format!("/v1/guilds/{GUILD}/epochs?{query}");
        assert_eq!(
            refused(server.request("GET", &path, Some(&bob.token))).1,
            ErrorCode::Invalid,
            "{query}"
        );
    }
    let path = "/v1/guilds/0/epochs";
    assert_eq!(
        refused(server.request("GET", path, Some(&bob.token))).1,
        ErrorCode::NotFound
    );
}

#[test]
fn after_a_kick_or_a_rotation_the_next_epoch_wraps_the_members_current_keys() {
    let file = TempFile::new("kick");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob, carol) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1), carol(&server));
    let pairs = ["alice", "bob", "carol"].map(|l| KeyPair::labelled(l, 1).unwrap());
    let [ka, kb, kc] = &pairs;
    for (w, k) in [(&alice, ka), (&bob, kb), (&carol, kc)] {
        assert_eq!(publish(&server, w, k), 204);
    }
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
    assert_eq!(
        refused(epochs(&server, &bob, 2)).1,
        ErrorCode::NotInGuild,
        "Bob reads no more"
    );

    assert_eq!(
        refused(current(&server, &bob)).1,
        ErrorCode::NotInGuild,
        "nor the current one"
    );

    assert_eq!(numbers(epochs(&server, &alice, 1)), [1, 2]);
    assert_eq!(numbers(epochs(&server, &alice, 2)), [2]);
    assert!(numbers(epochs(&server, &alice, 3)).is_empty());
    assert_eq!(current_number(current(&server, &alice)), 2);

    // Alice rotates her key: the next epoch wraps her new version.
    let ka2 = KeyPair::labelled("alice", 2).unwrap();
    assert_eq!(publish(&server, &alice, &ka2), 204);
    let old_key = make(&carol, 3, 110, &[(&alice, ka), (&carol, kc)], START + 20).0;
    assert_eq!(refused(publish_epoch(&server, &carol, &old_key)).1, ErrorCode::Invalid);
    let third = make(&carol, 3, 110, &[(&alice, &ka2), (&carol, kc)], START + 20).0;
    assert_eq!(publish_epoch(&server, &carol, &third).0, 204);

    // A member asks for the next epoch; no one else may.
    let ask = |w: &Writer| server.request("POST", &format!("/v1/guilds/{GUILD}/epochs/request"), Some(&w.token));
    assert_eq!(refused(ask(&bob)).1, ErrorCode::NotInGuild);
    assert_eq!(ask(&carol).0, 204);
    assert_eq!(numbers(epochs(&server, &alice, 2)), [2, 3]);
    assert_eq!(current_number(current(&server, &alice)), 3);
}

#[test]
fn the_next_epoch_falls_due_at_a_joining_a_leave_a_kick_a_rotation_or_a_request() {
    let file = TempFile::new("due");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let due = || server.runtime.block_on(server.social.epoch_due(GUILD)).unwrap();
    let (alice, bob, carol) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1), carol(&server));
    let pairs = ["alice", "bob", "carol"].map(|l| KeyPair::labelled(l, 1).unwrap());
    let [ka, kb, kc] = &pairs;
    for (w, k) in [(&alice, ka), (&bob, kb), (&carol, kc)] {
        assert_eq!(publish(&server, w, k), 204);
    }
    // `creator`'s epoch `number` at `block`, published at `at`: the next is no longer due.
    let epoch_at = |creator: &Writer, number, block, members: &[(&Writer, &KeyPair)], at| {
        server.at(at);
        let record = make(creator, number, block, members, at).0;
        assert_eq!(publish_epoch(&server, creator, &record).0, 204);
        assert_eq!(due(), None, "epoch {number} is current");
    };
    let ask = |w: &Writer, at| {
        server.at(at);
        let path = format!("/v1/guilds/{GUILD}/epochs/request");
        assert_eq!(server.request("POST", &path, Some(&w.token)).0, 204);
    };

    guild(&server, &[&alice, &bob], 100, (90, START - 100));
    assert_eq!(due(), Some(START - 100), "the first is due from the founding");
    epoch_at(&alice, 1, 100, &[(&alice, ka), (&bob, kb)], START + 10);

    // A joining: Carol's client starts the next.
    guild(&server, &[&alice, &bob, &carol], 120, (120, START + 30));
    assert_eq!(due(), Some(START + 30));
    epoch_at(&carol, 2, 120, &[(&alice, ka), (&bob, kb), (&carol, kc)], START + 40);

    // A kick; a request after it keeps the earlier time.
    guild(&server, &[&alice, &carol], 130, (130, START + 50));
    ask(&alice, START + 55);
    assert_eq!(due(), Some(START + 50));
    epoch_at(&carol, 3, 130, &[(&alice, ka), (&carol, kc)], START + 60);

    // A leave.
    guild(&server, &[&alice], 140, (140, START + 70));
    assert_eq!(due(), Some(START + 70));
    epoch_at(&alice, 4, 140, &[(&alice, ka)], START + 75);

    // A rotation: a new key version, then the same key signed again (a login added).
    let ka2 = KeyPair::labelled("alice", 2).unwrap();
    server.at(START + 80);
    assert_eq!(publish(&server, &alice, &ka2), 204);
    assert_eq!(due(), Some(START + 80));
    epoch_at(&alice, 5, 140, &[(&alice, &ka2)], START + 90);
    server.at(START + 100);
    assert_eq!(publish(&server, &alice, &ka2), 204);
    assert_eq!(due(), Some(START + 100));
    epoch_at(&alice, 6, 140, &[(&alice, &ka2)], START + 110);

    // Another member's binding does not make it due; a request does, from the first.
    server.at(START + 115);
    assert_eq!(publish(&server, &bob, &KeyPair::labelled("bob", 2).unwrap()), 204);
    assert_eq!(due(), None);
    ask(&alice, START + 120);
    ask(&alice, START + 130);
    assert_eq!(due(), Some(START + 120));
    epoch_at(&alice, 7, 140, &[(&alice, &ka2)], START + 140);
}

#[test]
fn the_first_trigger_counts_a_rotation_in_the_epochs_own_second_included() {
    let file = TempFile::new("due-first");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let due = || server.runtime.block_on(server.social.epoch_due(GUILD)).unwrap();
    let (alice, bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let carol = carol(&server);
    let [ka, kb] = ["alice", "bob"].map(|l| KeyPair::labelled(l, 1).unwrap());
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));
    guild(&server, &[&alice, &bob], 100, (90, START - 100));
    let epoch_at = |number, block, members: &[(&Writer, &KeyPair)], at| {
        server.at(at);
        let record = make(&alice, number, block, members, at).0;
        assert_eq!(publish_epoch(&server, &alice, &record).0, 204);
        assert_eq!(due(), None, "epoch {number} is current");
    };

    // A new key version in the second the epoch was taken.
    epoch_at(1, 100, &[(&alice, &ka), (&bob, &kb)], START);
    let ka2 = KeyPair::labelled("alice", 2).unwrap();
    assert_eq!(publish(&server, &alice, &ka2), 204);
    assert_eq!(due(), Some(START), "a rotation in the epoch's own second");

    // Two rotations before the next epoch: the first counts.
    epoch_at(2, 100, &[(&alice, &ka2), (&bob, &kb)], START + 5);
    for (version, at) in [(3, START + 10), (4, START + 20)] {
        server.at(at);
        assert_eq!(
            publish(&server, &alice, &KeyPair::labelled("alice", version).unwrap()),
            204
        );
    }
    assert_eq!(due(), Some(START + 10));

    // A joining then a leave before the next epoch: the joining counts.
    let ka4 = KeyPair::labelled("alice", 4).unwrap();
    epoch_at(3, 100, &[(&alice, &ka4), (&bob, &kb)], START + 25);
    guild(&server, &[&alice, &bob, &carol], 110, (110, START + 30));
    guild(&server, &[&alice, &carol], 120, (120, START + 40));
    assert_eq!(due(), Some(START + 30));
}

#[test]
fn a_membership_change_seen_keeps_its_time_when_the_indexers_log_drops_it() {
    let file = TempFile::new("due-log");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let due = || server.runtime.block_on(server.social.epoch_due(GUILD)).unwrap();
    let (alice, bob, carol) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1), carol(&server));
    let [ka, kb] = ["alice", "bob"].map(|l| KeyPair::labelled(l, 1).unwrap());
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));
    let at = |block: u64| START + 2 * block;
    // Carol joins at odd blocks and leaves at even ones, from `from` to `to`.
    let churn = |from: u64, to: u64| {
        for block in from..=to {
            let members: &[&Writer] = if block % 2 == 1 {
                &[&alice, &bob, &carol]
            } else {
                &[&alice, &bob]
            };
            guild(&server, members, block, (block, at(block)));
        }
    };
    let epoch_at = |number, block: u64| {
        server.at(at(block) + 1);
        let record = make(
            &alice,
            number,
            block.into(),
            &[(&alice, &ka), (&bob, &kb)],
            at(block) + 1,
        )
        .0;
        assert_eq!(publish_epoch(&server, &alice, &record).0, 204);
        assert_eq!(due(), None, "epoch {number} is current");
    };
    guild(&server, &[&alice, &bob], 100, (90, at(90)));
    epoch_at(1, 100);

    // The first change after the epoch is seen, then leaves the log's latest 100.
    churn(101, 101);
    assert_eq!(due(), Some(at(101)));
    churn(102, 202);
    assert_eq!(due(), Some(at(101)), "kept once the log drops it");

    // Unseen before the log dropped it: the epoch's acceptance stands for it, then stays.
    epoch_at(2, 202);
    churn(203, 304);
    assert_eq!(due(), Some(at(202) + 1));
    churn(305, 310);
    assert_eq!(due(), Some(at(202) + 1));
}
