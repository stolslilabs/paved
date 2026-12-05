//! The guilds (#1230, part 1a): Guild's events through the fake node into the tables of `guilds.sql` (the guilds, their
//! settings, the memberships), a kick undone by a reorg, the store's checks (each a halt) and the decoder's ranges.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::decode::check;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use rusqlite::Connection;
use rusqlite::types::Value;
use serde_json::json;

const ALICE: u64 = 0xa1;
const BOB: u64 = 0xb0b;
const CAROL: u64 = 0xca;
/// "The Mill" and "the mill", short strings.
const NAME: u64 = 0x5468_6520_4d69_6c6c;
const TAKEN: u64 = 0x7468_6520_6d69_6c6c;
/// Icon 3, colours 1, 2 and 4.
const EMBLEM: u64 = 0x0402_0103;

/// A guild's event, of guild `id`.
fn of(id: u64, name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Guild, name, &[id], data)
}

fn guild(name: &str, data: &[u64]) -> FakeEvent {
    of(1, name, data)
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
    let (chain, options) = (common::chain(node, &scenario), common::options(&scenario));
    let store = Store::open(&file.0, true).unwrap();
    let mut indexer = Indexer::new(chain, store, &common::config(&scenario), options).unwrap();
    indexer.settle().await.unwrap();
    (indexer, file)
}

/// The rows of `sql`, each its columns joined by a space (a player as its last hex digits, null as `-`).
fn rows(file: &File, sql: &str) -> Vec<String> {
    let db = Connection::open(&file.0).unwrap();
    let mut statement = db.prepare(sql).unwrap();
    let width = statement.column_count();
    let text = |value: Value| match value {
        Value::Integer(n) => n.to_string(),
        Value::Text(t) => t.trim_start_matches("0x").trim_start_matches('0').to_owned(),
        _ => "-".into(),
    };
    let row = |r: &rusqlite::Row| {
        (0..width)
            .map(|c| r.get(c).map(text))
            .collect::<rusqlite::Result<Vec<_>>>()
    };
    let all = statement.query_map([], |r| Ok(row(r)?.join(" "))).unwrap();
    all.collect::<rusqlite::Result<_>>().unwrap()
}

/// Guild `id`'s members at the tip (each player whose last row names it): player and rank, by rank, then by joining.
fn roster(file: &File, id: u64) -> Vec<String> {
    rows(
        file,
        &format!(
            "SELECT player_id, rank FROM guild_members m WHERE guild_id = {id} AND NOT EXISTS (SELECT 1 FROM guild_members
               l WHERE l.player_id = m.player_id AND (l.block, l.tx, l.idx) > (m.block, m.tx, m.idx))
             ORDER BY rank DESC, joined_time, block, tx, idx"
        ),
    )
}

/// A player's last membership row: their guild (0: none) and its block.
fn membership(file: &File, player: u64) -> Vec<String> {
    let sql =
        "SELECT guild_id, block FROM guild_members WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    rows(file, &sql.replace("?1", &format!("'0x{player:064x}'")))
}

#[tokio::test]
async fn a_guild_s_life_is_kept_by_block_and_a_reorg_undoes_a_kick() {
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
    assert_eq!(rows(&file, "SELECT name, disbanded_block FROM guilds"), ["The Mill -"]);
    assert_eq!(roster(&file, 1), ["a1 4", "b0b 2", "ca 0"]);
    assert_eq!(membership(&file, BOB), ["1 2"]);
    let settings = "SELECT join_type, min_level, min_crowns FROM guild_settings ORDER BY block DESC, tx DESC LIMIT 1";
    assert_eq!(rows(&file, settings), ["2 5 100"]);

    // The leader hands the guild to Bob, who kicks Carol: each at its own block.
    node.with(|n| {
        n.mine(vec![vec![guild("LeaderChanged", &[ALICE, BOB, 1])]]);
        n.mine(vec![vec![guild("MemberKicked", &[CAROL, BOB])]]);
    });
    indexer.settle().await.unwrap();
    assert_eq!(roster(&file, 1), ["b0b 4", "a1 3"]);
    assert_eq!(membership(&file, CAROL), ["0 4"]);

    // The kick's block is replaced by an empty one: Carol is a member again.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&file, 1), ["b0b 4", "a1 3", "ca 0"]);
    assert_eq!(membership(&file, CAROL), ["1 2"]);
}

#[tokio::test]
async fn a_leader_alone_disbands_on_an_invitation_and_the_name_is_free_again() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![
            vec![created(ALICE, NAME)],
            vec![of(2, "GuildCreated", &[BOB, 0x4f74686572, 0, 3, 0, 0])],
        ]);
        // Alice accepts Bob's invitation: her guild is disbanded in the same call.
        n.mine(vec![vec![
            guild("GuildDisbanded", &[]),
            of(2, "MemberJoined", &[ALICE, 3, BOB]),
        ]]);
        n.mine(vec![vec![of(3, "GuildCreated", &[CAROL, NAME, 0, 1, 0, 0])]]);
    });
    let (indexer, file) = followed(&node, "disband").await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&file, 2), ["b0b 4", "a1 0"]);
    let guilds = "SELECT guild_id, name, disbanded_block FROM guilds ORDER BY guild_id";
    assert_eq!(rows(&file, guilds), ["1 The Mill 2", "2 Other -", "3 The Mill -"]);
}

/// An open join needs the guild's level (Bob's last XpGained, level 2); an invitation does not (Carol, no XP).
#[tokio::test]
async fn an_open_join_meets_the_guild_s_level_and_an_invitation_skips_it() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![
            guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 2, 0]),
            event(Source::Account, "XpGained", &[BOB], &[3, 100, 100, 2]),
        ]]);
        n.mine(vec![vec![
            guild("MemberJoined", &[BOB, 1, BOB]),
            guild("MemberJoined", &[CAROL, 3, ALICE]),
        ]]);
    });
    let (indexer, file) = followed(&node, "level").await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&file, 1), ["a1 4", "b0b 0", "ca 0"]);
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
            vec![of(2, "GuildCreated", &[BOB, TAKEN, 0, 1, 0, 0])],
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
        ("missing", vec![of(7, "MemberJoined", &[BOB, 1, BOB])], "no such guild"),
        (
            "level",
            vec![
                guild("GuildSettingsChanged", &[EMBLEM, 1, 2, 0]),
                guild("MemberJoined", &[BOB, 1, BOB]),
            ],
            "is level 1, under the guild's 2",
        ),
        (
            "invite only",
            vec![
                guild("GuildSettingsChanged", &[EMBLEM, 3, 0, 0]),
                guild("MemberJoined", &[BOB, 1, BOB]),
            ],
            "may not let",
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
    use Indexed::*;
    let hex = |v: &[u64]| v.iter().map(|n| format!("{n:#x}")).collect::<Vec<_>>();
    let refused = |event: Indexed, key: u64, data: &[u64]| {
        let keys = [vec![event.selector().to_owned()], hex(&[key])].concat();
        check(event, &keys, &hex(data)).is_err()
    };
    assert!(!refused(GuildCreated, 1, &[ALICE, NAME, EMBLEM, 1, 20, 10_000]));
    let cases: [(&str, Indexed, u64, &[u64]); 12] = [
        ("guild id 0", GuildCreated, 0, &[ALICE, NAME, EMBLEM, 1, 0, 0]),
        ("two letters", GuildCreated, 1, &[ALICE, 0x6162, EMBLEM, 1, 0, 0]),
        (
            "two spaces",
            GuildCreated,
            1,
            &[ALICE, 0x61_20_20_62_63, EMBLEM, 1, 0, 0],
        ),
        ("a hyphen", GuildCreated, 1, &[ALICE, 0x61_2d_62_63, EMBLEM, 1, 0, 0]),
        ("icon 24", GuildSettingsChanged, 1, &[24, 1, 0, 0]),
        ("colour 18", GuildSettingsChanged, 1, &[0x1200_0000, 1, 0, 0]),
        ("join type 4", GuildSettingsChanged, 1, &[0, 4, 0, 0]),
        ("level 21", GuildSettingsChanged, 1, &[0, 1, 21, 0]),
        ("crowns 10,001", GuildSettingsChanged, 1, &[0, 1, 0, 10_001]),
        ("via 0", MemberJoined, 1, &[BOB, 0, BOB]),
        ("rank Leader", RankChanged, 1, &[BOB, 4, ALICE]),
        ("cause 3", LeaderChanged, 1, &[ALICE, BOB, 3]),
    ];
    for (why, event, key, data) in cases {
        assert!(refused(event, key, data), "{why}");
    }
}
