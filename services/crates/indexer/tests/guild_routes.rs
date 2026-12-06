//! The guilds' routes (#1230, part 1b): `/v1/guilds/{id}`, `/v1/guilds/{id}/log` and `/v1/players/{id}/guild` after
//! Guild's events through the fake node, each answer its generated wire type's; a kick undone by a reorg, a disband.
//! Then the search (part 2) on its write-time index, with the Matchmaker's crowns.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{GuildAnswer, GuildLogAnswer, GuildSearchAnswer, PlayerGuildAnswer};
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
    let a = get(indexer, file, "/v1/guilds/1/log", typed!(GuildLogAnswer)).unwrap();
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
async fn the_search_reads_the_index_and_filters_the_live_guilds() {
    const DAVE: u64 = 0xd;
    const ERIN: u64 = 0xe;
    let of = |id, name, data: &[u64]| event(Source::Guild, name, &[id], data);
    let created =
        |id, leader, name, join, level, crowns| of(id, "GuildCreated", &[leader, name, EMBLEM, join, level, crowns]);
    let set = |village, count| event(Source::Matchmaker, "CrownsSet", &[village], &[count]);
    let node = FakeNode::start(1).await;
    node.with(|n| {
        // The Mill, Old Mill (by request, 100 crowns), Stone (invite only, level 5), Mills (disbanded).
        let (old_mill, stone, mills) = (0x4f6c_6420_4d69_6c6c, 0x53_746f_6e65, 0x4d_696c_6c73);
        let (mill, old) = (created(1, ALICE, NAME, 1, 0, 0), created(2, BOB, old_mill, 2, 0, 100));
        n.mine(vec![vec![
            mill,
            old,
            created(3, CAROL, stone, 3, 5, 0),
            created(4, DAVE, mills, 1, 0, 0),
        ]]);
        let (join, disband) = (guild("MemberJoined", &[ERIN, 1, ERIN]), of(4, "GuildDisbanded", &[]));
        n.mine(vec![vec![
            set(ALICE, 50),
            set(BOB, 300),
            set(CAROL, 1000),
            set(DAVE, 200),
            join,
            disband,
        ]]);
    });
    let (mut indexer, file) = followed_with(&node, "search", &["guild", "matchmaker"]).await;
    let search = |indexer: &Indexer, query: &str| {
        let answer = get(
            indexer,
            &file,
            &format!("/v1/guilds?{query}"),
            typed!(GuildSearchAnswer),
        )
        .unwrap();
        let row = |g: &Value| format!("{}:{}:{}", g["guild_id"], g["members"], g["score"]);
        answer["guilds"]
            .as_array()
            .unwrap()
            .iter()
            .map(row)
            .collect::<Vec<_>>()
            .join(" ")
    };
    // An empty query: every live guild by score (Erin, in The Mill, has no crowns); then by a word's start whatever the
    // case, those it starts first; by tag ("#8" is 2); then the filters (Dave: level 1, 200 crowns; Erin: none).
    let (dave, erin) = (id(DAVE), id(ERIN));
    let (meets_dave, mill_erin) = (format!("meets={dave}"), format!("q=mill&meets={erin}"));
    for (query, found) in [
        ("", "3:1:1000 2:1:300 1:2:50"),
        ("q=mill", "1:2:50 2:1:300"),
        ("q=MILL", "1:2:50 2:1:300"),
        ("q=old", "2:1:300"),
        ("q=the+m", "1:2:50"),
        ("q=ill", ""),
        ("q=%238", "2:1:300"),
        ("q=%23zz", ""),
        ("q=+&join_type=2", "2:1:300"),
        (&meets_dave, "2:1:300 1:2:50"),
        (&mill_erin, "1:2:50"),
        ("min_members=2", "1:2:50"),
        ("max_members=1", "3:1:1000 2:1:300"),
    ] {
        assert_eq!(search(&indexer, query), found, "{query}");
    }

    // "Mill Bay", created at the next block, is found by the index, first for "mill" (its name starts with it); a reorg
    // that drops its block drops its keys.
    node.with(|n| n.mine(vec![vec![created(5, 0xf, 0x4d69_6c6c_2042_6179, 1, 0, 0)]]));
    indexer.settle().await.unwrap();
    let found = |indexer: &Indexer| [search(indexer, "q=mill"), search(indexer, "q=bay")].join(" | ");
    assert_eq!(found(&indexer), "5:1:0 1:2:50 2:1:300 | 5:1:0");
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(found(&indexer), "1:2:50 2:1:300 | ");
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let keys = "SELECT COUNT(*) FROM guild_words WHERE guild_id = 5";
    assert_eq!(db.query_row(keys, [], |r| r.get::<_, i64>(0)).unwrap(), 0);

    for case in "join_type=4 400, meets=0x1 400, min_members=51 400, x=1 400".split(", ") {
        let (query, code) = case.split_once(' ').unwrap();
        let got = get(&indexer, &file, &format!("/v1/guilds?{query}"), |_| ()).err();
        assert_eq!(got.map(|c| c.to_string()).as_deref(), Some(code), "{query}");
    }
}

#[tokio::test]
async fn a_broad_search_reads_its_candidates_by_chunks_until_the_list_is_full() {
    // 130 guilds "Guild1" to "Guild130", those past 100 by request: past the first chunk of candidates.
    let felt = |text: String| text.bytes().fold(0u64, |n, b| n << 8 | u64::from(b));
    let node = FakeNode::start(1).await;
    node.with(|n| {
        let created = |id: u64| {
            let data = [
                0x1000 + id,
                felt(format!("Guild{id}")),
                EMBLEM,
                1 + u64::from(id > 100),
                0,
                0,
            ];
            event(Source::Guild, "GuildCreated", &[id], &data)
        };
        n.mine(vec![(1..=130).map(created).collect()]);
    });
    let (indexer, file) = followed(&node, "chunks").await;
    let ids = |query: &str| {
        let answer = get(
            &indexer,
            &file,
            &format!("/v1/guilds?{query}"),
            typed!(GuildSearchAnswer),
        )
        .unwrap();
        let guilds = answer["guilds"]
            .as_array()
            .unwrap()
            .iter()
            .map(|g| g["guild_id"].as_i64().unwrap());
        guilds.collect::<Vec<_>>()
    };
    assert_eq!(ids("q=guild"), (1..=30).collect::<Vec<_>>());
    assert_eq!(ids("q=guild&join_type=2"), (101..=130).collect::<Vec<_>>());
    assert_eq!(
        ids("q=guild12"),
        vec![12, 120, 121, 122, 123, 124, 125, 126, 127, 128, 129]
    );
}
