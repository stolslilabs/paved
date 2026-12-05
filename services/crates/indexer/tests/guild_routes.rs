//! The guilds' routes (#1230, part 1b): `/v1/guilds/{id}`, `/v1/guilds/{id}/log` and `/v1/players/{id}/guild` after
//! Guild's events through the fake node, each answer its generated wire type's; a kick undone by a reorg, a disband.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{GuildAnswer, GuildLogAnswer, PlayerGuildAnswer};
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
    let path = std::env::temp_dir().join(format!("paved-guild-routes-{}-{name}", std::process::id()));
    let file = File(path.display().to_string());
    let s = json!({"options": {"depth": 1000, "contracts": ["guild"]}});
    let store = Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(common::chain(node, &s), store, &common::config(&s), common::options(&s)).unwrap();
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    (indexer, file)
}

/// `path`'s answer at the served block (Err: its status), with its envelope, after the check `typed`.
fn get(indexer: &Indexer, file: &File, path: &str, typed: fn(&Value)) -> Result<Value, u16> {
    let parts: Vec<&str> = path.split('/').collect();
    let read = match parts[2] {
        "players" => paved_indexer::players::route(&parts, ""),
        _ => paved_indexer::guild_routes::route(&parts, ""),
    };
    let read = read.map_err(|_| 400u16)?.ok_or(404u16)?;
    let db = rusqlite::Connection::open(&file.0).unwrap();
    let rows = read(&db, indexer.served.as_ref().unwrap(), None).map_err(|_| 404u16)?;
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(
        serde_json::from_str::<Value>(&rows)
            .unwrap()
            .as_object()
            .unwrap()
            .clone(),
    );
    typed(&whole);
    Ok(whole)
}

/// The guild's members, `player rank` (a player as its last hex digits), and its card's leader and member count.
fn roster(indexer: &Indexer, file: &File) -> (Vec<String>, String) {
    let a = get(indexer, file, "/v1/guilds/1", typed!(GuildAnswer)).unwrap();
    let short = |v: &Value| {
        v.as_str()
            .unwrap()
            .trim_start_matches("0x")
            .trim_start_matches('0')
            .to_owned()
    };
    let members = a["members"].as_array().unwrap();
    let rows = members
        .iter()
        .map(|m| format!("{} {}", short(&m["player_id"]), m["rank"]))
        .collect();
    (
        rows,
        format!("{} {}", short(&a["guild"]["leader"]), a["guild"]["members"]),
    )
}

/// The log's lines, `kind block rank detail`.
fn log(indexer: &Indexer, file: &File) -> Vec<String> {
    let a = get(indexer, file, "/v1/guilds/1/log", typed!(GuildLogAnswer)).unwrap();
    let line = |l: &Value| {
        format!(
            "{} {} {} {}",
            l["kind"].as_str().unwrap(),
            l["block"],
            l["rank"],
            l["detail"]
        )
    };
    a["log"].as_array().unwrap().iter().map(line).collect()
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
    assert_eq!(
        roster(&indexer, &file),
        (vec!["a1 4".into(), "b0b 1".into(), "ca 0".into()], "a1 3".into())
    );
    let card = get(&indexer, &file, "/v1/guilds/1", typed!(GuildAnswer)).unwrap()["guild"].clone();
    assert_eq!(card["name"], "The Mill");
    assert_eq!(
        [&card["join_type"], &card["min_level"], &card["min_crowns"]],
        [2, 5, 100]
    );
    let bob = membership(&indexer, &file, BOB);
    assert_eq!(
        [&bob["guild_id"], &bob["rank"], &bob["since_block"], &bob["emblem"]],
        [1, 1, 3, EMBLEM]
    );
    assert_eq!(membership(&indexer, &file, 0xdead), Value::Null);
    let lines = [
        "created 1 null null",
        "joined 2 null 1",
        "joined 2 null 3",
        "promoted 3 1 null",
        "promoted 3 2 null",
        "demoted 3 1 null",
        "settings 4 null null",
    ];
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
    assert_eq!(
        roster(&indexer, &file),
        (vec!["b0b 4".into(), "a1 3".into()], "b0b 2".into())
    );
    assert_eq!(membership(&indexer, &file, CAROL), Value::Null);
    assert_eq!(log(&indexer, &file)[9..], ["leader 5 null 1", "kicked 6 null null"]);

    // The kick's block is replaced by an empty one: Carol is a member again, the kick is out of the log.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(membership(&indexer, &file, CAROL)["since_block"], 2);
    assert_eq!(log(&indexer, &file).len(), 10);
}

#[tokio::test]
async fn a_disbanded_guild_is_not_found_but_its_log_is_and_the_ids_are_checked() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 0])]]);
        n.mine(vec![vec![guild("GuildDisbanded", &[])]]);
    });
    let (indexer, file) = followed(&node, "disband").await;
    assert_eq!(get(&indexer, &file, "/v1/guilds/1", typed!(GuildAnswer)), Err(404));
    assert_eq!(membership(&indexer, &file, ALICE), Value::Null);
    assert_eq!(log(&indexer, &file), ["created 1 null null", "disbanded 2 null null"]);
    assert_eq!(
        get(&indexer, &file, "/v1/guilds/2/log", typed!(GuildLogAnswer)),
        Err(404)
    );
    for bad in ["/v1/guilds/0", "/v1/guilds/x", "/v1/guilds/4294967296"] {
        assert_eq!(get(&indexer, &file, bad, typed!(GuildAnswer)), Err(400), "{bad}");
    }
    assert_eq!(
        get(&indexer, &file, "/v1/guilds/1/members", typed!(GuildAnswer)),
        Err(404)
    );
}
