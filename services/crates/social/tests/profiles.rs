//! The profiles, the follow status (#1232 part 3), the lists, the mutes and the suggestions (part 4), over HTTP on a
//! graph written in the store: the indexer's facts beside the service's, presence never across a block, and the facts
//! kept by head and time.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile, Writer, chain_id, refused};
use paved_protocol::wire::players::{FollowLists, FollowRequest, FollowRow, FollowStatus, PublicProfile};
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_protocol::{Felt, Follow, TypedMessage};
use paved_social::levels::FACTS_KEPT_S;
use paved_social::store::{Store, hex};

const A: u32 = 0xa;
const B: u32 = 0xb;
const C: u32 = 0xc;
const D: u32 = 0xd;
const E: u32 = 0xe;
const F: u32 = 0xf;
const G: u32 = 0x9;

/// A's graph: friends with B, following C, followed by D (new: after A last saw their followers), blocking E, muting F;
/// B follows C, E and G. B was seen long ago, C lately, D hides their presence.
fn graph(server: &Server) {
    let h = |n: u32| hex(Felt::from(n));
    let mut sql = Vec::new();
    for (a, b, at) in [
        (A, B, 10),
        (B, A, 20),
        (A, C, 30),
        (D, A, START),
        (B, C, 1),
        (B, E, 1),
        (B, G, 1),
    ] {
        sql.push(format!(
            "INSERT INTO follows VALUES ('{}', '{}', {at}, '0x1', '0x2', {at})",
            h(a),
            h(b)
        ));
    }
    sql.push(format!("INSERT INTO blocks VALUES ('{}', '{}', 50)", h(A), h(E)));
    sql.push(format!("INSERT INTO mutes VALUES ('{}', '{}', 60)", h(A), h(F)));
    let a_saw = format!(
        "INSERT INTO players (account, since, last_seen, presence_hidden, followers_seen_at) VALUES ('{}', 1, NULL, 0, {})",
        h(A),
        START - 5
    );
    sql.push(a_saw);
    for (p, seen, hidden) in [
        (B, START - 1000, 0),
        (C, START - 10, 0),
        (D, START - 5, 1),
        (E, START, 0),
    ] {
        sql.push(format!(
            "INSERT INTO players (account, since, last_seen, presence_hidden, followers_seen_at) VALUES ('{}', 1, {seen}, {hidden}, 0)",
            h(p)
        ));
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

/// `follower` follows `followed`, signed at `at`.
fn follow(server: &Server, follower: &Writer, followed: Felt, at: u64) -> u16 {
    let follow = Follow {
        follower: follower.account,
        followed,
        at,
    };
    let signature = follower.sign(follow.message_hash(chain_id(), follower.account));
    let body = serde_json::to_string(&FollowRequest { follow, signature }).unwrap();
    server.send("POST", "/v1/me/follow", Some(&follower.token), &body).0
}

#[test]
fn a_follower_is_new_until_seen_by_the_services_clock_not_the_signers() {
    let file = TempFile::new("profiles-seen");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob) = (Writer::new(&server, 0, 1), Writer::new(&server, 1, 1));
    let new = || {
        let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice.token))).unwrap();
        (
            lists.new_followers,
            lists.followers.iter().map(|r| r.is_new).collect::<Vec<_>>(),
        )
    };
    // Signed a minute ahead of the service (within the skew it takes): seen once seen, whatever its time.
    assert_eq!(follow(&server, &bob, alice.account, START + 60), 204);
    assert_eq!(new(), (1, vec![true]));
    assert_eq!(
        server.request("POST", "/v1/me/followers/seen", Some(&alice.token)).0,
        204
    );
    assert_eq!(new(), (0, vec![false]));
    // Stored after the last look, though signed before it: new.
    let target = serde_json::json!({ "target": hex(alice.account) }).to_string();
    assert_eq!(server.send("POST", "/v1/me/unfollow", Some(&bob.token), &target).0, 204);
    server.at(START + 1);
    assert_eq!(follow(&server, &bob, alice.account, START - 100), 204);
    assert_eq!(new(), (1, vec![true]));
}

fn addresses(profiles: impl IntoIterator<Item = PublicProfile>) -> Vec<String> {
    profiles.into_iter().map(|p| p.address).collect()
}

#[test]
fn the_lists_mutes_and_suggestions_are_the_players_own() {
    let file = TempFile::new("profiles-lists");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    graph(&server);
    let alice = server.session(Felt::from(A), Felt::ONE);
    server.indexer.3.lock().unwrap().insert(Felt::from(B), "bob".into());
    let h = |n: u32| hex(Felt::from(n));

    let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice))).unwrap();
    let rows = |list: &[FollowRow]| {
        list.iter()
            .map(|r| (r.profile.address.clone(), r.since, r.is_new, r.profile.last_seen))
            .collect::<Vec<_>>()
    };
    assert_eq!(rows(&lists.friends), [(h(B), 20, false, Some(START - 1000))]);
    // Online first (C), then the latest seen; a hidden presence is served as none, as across a block.
    assert_eq!(
        addresses(lists.following.iter().map(|r| r.profile.clone())),
        [h(C), h(B)]
    );
    assert_eq!(
        rows(&lists.followers),
        [(h(B), 20, false, Some(START - 1000)), (h(D), START, true, None)]
    );
    assert_eq!(
        (lists.new_followers, rows(&lists.blocked)),
        (1, vec![(h(E), 50, false, None)])
    );
    let bob = &lists.friends[0].profile;
    assert_eq!((bob.name.as_deref(), bob.level), (Some("bob"), 1));

    let mutes: Page<PublicProfile> = serde_json::from_str(&get(&server, "/v1/me/mutes", Some(&alice))).unwrap();
    assert_eq!(addresses(mutes.items), [h(F)]);
    // The friends' follows first, then the follower not followed back; never one followed (C) or blocked (E).
    let suggested = || {
        let page: Page<PublicProfile> =
            serde_json::from_str(&get(&server, "/v1/me/suggestions", Some(&alice))).unwrap();
        addresses(page.items)
    };
    assert_eq!(suggested(), [h(G), h(D)]);
    // Ten more followers fill only what the friend of a friend leaves of the 10, oldest first.
    let more: Vec<String> = (0..10)
        .map(|n| {
            format!(
                "INSERT INTO follows VALUES ('{}', '{}', {n}, '0x1', '0x2', 0)",
                h(0x100 + n),
                h(A)
            )
        })
        .collect();
    let run = move |store: &Store| store.write(|db| Ok(db.execute_batch(&more.join(";"))?));
    server.runtime.block_on(server.social.db(run)).unwrap();
    let mut expected = vec![h(G)];
    expected.extend((0..9).map(|n| h(0x100 + n)));
    assert_eq!(suggested(), expected);

    assert_eq!(server.request("POST", "/v1/me/followers/seen", Some(&alice)).0, 204);
    let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice))).unwrap();
    assert_eq!(
        (lists.new_followers, lists.followers.iter().any(|r| r.is_new)),
        (0, false)
    );
    for path in ["/v1/me/follows", "/v1/me/mutes", "/v1/me/suggestions"] {
        assert_eq!(refused(server.request("GET", path, None)).0, 401, "{path}");
    }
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
    // The indexer down: a profile not kept cannot be served; the lists are, without the facts.
    server.indexer.1.store(true, Ordering::SeqCst);
    server.at(START + 2 * FACTS_KEPT_S);
    assert_eq!(
        refused(server.request("GET", &path(b), None)),
        (503, ErrorCode::ChainUnavailable)
    );
    let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice))).unwrap();
    let bob = &lists.friends[0].profile;
    assert_eq!(
        (bob.name.as_deref(), bob.level, bob.last_seen),
        (None, 0, Some(START - 1000))
    );
}
