//! The profiles, the follow status, the lists and the suggestions (#1232 part 3), over HTTP on a graph written in the
//! store: the indexer's facts beside the service's, presence never across a block, and the facts kept by head and time.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile, refused};
use paved_protocol::Felt;
use paved_protocol::wire::players::{FollowLists, FollowStatus, PublicProfile};
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_social::levels::FACTS_KEPT_S;
use paved_social::store::hex;

const A: u32 = 0xa;
const B: u32 = 0xb;
const C: u32 = 0xc;
const D: u32 = 0xd;
const E: u32 = 0xe;
const F: u32 = 0xf;
const G: u32 = 0x9;

/// A's graph: friends with B, following C, followed by D (new), blocking E, muting F; B follows C, E and G.
fn graph(server: &Server) {
    let h = |n: u32| hex(Felt::from(n));
    let mut sql = vec![format!(
        "UPDATE players SET followers_seen_at = {} WHERE account = '{}'",
        START - 5,
        h(A)
    )];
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
            "INSERT INTO follows VALUES ('{}', '{}', {at}, '0x1', '0x2')",
            h(a),
            h(b)
        ));
    }
    sql.push(format!("INSERT INTO blocks VALUES ('{}', '{}', 50)", h(A), h(E)));
    sql.push(format!("INSERT INTO mutes VALUES ('{}', '{}', 60)", h(A), h(F)));
    for (p, seen, hidden) in [
        (B, START - 1000, 0),
        (C, START - 10, 0),
        (D, START - 5, 1),
        (E, START, 0),
    ] {
        sql.push(format!(
            "INSERT INTO players VALUES ('{}', 1, {seen}, {hidden}, 0)",
            h(p)
        ));
    }
    let run = move |store: &paved_social::store::Store| store.write(|db| Ok(db.execute_batch(&sql.join(";"))?));
    server.runtime.block_on(server.social.db(run)).unwrap();
}

/// The answer to a `GET`, which must be a 200.
fn get(server: &Server, path: &str, token: Option<&str>) -> String {
    let (status, body) = server.request("GET", path, token);
    assert_eq!(status, 200, "{body}");
    body
}

fn addresses(profiles: impl IntoIterator<Item = PublicProfile>) -> Vec<String> {
    profiles.into_iter().map(|p| p.address).collect()
}

#[test]
fn the_lists_status_and_suggestions_are_the_players_own() {
    let file = TempFile::new("profiles-lists");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let alice = server.session(Felt::from(A), Felt::ONE);
    graph(&server);
    server.indexer.3.lock().unwrap().insert(Felt::from(B), "bob".into());
    let h = |n: u32| hex(Felt::from(n));

    let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice))).unwrap();
    let rows = |list: &[paved_protocol::wire::players::FollowRow]| {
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
    // The follower not followed back first, then the friends' follows; never one followed (C) or blocked (E).
    let suggested: Page<PublicProfile> =
        serde_json::from_str(&get(&server, "/v1/me/suggestions", Some(&alice))).unwrap();
    assert_eq!(addresses(suggested.items), [h(D), h(G)]);

    let status = |n: u32| {
        serde_json::from_str::<FollowStatus>(&get(&server, &format!("/v1/players/{}/follow", h(n)), Some(&alice)))
            .unwrap()
    };
    let of_b = FollowStatus {
        following: true,
        follows_you: true,
        friend: true,
        blocking: false,
        followers: 1,
        followed: 4,
    };
    assert_eq!((status(B), status(E).blocking), (of_b, true));

    assert_eq!(server.request("POST", "/v1/me/followers/seen", Some(&alice)).0, 204);
    let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice))).unwrap();
    assert_eq!(
        (lists.new_followers, lists.followers.iter().any(|r| r.is_new)),
        (0, false)
    );
}

#[test]
fn a_profile_joins_the_indexers_facts_kept_by_head_and_time() {
    let file = TempFile::new("profiles-facts");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    graph(&server);
    let (b, c) = (Felt::from(B), Felt::from(C));
    server.indexer.0.lock().unwrap().extend([(b, 7), (c, 3)]);
    server.indexer.3.lock().unwrap().insert(b, "bob".into());
    let path = format!("/v1/players/{}", hex(b));
    let reads = || server.indexer.2.load(Ordering::SeqCst);

    let bob: PublicProfile = serde_json::from_str(&get(&server, &path, None)).unwrap();
    assert_eq!(
        (bob.name.as_deref(), bob.level, bob.last_seen),
        (Some("bob"), 7, Some(START - 1000))
    );
    // B's presence is served to E, whom A blocks: only a block between the two players hides it.
    let erin = server.session(Felt::from(E), Felt::TWO);
    assert_eq!(
        serde_json::from_str::<PublicProfile>(&get(&server, &path, Some(&erin)))
            .unwrap()
            .last_seen,
        Some(START - 1000)
    );
    assert_eq!(reads(), 1, "kept");

    // A newer head read for C makes B's facts stale; so does time.
    server.indexer.4.store(1, Ordering::SeqCst);
    get(&server, &format!("/v1/players/{}", hex(c)), None);
    get(&server, &path, None);
    assert_eq!(reads(), 3);
    server.at(START + FACTS_KEPT_S);
    get(&server, &path, None);
    assert_eq!(reads(), 4);

    let unknown = server.request("GET", "/v1/players/0x99", None);
    assert_eq!(refused(unknown), (404, ErrorCode::UnknownPlayer));
    assert_eq!(
        refused(server.request("GET", "/v1/players/zz", None)),
        (400, ErrorCode::Invalid)
    );

    // The indexer down: a profile not kept is refused, the lists are served without the facts.
    server.indexer.1.store(true, Ordering::SeqCst);
    server.at(START + 2 * FACTS_KEPT_S);
    assert_eq!(
        refused(server.request("GET", &path, None)),
        (503, ErrorCode::ChainUnavailable)
    );
    let alice = server.session(Felt::from(A), Felt::ONE);
    let lists: FollowLists = serde_json::from_str(&get(&server, "/v1/me/follows", Some(&alice))).unwrap();
    let bob = &lists.friends[0].profile;
    assert_eq!(
        (bob.name.as_deref(), bob.level, bob.last_seen),
        (None, 0, Some(START - 1000))
    );
}
