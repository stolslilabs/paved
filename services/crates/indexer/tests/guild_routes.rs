//! The guilds' routes (#1230, part 1b): `/v1/guilds/{id}`, `/v1/guilds/{id}/log` and `/v1/players/{id}/guild` after
//! Guild's events through the fake node, each answer its generated wire type's; a kick undone by a reorg, a disband.
//! Then the lists (part 2): the search, the suggestions, the ranking and a guild's place, with the Matchmaker's crowns.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{
    GuildAnswer, GuildLogAnswer, GuildPlaceAnswer, GuildRankingAnswer, GuildSearchAnswer, GuildSuggestionsAnswer,
    PlayerGuildAnswer,
};
use serde_json::{Value, json};

/// A check that a whole answer is its wire type `$t`'s, field for field.
macro_rules! typed {
    ($t:ty) => {
        |whole: &Value| {
            let typed: $t = serde_json::from_value(whole.clone()).unwrap();
            assert_eq!(&serde_json::to_value(typed).unwrap(), whole);
        }
    };
}

const ALICE: u64 = 0xa1;
const BOB: u64 = 0xb0b;
const CAROL: u64 = 0xca;
/// "The Mill", a short string.
const NAME: u64 = 0x5468_6520_4d69_6c6c;
const EMBLEM: u64 = 0x0402_0103;

fn id(player: u64) -> String {
    format!("0x{player:064x}")
}

fn guild(name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Guild, name, &[1], data)
}

/// A database file of the temporary folder, removed with its WAL files when dropped.
struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

async fn followed(node: &FakeNode, name: &str) -> (Indexer, File) {
    followed_with(node, name, &["guild"]).await
}

async fn followed_with(node: &FakeNode, name: &str, contracts: &[&str]) -> (Indexer, File) {
    let path = std::env::temp_dir().join(format!("paved-guild-routes-{}-{name}", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000, "contracts": contracts}});
    let store = Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(common::chain(node, &s), store, &common::config(&s), common::options(&s)).unwrap();
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    (indexer, file)
}

/// The envelope the API writes before a route's rows.
fn envelope() -> Value {
    json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0})
}

/// A player as its last hex digits.
fn short(v: &Value) -> &str {
    v.as_str().unwrap().trim_start_matches("0x").trim_start_matches('0')
}

/// `path`'s answer at the served block (Err: its status), with its envelope, after the check `typed`.
fn get(indexer: &Indexer, file: &File, path: &str, typed: fn(&Value)) -> Result<Value, u16> {
    let (path, query) = path.split_once('?').unwrap_or((path, ""));
    let parts: Vec<&str> = path.split('/').collect();
    let read = match parts[2] {
        "players" => paved_indexer::players::route(&parts, query),
        _ => paved_indexer::guild_routes::route(&parts, query),
    };
    let read = read.map_err(|_| 400u16)?.ok_or(404u16)?;
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let rows = read(&db, indexer.served.as_ref().unwrap(), None).map_err(|_| 404u16)?;
    let (mut whole, rows) = (envelope(), serde_json::from_str::<Value>(&rows).unwrap());
    whole.as_object_mut().unwrap().extend(rows.as_object().unwrap().clone());
    typed(&whole);
    Ok(whole)
}

/// The guild's card, `leader members |`, then its members, `player rank`.
fn roster(indexer: &Indexer, file: &File) -> String {
    let a = get(indexer, file, "/v1/guilds/1", typed!(GuildAnswer)).unwrap();
    let mut out = format!("{} {} |", short(&a["guild"]["leader"]), a["guild"]["members"]);
    for m in a["members"].as_array().unwrap() {
        out += &format!(" {} {}", short(&m["player_id"]), m["rank"]);
    }
    out
}

/// The log's lines, `kind block rank detail`, joined by commas.
fn log(indexer: &Indexer, file: &File) -> String {
    log_at(indexer, file, "/v1/guilds/1/log")
}

fn log_at(indexer: &Indexer, file: &File, path: &str) -> String {
    let a = get(indexer, file, path, typed!(GuildLogAnswer)).unwrap();
    let line = |l: &Value| format!("{} {} {} {}", l["kind"], l["block"], l["rank"], l["detail"]).replace('"', "");
    a["log"]
        .as_array()
        .unwrap()
        .iter()
        .map(line)
        .collect::<Vec<_>>()
        .join(", ")
}

fn membership(indexer: &Indexer, file: &File, player: u64) -> Value {
    let path = format!("/v1/players/{}/guild", id(player));
    get(indexer, file, &path, typed!(PlayerGuildAnswer)).unwrap()["membership"].clone()
}

#[tokio::test]
async fn the_routes_follow_a_guild_s_life_and_a_reorg_undoes_a_kick() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        let xp = event(Source::Account, "XpGained", &[BOB], &[3, 100, 100, 2]);
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 2, 0]), xp]]);
        n.mine(vec![
            vec![guild("MemberJoined", &[BOB, 1, BOB])],
            vec![guild("MemberJoined", &[CAROL, 3, ALICE])],
        ]);
        n.mine(vec![vec![
            guild("RankChanged", &[BOB, 1, ALICE]),
            guild("RankChanged", &[BOB, 2, ALICE]),
            guild("RankChanged", &[BOB, 1, ALICE]),
        ]]);
        n.mine(vec![vec![guild("GuildSettingsChanged", &[EMBLEM, 2, 5, 100])]]);
    });
    let (mut indexer, file) = followed(&node, "life").await;
    assert_eq!(roster(&indexer, &file), "a1 3 | a1 4 b0b 1 ca 0");
    let card = get(&indexer, &file, "/v1/guilds/1", typed!(GuildAnswer)).unwrap()["guild"].clone();
    let settings = json!([card["name"], card["join_type"], card["min_level"], card["min_crowns"]]);
    assert_eq!(settings, json!(["The Mill", 2, 5, 100]));
    let bob = membership(&indexer, &file, BOB);
    let bob = json!([bob["guild_id"], bob["rank"], bob["since_block"], bob["emblem"]]);
    assert_eq!(bob, json!([1, 1, 3, EMBLEM]));
    assert_eq!(membership(&indexer, &file, 0xdead), Value::Null);
    let lines = "created 1 null null, joined 2 null 1, joined 2 null 3, promoted 3 1 null, promoted 3 2 null, \
                 demoted 3 1 null, settings 4 null null";
    assert_eq!(log(&indexer, &file), lines);

    // The leader hands the guild to Bob (an Officer first), who kicks Carol: each at its own block.
    node.with(|n| {
        n.mine(vec![vec![
            guild("RankChanged", &[BOB, 2, ALICE]),
            guild("RankChanged", &[BOB, 3, ALICE]),
            guild("LeaderChanged", &[ALICE, BOB, 1]),
        ]]);
        n.mine(vec![vec![guild("MemberKicked", &[CAROL, BOB])]]);
    });
    indexer.settle().await.unwrap();
    assert_eq!(roster(&indexer, &file), "b0b 2 | b0b 4 a1 3");
    assert_eq!(membership(&indexer, &file, CAROL), Value::Null);
    assert!(
        log(&indexer, &file).ends_with(
            "settings 4 null null, promoted 5 2 null, promoted 5 3 null, leader 5 null 1, kicked 6 null null"
        )
    );

    // The kick's block is replaced by an empty one: Carol is a member again, the kick is out of the log.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(membership(&indexer, &file, CAROL)["since_block"], 2);
    assert!(log(&indexer, &file).ends_with("leader 5 null 1"));
}

#[tokio::test]
async fn a_disbanded_guild_is_not_found_but_its_log_is_and_the_ids_are_checked() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 0])]]);
        n.mine(vec![vec![guild("GuildDisbanded", &[])]]);
    });
    let (indexer, file) = followed(&node, "disband").await;
    assert_eq!(membership(&indexer, &file, ALICE), Value::Null);
    assert_eq!(log(&indexer, &file), "created 1 null null, disbanded 2 null null");
    for case in "1 404, 2/log 404, 1/members 404, 0 400, x 400, 4294967296 400".split(", ") {
        let (path, code) = case.split_once(' ').unwrap();
        let got = get(&indexer, &file, &format!("/v1/guilds/{path}"), |_| ()).err();
        assert_eq!(got.map(|c| c.to_string()).as_deref(), Some(code), "{path}");
    }
}

#[tokio::test]
async fn the_membership_log_keeps_the_last_change_the_whole_log_no_longer_holds() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 0])]]);
        n.mine(vec![vec![guild("MemberJoined", &[BOB, 1, BOB])]]);
        let settings = (0..100)
            .map(|_| guild("GuildSettingsChanged", &[EMBLEM, 1, 0, 0]))
            .collect();
        n.mine(vec![settings]);
    });
    let (indexer, file) = followed(&node, "membership").await;
    let whole = log(&indexer, &file);
    assert_eq!(whole.split(", ").count(), 100);
    assert!(!whole.contains("joined"), "{whole}");
    let membership = log_at(&indexer, &file, "/v1/guilds/1/log?kinds=membership");
    assert_eq!(membership, "created 1 null null, joined 2 null 1");
    for path in ["1/log?kinds=settings", "1?kinds=membership"] {
        let got = get(&indexer, &file, &format!("/v1/guilds/{path}"), |_| ()).err();
        assert_eq!(got, Some(400), "{path}");
    }
}

#[tokio::test]
async fn the_joust_s_events_take_no_place_in_a_guild_s_log() {
    // A hundred registrations of week 1 (its first key, the guild's id's place in a guild's own events), guilds 2 to 101
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 0])]]);
        let registered = (0..100u64)
            .map(|k| event(Source::Guild, "JoustRegistered", &[1, k + 2], &[ALICE, 1_000, 10, k]))
            .collect();
        n.mine(vec![registered]);
    });
    let (indexer, file) = followed(&node, "joust").await;
    assert_eq!(log(&indexer, &file), "created 1 null null");
}

/// The guild IDs of a list's answer, joined by spaces.
fn ids(answer: &Value) -> String {
    let guilds = answer["guilds"].as_array().unwrap();
    guilds
        .iter()
        .map(|g| g["guild_id"].to_string())
        .collect::<Vec<_>>()
        .join(" ")
}

#[tokio::test]
async fn the_lists_search_suggest_and_rank_the_live_guilds() {
    const DAVE: u64 = 0xd;
    const ERIN: u64 = 0xe;
    let (old_mill, stone) = (0x4f6c_6420_4d69_6c6c, 0x53_746f_6e65);
    let node = FakeNode::start(1).await;
    node.with(|n| {
        let of = |id, name, data: &[u64]| event(Source::Guild, name, &[id], data);
        let set = |village, count| event(Source::Matchmaker, "CrownsSet", &[village], &[count]);
        n.mine(vec![vec![
            guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 0]),
            of(2, "GuildCreated", &[BOB, old_mill, EMBLEM, 2, 0, 100]),
            of(3, "GuildCreated", &[CAROL, stone, EMBLEM, 3, 5, 0]),
            of(4, "GuildCreated", &[DAVE, 0x4d_696c_6c73, EMBLEM, 1, 0, 0]),
        ]]);
        n.mine(vec![vec![
            set(ALICE, 50),
            set(BOB, 300),
            set(CAROL, 1000),
            set(DAVE, 200),
            guild("MemberJoined", &[ERIN, 1, ERIN]),
            of(4, "GuildDisbanded", &[]),
        ]]);
        // A week on, guild 2 changes its settings: the only guild active in the last week.
        n.time += 8 * 86_400;
        n.mine(vec![vec![of(2, "GuildSettingsChanged", &[EMBLEM, 2, 0, 100])]]);
        n.mine(vec![vec![]]);
    });
    let (mut indexer, file) = followed_with(&node, "lists", &["guild", "matchmaker"]).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    // The headers below the head are pruned (`Store::prune`): the activity is kept by time, not read from them.
    rusqlite::Connection::open(&file.0)
        .unwrap()
        .execute("DELETE FROM blocks WHERE number < (SELECT MAX(number) FROM blocks)", [])
        .unwrap();
    let list = |path: &str, typed: fn(&Value)| ids(&get(&indexer, &file, path, typed).unwrap());

    // The ranking by score: Stone 1000, Old Mill 300, The Mill 50 + 0 (Erin has no crowns). Dave's guild is disbanded.
    assert_eq!(list("/v1/guilds/ranking", typed!(GuildRankingAnswer)), "3 2 1");
    let place = get(&indexer, &file, "/v1/guilds/1/place", typed!(GuildPlaceAnswer)).unwrap();
    let place = json!([
        place["place"],
        place["guild"]["members"],
        place["guild"]["score"],
        place["guild"]["active"]
    ]);
    assert_eq!(place, json!([3, 2, 50, 0]));
    let two = get(&indexer, &file, "/v1/guilds/2/place", typed!(GuildPlaceAnswer)).unwrap();
    assert_eq!(
        (two["place"].clone(), two["guild"]["active"].clone()),
        (json!(2), json!(1))
    );

    // The search: by a word's start whatever the case, those it starts first; by tag ("#8" is 2); then the filters.
    for (query, found) in [
        ("q=mill", "1 2"),
        ("q=MILL", "1 2"),
        ("q=old", "2"),
        ("q=the+m", "1"),
        ("q=ill", ""),
        ("q=%238", "2"),
        ("q=%23zz", ""),
        ("", "3 2 1"),
        ("q=+&join_type=2", "2"),
        (&format!("meets={}", id(DAVE)), "2 1"),
        (&format!("q=mill&meets={}", id(ERIN)), "1"),
        ("min_members=2", "1"),
        ("max_members=1", "3 2"),
    ] {
        assert_eq!(
            list(&format!("/v1/guilds?{query}"), typed!(GuildSearchAnswer)),
            found,
            "{query}"
        );
    }

    // Suggestions: Dave (200 crowns) may apply to Old Mill (the most active) and The Mill, not Stone (Invite only);
    // Erin is in The Mill and under Old Mill's 100 crowns.
    let suggested = |player| format!("/v1/guilds/suggestions?player={}", id(player));
    assert_eq!(list(&suggested(DAVE), typed!(GuildSuggestionsAnswer)), "2 1");
    assert_eq!(list(&suggested(ERIN), typed!(GuildSuggestionsAnswer)), "");

    // "Mill Bay", created at the next block, is found by the index (first for "mill": its name starts with it); a reorg
    // that drops its block drops its keys.
    let bay = |n: &mut paved_chain::fake::Node| {
        n.mine(vec![vec![event(
            Source::Guild,
            "GuildCreated",
            &[5],
            &[0xf, 0x4d69_6c6c_2042_6179, EMBLEM, 1, 0, 0],
        )]])
    };
    node.with(bay);
    indexer.settle().await.unwrap();
    let search = |indexer: &Indexer, q: &str| ids(&get(indexer, &file, &format!("/v1/guilds?q={q}"), |_| ()).unwrap());
    assert_eq!(
        (search(&indexer, "mill"), search(&indexer, "bay")),
        ("5 1 2".into(), "5".into())
    );
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(
        (search(&indexer, "mill"), search(&indexer, "bay")),
        ("1 2".into(), "".into())
    );
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let keys: i64 = db
        .query_row("SELECT COUNT(*) FROM guild_words WHERE guild_id = 5", [], |r| r.get(0))
        .unwrap();
    assert_eq!(keys, 0);

    for case in
        "9/place 404, 4/place 404, ?join_type=4 400, ?meets=0x1 400, suggestions 400, ranking?x=1 400".split(", ")
    {
        let (path, code) = case.split_once(' ').unwrap();
        let got = get(
            &indexer,
            &file,
            &format!("/v1/guilds/{path}").replace("/?", "?"),
            |_| (),
        )
        .err();
        assert_eq!(got.map(|c| c.to_string()).as_deref(), Some(code), "{path}");
    }
}

#[tokio::test]
async fn a_broad_search_reads_its_candidates_by_chunks_until_the_list_is_full() {
    // 130 guilds "Guild1" to "Guild130", those past 100 by request: past the first chunk of candidates.
    let felt = |text: String| text.bytes().fold(0u64, |n, b| n << 8 | u64::from(b));
    let node = FakeNode::start(1).await;
    node.with(|n| {
        let created = |id: u64| {
            let (name, join) = (felt(format!("Guild{id}")), 1 + u64::from(id > 100));
            event(
                Source::Guild,
                "GuildCreated",
                &[id],
                &[0x1000 + id, name, EMBLEM, join, 0, 0],
            )
        };
        n.mine(vec![(1..=130).map(created).collect()]);
    });
    let (indexer, file) = followed(&node, "chunks").await;
    let ids = |query: &str| {
        let path = format!("/v1/guilds?{query}");
        let answer = get(&indexer, &file, &path, typed!(GuildSearchAnswer)).unwrap();
        let guilds = answer["guilds"].as_array().unwrap().clone();
        guilds
            .iter()
            .map(|g| g["guild_id"].as_i64().unwrap())
            .collect::<Vec<_>>()
    };
    assert_eq!(ids("q=guild"), (1..=30).collect::<Vec<_>>());
    assert_eq!(ids("q=guild&join_type=2"), (101..=130).collect::<Vec<_>>());
    assert_eq!(ids("q=guild12"), [12].into_iter().chain(120..130).collect::<Vec<_>>());
}
