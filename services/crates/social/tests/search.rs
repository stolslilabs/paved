//! The players' search and ranking (#1232 part 5): game-core's answers replayed from `social-rules.json`, then the
//! routes over HTTP on players the service knows, their names and levels as the indexer last served them.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use common::{START, Server, TempFile, fixture, refused};
use paved_protocol::Felt;
use paved_protocol::wire::players::{PlayerRanking, PublicProfile};
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_social::search::{SEARCH_LIMIT, search_players};
use paved_social::store::{Store, hex};

#[test]
fn every_search_case_gets_game_cores_answer() {
    let search = &fixture("social-rules")["search"];
    let felt = |v: &serde_json::Value| Felt::from_hex(v.as_str().unwrap()).unwrap();
    let cases = search["cases"].as_array().unwrap();
    assert!(cases.len() >= 30);
    for case in cases {
        let list = search["lists"][case["list"].as_str().unwrap()].as_array().unwrap();
        let players: Vec<_> = list
            .iter()
            .map(|p| (felt(&p[0]), p[1].as_str().map(String::from)))
            .collect();
        let query = case["query"].as_str().unwrap();
        let found: Vec<_> = case["found"].as_array().unwrap().iter().map(felt).collect();
        assert_eq!(search_players(&players, query, SEARCH_LIMIT), found, "{query:?}");
    }
}

/// Each player's name ("" none) and level as the indexer serves them.
const NAMES: [(u32, &str, u64); 7] = [
    (1, "Old Tom", 3),
    (2, "tomato", 5),
    (3, "Newt", 5),
    (4, "Tom", 1),
    (5, "", 9),
    (6, "Tomb", 2),
    (7, "Tommy", 4),
];

fn serve(server: &Server, (n, name, level): (u32, &str, u64)) {
    server.indexer.0.lock().unwrap().insert(Felt::from(n), level);
    let mut names = server.indexer.3.lock().unwrap();
    _ = (!name.is_empty()).then(|| names.insert(Felt::from(n), name.into()));
}

/// Players 1 to 6 known to the service (6 hides their presence), 7 known to the indexer only; 1 blocks 2. The service
/// reads each one's facts, as a login does.
fn players(server: &Server) {
    let hex = |n: u32| hex(Felt::from(n));
    let mut sql = vec![format!("INSERT INTO blocks VALUES ('{}', '{}', 1)", hex(1), hex(2))];
    for (n, name, level) in NAMES {
        serve(server, (n, name, level));
        let seen = START - 10;
        sql.extend((n < 7).then(|| format!("INSERT INTO players (account, since, last_seen, presence_hidden, followers_seen_at) VALUES ('{}', 1, {seen}, {}, 0)", hex(n), n / 6)));
    }
    let run = move |store: &Store| store.write(|db| Ok(db.execute_batch(&sql.join(";"))?));
    server.runtime.block_on(server.social.db(run)).unwrap();
    for (n, ..) in NAMES {
        server.runtime.block_on(server.social.facts(Felt::from(n))).unwrap();
    }
}

fn get(server: &Server, path: &str, token: Option<&str>) -> String {
    let (status, body) = server.request("GET", path, token);
    assert_eq!(status, 200, "{body}");
    body
}

type Found = Vec<(String, Option<String>, Option<u64>)>;

fn found(server: &Server, query: &str, token: Option<&str>) -> Found {
    let page: Page<PublicProfile> =
        serde_json::from_str(&get(server, &format!("/v1/players?q={query}"), token)).unwrap();
    assert_eq!(page.next, None);
    let row = |p: PublicProfile| (p.address, p.name, p.last_seen);
    page.items.into_iter().map(row).collect()
}

#[test]
fn the_search_and_the_ranking_read_the_indexers_facts_and_hide_the_viewers_blocks() {
    let file = TempFile::new("search");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    players(&server);
    let p = |n: u32, name: &str, seen: bool| (hex(Felt::from(n)), Some(name.to_owned()), seen.then_some(START - 10));
    // By name, those it starts first, each group by ID; 7 is not known to the service, 5 has no name, 6 hides.
    let tom = found(&server, "tom", None);
    let (tomato, tomb) = (p(2, "tomato", true), p(6, "Tomb", false));
    assert_eq!(tom, [tomato, p(4, "Tom", true), tomb, p(1, "Old Tom", true)]);
    assert_eq!(found(&server, "%20TOM%20", None), tom);
    assert!(found(&server, "om", None).is_empty());
    // By ID, any player the indexer knows, the service's or not.
    assert_eq!(found(&server, "0x07", None), [p(7, "Tommy", false)]);
    let five = (hex(Felt::from(5u32)), None, Some(START - 10));
    assert_eq!(found(&server, "0x5", None), [five]);
    assert!(found(&server, "0x99", None).is_empty());
    // 1 blocks 2: 2 is not found by 1; 1 is found by 2, as by anyone, but never with their presence.
    let one = server.session(Felt::ONE, Felt::ONE);
    let two = server.session(Felt::TWO, Felt::TWO);
    assert_eq!(found(&server, "tom", Some(&one)).len(), 3);
    assert!(found(&server, "0x2", Some(&one)).is_empty());
    assert_eq!(found(&server, "0x1", Some(&two)), [p(1, "Old Tom", false)]);
    let bad = server.request("GET", "/v1/players?query=a", None);
    assert_eq!(refused(bad), (400, ErrorCode::Invalid));

    // The ranking: by level, then ID, crowns 0 until the indexer serves them.
    // Each player as `n:level`, n the address's last digit.
    let order = |r: &PlayerRanking| {
        r.players
            .iter()
            .map(|p| format!("{}:{}", &p.address[65..], p.level))
            .collect::<Vec<_>>()
    };
    let ranking = |token| serde_json::from_str::<PlayerRanking>(&get(&server, "/v1/ranking/players", token)).unwrap();
    let guest = ranking(None);
    assert_eq!(order(&guest).join(" "), "5:9 2:5 3:5 1:3 6:2 4:1");
    let zero = |p: &PublicProfile| (p.crowns, p.league, p.score) == (0, 0, 0);
    assert!(guest.players.iter().all(zero) && guest.me.is_none());

    // Read again once kept past `FACTS_KEPT_S`: 3 renamed is found by the new name, 4 at level 6 passes 2, 3, 1 and 6.
    serve(&server, (3, "Salamander", 5));
    serve(&server, (4, "Tom", 6));
    server.at(START + 60);
    assert_eq!(found(&server, "sala", None), [p(3, "Salamander", true)]);
    assert!(found(&server, "newt", None).is_empty());
    let four = server.session(Felt::from(4u32), Felt::ONE);
    let mine = ranking(Some(&four));
    assert_eq!(order(&mine).join(" "), "5:9 4:6 2:5 3:5 1:3 6:2");
    let me = mine.me.unwrap();
    assert_eq!((me.place, &me.profile.address[65..], me.profile.level), (2, "4", 6));
}

#[test]
fn the_ranking_reads_again_a_player_outside_its_first_100() {
    let file = TempFile::new("ranking-101");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let rows: Vec<_> = (1..=101u32).map(|n| format!("('{}', 1)", hex(Felt::from(n)))).collect();
    let sql = format!("INSERT INTO players (account, since) VALUES {}", rows.join(","));
    let run = move |store: &Store| store.write(|db| Ok(db.execute_batch(&sql)?));
    server.runtime.block_on(server.social.db(run)).unwrap();
    for n in 1..=101u32 {
        serve(&server, (n, "", if n < 101 { 5 } else { 1 }));
    }
    let ranking = || serde_json::from_str::<PlayerRanking>(&get(&server, "/v1/ranking/players", None)).unwrap();
    let first = |r: PlayerRanking| (r.players.len(), r.players[0].address.clone(), r.players[0].level);
    assert_eq!(first(ranking()), (100, hex(Felt::ONE), 5));
    serve(&server, (101, "", 10));
    server.at(START + 600);
    assert_eq!(first(ranking()), (100, hex(Felt::from(101u32)), 10));
}
