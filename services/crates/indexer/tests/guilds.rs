//! The guilds (#1230, part 1): Guild's events through the fake node, the routes `/v1/guilds/{id}`, `/v1/guilds/{id}/log`
//! and `/v1/players/{id}/guild` after each change (as `Guild.guild` and `Guild.membership` would give it), a kick undone
//! by a reorg, the store's checks (each a halt) and the decoder's ranges.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::decode::check;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use paved_protocol::wire::indexer::{GuildAnswer, GuildLogAnswer, PlayerGuildAnswer};
use rusqlite::Connection;
use serde_json::{Value, json};

const ALICE: u64 = 0xa1;
const BOB: u64 = 0xb0b;
const CAROL: u64 = 0xca;
/// "The Mill" and "the mill", short strings.
const NAME: u64 = 0x5468_6520_4d69_6c6c;
const TAKEN: u64 = 0x7468_6520_6d69_6c6c;
/// Icon 3, colours 1, 2 and 4.
const EMBLEM: u64 = 0x0402_0103;

fn id(player: u64) -> String {
    format!("0x{player:064x}")
}

fn guild(name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Guild, name, &[1], data)
}

fn created(leader: u64, name: u64) -> FakeEvent {
    guild("GuildCreated", &[leader, name, EMBLEM, 1, 0, 0])
}

struct File(String);

impl Drop for File {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

async fn followed(node: &FakeNode, name: &str) -> (Indexer, File) {
    let path = std::env::temp_dir().join(format!("paved-guilds-{}-{name}.sqlite", std::process::id()));
    let file = File(path.to_string_lossy().into_owned());
    let scenario = json!({"options": {"depth": 1000, "contracts": ["guild"]}});
    let store = Store::open(&file.0, true).unwrap();
    let config = common::config(&scenario);
    let mut indexer = Indexer::new(
        common::chain(node, &scenario),
        store,
        &config,
        common::options(&scenario),
    )
    .unwrap();
    indexer.settle().await.unwrap();
    (indexer, file)
}

/// A check that an answer is its wire type's, field for field (`packages/chain/src/wire.ts` is generated from it).
macro_rules! wire {
    ($ty:ty) => {
        |whole: &Value| {
            let typed: $ty = serde_json::from_value(whole.clone()).unwrap();
            assert_eq!(&serde_json::to_value(typed).unwrap(), whole);
        }
    };
}

/// The rows of `path` at the served block, checked by `typed` beside an envelope.
fn get(indexer: &Indexer, file: &File, path: &str, typed: fn(&Value)) -> Value {
    let parts: Vec<&str> = path.split('/').collect();
    let read = match parts[2] {
        "guilds" => paved_indexer::guilds::route(&parts, ""),
        _ => paved_indexer::players::route(&parts, ""),
    };
    let db = Connection::open(&file.0).unwrap();
    let rows: Value =
        serde_json::from_str(&read.unwrap().unwrap()(&db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole.as_object_mut().unwrap().extend(rows.as_object().unwrap().clone());
    typed(&whole);
    rows
}

fn roster(indexer: &Indexer, file: &File) -> Vec<(String, u64)> {
    let answer = get(indexer, file, "/v1/guilds/1", wire!(GuildAnswer));
    let members = answer["members"].as_array().unwrap().iter();
    members
        .map(|m| (m["player_id"].as_str().unwrap().to_owned(), m["rank"].as_u64().unwrap()))
        .collect()
}

#[tokio::test]
async fn a_guild_s_life_is_served_at_each_block_and_a_reorg_undoes_a_kick() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![created(ALICE, NAME)]]);
        n.mine(vec![
            vec![guild("MemberJoined", &[BOB, 1, BOB])],
            vec![guild("MemberJoined", &[CAROL, 2, ALICE])],
            vec![
                guild("RankChanged", &[BOB, 1, ALICE]),
                guild("RankChanged", &[BOB, 2, ALICE]),
            ],
            vec![guild("GuildSettingsChanged", &[EMBLEM, 2, 5, 100])],
        ]);
    });
    let (mut indexer, file) = followed(&node, "life").await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let answer = get(&indexer, &file, "/v1/guilds/1", wire!(GuildAnswer));
    assert_eq!(answer["guild"]["name"], "The Mill");
    assert_eq!(answer["guild"]["leader"], id(ALICE));
    assert_eq!(answer["guild"]["members"], 3);
    assert_eq!(
        (
            answer["guild"]["join_type"].clone(),
            answer["guild"]["min_crowns"].clone()
        ),
        (json!(2), json!(100))
    );
    assert_eq!(roster(&indexer, &file), [(id(ALICE), 4), (id(BOB), 2), (id(CAROL), 0)]);
    let bob = get(
        &indexer,
        &file,
        &format!("/v1/players/{}/guild", id(BOB)),
        wire!(PlayerGuildAnswer),
    );
    assert_eq!(bob["membership"]["rank"], 2);
    assert_eq!(bob["membership"]["since_block"], 2);

    // The leader hands the guild to Bob, who kicks Carol: visible at the next served block.
    node.with(|n| {
        n.mine(vec![vec![guild("LeaderChanged", &[ALICE, BOB, 1])]]);
        n.mine(vec![vec![guild("MemberKicked", &[CAROL, BOB])]]);
    });
    indexer.settle().await.unwrap();
    assert_eq!(roster(&indexer, &file), [(id(BOB), 4), (id(ALICE), 3)]);
    let carol = format!("/v1/players/{}/guild", id(CAROL));
    assert_eq!(
        get(&indexer, &file, &carol, wire!(PlayerGuildAnswer))["membership"],
        Value::Null
    );
    let log = get(&indexer, &file, "/v1/guilds/1/log", wire!(GuildLogAnswer));
    let kinds: Vec<&str> = log["log"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| l["kind"].as_str().unwrap())
        .collect();
    assert_eq!(
        kinds,
        [
            "created", "joined", "joined", "promoted", "promoted", "settings", "leader", "kicked"
        ]
    );
    assert_eq!(log["log"][2]["actor"], id(ALICE));
    assert_eq!(
        log["log"][6],
        json!({"kind": "leader", "at": log["log"][6]["at"], "block": 3, "player": id(BOB),
        "actor": id(ALICE), "rank": null, "detail": 1})
    );

    // The kick's block is replaced by an empty one: Carol is a member again.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&indexer, &file), [(id(BOB), 4), (id(ALICE), 3), (id(CAROL), 0)]);
    assert_eq!(
        get(&indexer, &file, &carol, wire!(PlayerGuildAnswer))["membership"]["guild_id"],
        1
    );
}

#[tokio::test]
async fn a_leader_alone_disbands_on_an_invitation_and_the_name_is_free_again() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![
            vec![created(ALICE, NAME)],
            vec![event(
                Source::Guild,
                "GuildCreated",
                &[2],
                &[BOB, 0x4f74686572, 0, 3, 0, 0],
            )],
        ]);
        // Alice accepts Bob's invitation: her guild is disbanded in the same call.
        n.mine(vec![vec![
            event(Source::Guild, "GuildDisbanded", &[1], &[]),
            event(Source::Guild, "MemberJoined", &[2], &[ALICE, 3, BOB]),
        ]]);
        n.mine(vec![vec![event(
            Source::Guild,
            "GuildCreated",
            &[3],
            &[CAROL, NAME, 0, 1, 0, 0],
        )]]);
    });
    let (indexer, file) = followed(&node, "disband").await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let alice = get(
        &indexer,
        &file,
        &format!("/v1/players/{}/guild", id(ALICE)),
        wire!(PlayerGuildAnswer),
    );
    assert_eq!(
        (
            alice["membership"]["guild_id"].clone(),
            alice["membership"]["name"].clone()
        ),
        (json!(2), json!("Other"))
    );
    let read = paved_indexer::guilds::route(&["", "v1", "guilds", "1"], "")
        .unwrap()
        .unwrap();
    let db = Connection::open(&file.0).unwrap();
    assert!(
        read(&db, indexer.served.as_ref().unwrap(), None).is_err(),
        "a disbanded guild is not found"
    );
    let log = get(&indexer, &file, "/v1/guilds/1/log", wire!(GuildLogAnswer));
    assert_eq!(log["log"][1]["kind"], "disbanded");
}

/// Each event the contract would refuse halts the indexer, with its reason.
#[tokio::test]
async fn an_event_the_contract_refuses_halts() {
    let cases: Vec<(&str, Vec<FakeEvent>, &str)> = vec![
        (
            "member",
            vec![guild("RankChanged", &[BOB, 1, ALICE])],
            "is not a member",
        ),
        (
            "taken",
            vec![event(Source::Guild, "GuildCreated", &[2], &[BOB, TAKEN, 0, 1, 0, 0])],
            "is guild 1's",
        ),
        (
            "twice",
            vec![guild("MemberJoined", &[ALICE, 1, ALICE])],
            "is in guild 1",
        ),
        (
            "leader",
            vec![guild("MemberJoined", &[BOB, 1, BOB]), guild("MemberLeft", &[ALICE])],
            "may not remove",
        ),
        (
            "rank",
            vec![
                guild("MemberJoined", &[BOB, 2, ALICE]),
                guild("RankChanged", &[BOB, 2, ALICE]),
            ],
            "may not move",
        ),
        (
            "missing",
            vec![event(Source::Guild, "MemberJoined", &[7], &[BOB, 1, BOB])],
            "no such guild",
        ),
    ];
    for (name, events, reason) in cases {
        let node = FakeNode::start(1).await;
        node.with(|n| {
            n.mine(vec![vec![created(ALICE, NAME)]]);
            n.mine(vec![events]);
        });
        let (indexer, _file) = followed(&node, name).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(reason), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_refuses_a_name_settings_and_ranks_outside_the_contract_s() {
    let hex = |v: &[u64]| v.iter().map(|n| format!("{n:#x}")).collect::<Vec<_>>();
    let refused = |event: Indexed, key: u64, data: &[u64]| {
        let keys = [vec![event.selector().to_owned()], hex(&[key])].concat();
        check(event, &keys, &hex(data)).is_err()
    };
    assert!(!refused(
        Indexed::GuildCreated,
        1,
        &[ALICE, NAME, EMBLEM, 1, 20, 10_000]
    ));
    assert!(
        refused(Indexed::GuildCreated, 0, &[ALICE, NAME, EMBLEM, 1, 0, 0]),
        "guild id 0"
    );
    assert!(
        refused(Indexed::GuildCreated, 1, &[ALICE, 0x6162, EMBLEM, 1, 0, 0]),
        "two letters"
    );
    assert!(
        refused(Indexed::GuildCreated, 1, &[ALICE, 0x61_20_20_62_63, EMBLEM, 1, 0, 0]),
        "two spaces"
    );
    assert!(
        refused(Indexed::GuildCreated, 1, &[ALICE, 0x61_2d_62_63, EMBLEM, 1, 0, 0]),
        "a hyphen"
    );
    assert!(refused(Indexed::GuildSettingsChanged, 1, &[24, 1, 0, 0]), "icon 24");
    assert!(
        refused(Indexed::GuildSettingsChanged, 1, &[0x1200_0000, 1, 0, 0]),
        "colour 18"
    );
    assert!(refused(Indexed::GuildSettingsChanged, 1, &[0, 4, 0, 0]), "join type 4");
    assert!(refused(Indexed::GuildSettingsChanged, 1, &[0, 1, 21, 0]), "level 21");
    assert!(refused(Indexed::MemberJoined, 1, &[BOB, 0, BOB]), "via 0");
    assert!(refused(Indexed::RankChanged, 1, &[BOB, 4, ALICE]), "rank Leader");
    assert!(refused(Indexed::LeaderChanged, 1, &[ALICE, BOB, 3]), "cause 3");
}
