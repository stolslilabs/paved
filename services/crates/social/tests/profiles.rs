//! The profiles and the follow status (#1232 part 3), over HTTP on a graph written in the store: the indexer's facts
//! beside the service's, presence never across a block, and the facts kept by head and time.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile, refused};
use paved_protocol::Felt;
use paved_protocol::wire::players::{FollowStatus, PublicProfile};
use paved_protocol::wire::social::ErrorCode;
use paved_social::levels::FACTS_KEPT_S;
use paved_social::store::{Store, hex};

const A: u32 = 0xa;
const B: u32 = 0xb;
const C: u32 = 0xc;
const D: u32 = 0xd;
const E: u32 = 0xe;
const G: u32 = 0x9;

/// A's graph: friends with B, following C, followed by D, blocking E; B follows C, E and G. B was seen long ago, C
/// lately, D hides their presence.
fn graph(server: &Server) {
    let h = |n: u32| hex(Felt::from(n));
    let mut sql = Vec::new();
    for (a, b, at) in [
        (A, B, 10),
        (B, A, 20),
        (A, C, 30),
        (D, A, 40),
        (B, C, 1),
        (B, E, 1),
        (B, G, 1),
    ] {
        sql.push(format!(
            "INSERT INTO follows VALUES ('{}', '{}', {at}, '0x1', '0x2')",
            h(a),
            h(b)
        ));
    }
    sql.push(format!("INSERT INTO blocks VALUES ('{}', '{}', 50)", h(A), h(E)));
    for (p, seen, hidden) in [
        (B, START - 1000, 0),
        (C, START - 10, 0),
        (D, START - 5, 1),
        (E, START, 0),
    ] {
        sql.push(format!("INSERT INTO players VALUES ('{}', 1, {seen}, {hidden})", h(p)));
    }
    let run = move |store: &Store| store.write(|db| Ok(db.execute_batch(&sql.join(";"))?));
    server.runtime.block_on(server.social.db(run)).unwrap();
}

/// The answer to a `GET`, which must be a 200.
fn get(server: &Server, path: &str, token: Option<&str>) -> String {
    let (status, body) = server.request("GET", path, token);
    assert_eq!(status, 200, "{body}");
    body
}

#[test]
fn the_follow_status_is_the_viewers_marks_and_the_public_counts() {
    let file = TempFile::new("profiles-status");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    graph(&server);
    let alice = server.session(Felt::from(A), Felt::ONE);
    let path = |n: u32| format!("/v1/players/{}/follow", hex(Felt::from(n)));
    let status = |n: u32| serde_json::from_str::<FollowStatus>(&get(&server, &path(n), Some(&alice))).unwrap();

    let marks = |s: FollowStatus| {
        (
            s.following,
            s.follows_you,
            s.friend,
            s.blocking,
            s.followers,
            s.followed,
        )
    };
    assert_eq!(marks(status(B)), (true, true, true, false, 1, 4));
    assert_eq!(marks(status(D)), (false, true, false, false, 0, 1));
    assert_eq!(marks(status(E)), (false, false, false, true, 1, 0));
    // E is not told of A's block: A reads as a player who does not follow them.
    let erin = server.session(Felt::from(E), Felt::TWO);
    let of_a = serde_json::from_str::<FollowStatus>(&get(&server, &path(A), Some(&erin))).unwrap();
    assert_eq!(marks(of_a), (false, false, false, false, 2, 2));
    assert_eq!(refused(server.request("GET", &path(B), None)).0, 401);
}

#[test]
fn a_profile_joins_the_indexers_facts_kept_by_head_and_time() {
    let file = TempFile::new("profiles-facts");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    graph(&server);
    let (b, c, d, e) = (Felt::from(B), Felt::from(C), Felt::from(D), Felt::from(E));
    server
        .indexer
        .0
        .lock()
        .unwrap()
        .extend([(b, 7), (c, 3), (d, 2), (e, 2), (Felt::from(A), 1)]);
    server.indexer.3.lock().unwrap().insert(b, "bob".into());
    let path = |p: Felt| format!("/v1/players/{}", hex(p));
    let profile =
        |p: Felt, token: Option<&str>| serde_json::from_str::<PublicProfile>(&get(&server, &path(p), token)).unwrap();
    let reads = || server.indexer.2.load(Ordering::SeqCst);

    let bob = profile(b, None);
    assert_eq!((bob.address, bob.name.as_deref(), bob.level), (hex(b), Some("bob"), 7));
    assert_eq!((bob.crowns, bob.last_seen), (0, Some(START - 1000)));
    assert_eq!(reads(), 1);
    // Presence: hidden to everyone, and never across a block, either way; a guest is served it otherwise.
    let alice = server.session(Felt::from(A), Felt::ONE);
    let erin = server.session(e, Felt::TWO);
    assert_eq!(
        (profile(d, None).last_seen, profile(d, Some(&alice)).last_seen),
        (None, None)
    );
    assert_eq!(
        (profile(e, None).last_seen, profile(e, Some(&alice)).last_seen),
        (Some(START), None)
    );
    assert_eq!(profile(Felt::from(A), Some(&erin)).last_seen, None);
    assert_eq!(profile(b, Some(&erin)).last_seen, Some(START - 1000));

    // Kept while the indexer serves the head they were read at: a newer head, a rewind to a lower one and a replaced
    // block at the same height, each seen on another player's read, make B's facts stale; so does time.
    let before = reads();
    for (n, (other, number, hash, level)) in [(c, 2, "0x2", 7), (d, 1, "0x1b", 4), (e, 1, "0x1c", 5)]
        .into_iter()
        .enumerate()
    {
        *server.indexer.4.lock().unwrap() = (number, hash.into());
        server.indexer.0.lock().unwrap().insert(b, level);
        profile(other, None);
        assert_eq!(profile(b, None).level, level, "head {number} {hash}");
        profile(b, None);
        assert_eq!(
            reads(),
            before + 2 * (n as u64 + 1),
            "B read once at head {number} {hash}"
        );
    }
    server.at(START + FACTS_KEPT_S);
    profile(b, None);
    assert_eq!(reads(), before + 7);

    let unknown = server.request("GET", "/v1/players/0x99", None);
    assert_eq!(refused(unknown), (404, ErrorCode::UnknownPlayer));
    assert_eq!(
        refused(server.request("GET", "/v1/players/zz", None)),
        (400, ErrorCode::Invalid)
    );
    // The indexer down: a profile not kept cannot be served.
    server.indexer.1.store(true, Ordering::SeqCst);
    server.at(START + 2 * FACTS_KEPT_S);
    assert_eq!(
        refused(server.request("GET", &path(b), None)),
        (503, ErrorCode::ChainUnavailable)
    );
}
