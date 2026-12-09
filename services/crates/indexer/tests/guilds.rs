//! The guilds (#1230, part 1a): Guild's events through the fake node into the tables of `guilds.sql` (the guilds, their
//! settings, the memberships), a kick undone by a reorg, the store's checks (each a halt) and the decoder's ranges; the
//! Matchmaker's crowns (`crowns.sql`, part 1a'') and the joins they gate.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::collections::BTreeMap;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::decode::check;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use serde_json::{Value, json};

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

/// A Matchmaker event of `village` (`CrownsSet`: its count; `CrownsHeld`: the hold, then the count after it).
fn crowns(name: &str, village: u64, data: &[u64]) -> FakeEvent {
    event(Source::Matchmaker, name, &[village], data)
}

async fn followed(node: &FakeNode) -> Indexer {
    followed_with(node, &["guild", "matchmaker"]).await
}

async fn followed_with(node: &FakeNode, contracts: &[&str]) -> Indexer {
    let scenario = json!({"options": {"depth": 1000, "contracts": contracts}});
    let (chain, options) = (common::chain(node, &scenario), common::options(&scenario));
    let store = Store::open(":memory:", false).unwrap();
    let mut indexer = Indexer::new(chain, store, &common::config(&scenario), options).unwrap();
    indexer.settle().await.unwrap();
    indexer
}

/// A value as a test reads it: a player as its last hex digits, null as `-`.
fn short(value: &Value) -> String {
    match value {
        Value::String(s) => s.trim_start_matches("0x").trim_start_matches('0').to_owned(),
        Value::Null => "-".into(),
        other => other.to_string(),
    }
}

/// A table's rows, in the dump's order, each its `columns` joined by a space.
fn rows(indexer: &Indexer, table: &str, columns: &[&str]) -> Vec<String> {
    let dump = indexer.store().dump().unwrap();
    let line = |row: &Value| columns.iter().map(|c| short(&row[*c])).collect::<Vec<_>>().join(" ");
    dump[table].as_array().unwrap().iter().map(line).collect()
}

/// Each player's membership now, `guild rank block`: their last row (the dump orders them by player, then position).
fn memberships(indexer: &Indexer) -> BTreeMap<String, String> {
    let rows = rows(indexer, "guild_members", &["player_id", "guild_id", "rank", "block"]);
    let split = |row: String| row.split_once(' ').map(|(p, m)| (p.to_owned(), m.to_owned())).unwrap();
    rows.into_iter().map(split).collect()
}

/// Guild `id`'s members now, `player rank`, by player.
fn roster(indexer: &Indexer, id: &str) -> Vec<String> {
    let members = memberships(indexer)
        .into_iter()
        .filter(|(_, m)| m.split(' ').next() == Some(id));
    members
        .map(|(p, m)| format!("{p} {}", m.split(' ').nth(1).unwrap()))
        .collect()
}

#[tokio::test]
async fn a_guild_s_life_is_kept_by_block_and_a_reorg_undoes_a_kick() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        // Level 2 to join: Bob has it (his last XpGained), Carol, invited, needs none.
        let xp = event(Source::Account, "XpGained", &[BOB], &[3, 100, 100, 2]);
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 2, 0]), xp]]);
        n.mine(vec![
            vec![guild("MemberJoined", &[BOB, 1, BOB])],
            vec![guild("MemberJoined", &[CAROL, 3, ALICE])],
            vec![
                guild("RankChanged", &[BOB, 1, ALICE]),
                guild("RankChanged", &[BOB, 2, ALICE]),
            ],
            vec![guild("GuildSettingsChanged", &[EMBLEM, 2, 5, 100])],
        ]);
    });
    let mut indexer = followed(&node).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(rows(&indexer, "guilds", &["name", "disbanded_block"]), ["The Mill -"]);
    assert_eq!(roster(&indexer, "1"), ["a1 4", "b0b 2", "ca 0"]);
    assert_eq!(memberships(&indexer)["b0b"], "1 2 2");
    let settings = rows(&indexer, "guild_settings", &["join_type", "min_level", "min_crowns"]);
    assert_eq!(settings.last().unwrap(), "2 5 100");

    // The leader hands the guild to Bob, who kicks Carol: each at its own block.
    node.with(|n| {
        n.mine(vec![vec![guild("LeaderChanged", &[ALICE, BOB, 1])]]);
        n.mine(vec![vec![guild("MemberKicked", &[CAROL, BOB])]]);
    });
    indexer.settle().await.unwrap();
    assert_eq!(roster(&indexer, "1"), ["a1 3", "b0b 4"]);
    assert_eq!(memberships(&indexer)["ca"], "0 0 4");

    // The kick's block is replaced by an empty one: Carol is a member again.
    node.with(|n| n.reorg(1, vec![vec![]], false));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&indexer, "1"), ["a1 3", "b0b 4", "ca 0"]);
    assert_eq!(memberships(&indexer)["ca"], "1 0 2");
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
    let indexer = followed(&node).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&indexer, "2"), ["a1 0", "b0b 4"]);
    let guilds = rows(&indexer, "guilds", &["guild_id", "name", "disbanded_block"]);
    assert_eq!(guilds, ["1 The Mill 2", "2 Other -", "3 The Mill -"]);
}

#[tokio::test]
async fn the_crowns_are_each_village_s_count_and_gate_an_open_join_or_an_accepted_request() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        // Bob beats Carol (120 and 30 after it), then 20 of his are held by his next attack: his count is 100.
        let settled = event(
            Source::Matchmaker,
            "CrownsSettled",
            &[BOB, CAROL],
            &[3, 25, 5, 25, 25, 120, 30],
        );
        n.mine(vec![vec![
            guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 100]),
            settled,
        ]]);
        n.mine(vec![vec![crowns("CrownsHeld", BOB, &[20, 100])]]);
        // Bob joins at 100; Carol, at 30, is invited (no requirement).
        n.mine(vec![
            vec![guild("MemberJoined", &[BOB, 1, BOB])],
            vec![guild("MemberJoined", &[CAROL, 3, ALICE])],
        ]);
    });
    let mut indexer = followed(&node).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&indexer, "1"), ["a1 4", "b0b 0", "ca 0"]);
    let counts = rows(&indexer, "crowns", &["player_id", "block", "crowns"]);
    assert_eq!(counts, ["ca 1 30", "b0b 1 120", "b0b 2 100"]);

    // The hold's block and the joins' are replaced by a count set to 120, then Bob's join alone.
    node.with(|n| {
        n.reorg(2, vec![vec![vec![crowns("CrownsSet", BOB, &[120])]]], false);
        n.mine(vec![vec![guild("MemberJoined", &[BOB, 1, BOB])]]);
    });
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let counts = rows(&indexer, "crowns", &["player_id", "block", "crowns"]);
    assert_eq!(counts, ["ca 1 30", "b0b 1 120", "b0b 2 120"]);
    assert_eq!(roster(&indexer, "1"), ["a1 4", "b0b 0"]);

    // A deployment without the Matchmaker cannot tell a joiner's crowns: they are not checked.
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 100])]]);
        n.mine(vec![vec![guild("MemberJoined", &[BOB, 1, BOB])]]);
    });
    let indexer = followed_with(&node, &["guild"]).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&indexer, "1"), ["a1 4", "b0b 0"]);
}

#[tokio::test]
async fn a_season_s_end_resets_the_crowns_a_join_reads() {
    // Season 1 from spring 2027 (`leagues.cairo`'s table), season 2 from its summer.
    const SPRING: u64 = 1_805_574_281;
    const SUMMER: u64 = 1_813_587_050;
    const DAVE: u64 = 0xd;
    let set = |village, count| crowns("CrownsSet", village, &[count]);
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.time = SPRING - 1000;
        n.mine(vec![vec![event(Source::Matchmaker, "SeasonClockSet", &[], &[SPRING])]]);
        n.time = SPRING + 10;
        let guild_6000 = guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 6000]);
        n.mine(vec![vec![
            guild_6000,
            set(BOB, 7000),
            set(CAROL, 7000),
            set(DAVE, 7000),
        ]]);
        n.mine(vec![vec![guild("MemberJoined", &[BOB, 1, BOB])]]);
        // In season 2, Carol is rolled by a set (to 6500) and joins; Dave, not rolled since season 1, is not.
        n.time = SUMMER + 10;
        n.mine(vec![vec![set(CAROL, 6500), guild("MemberJoined", &[CAROL, 1, CAROL])]]);
    });
    let mut indexer = followed(&node).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    assert_eq!(roster(&indexer, "1"), ["a1 4", "b0b 0", "ca 0"]);
    node.with(|n| n.mine(vec![vec![guild("MemberJoined", &[DAVE, 1, DAVE])]]));
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Halted);
    assert!(
        indexer.reason.contains("has 5000 crowns, under the guild's 6000"),
        "{}",
        indexer.reason
    );
}

/// Each event the contract would refuse halts the indexer, with its reason.
#[tokio::test]
async fn an_event_the_contract_refuses_halts() {
    let join = |player, via, by| guild("MemberJoined", &[player, via, by]);
    let set = |join_type, level, crowns| guild("GuildSettingsChanged", &[EMBLEM, join_type, level, crowns]);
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
        ("twice", vec![join(ALICE, 1, ALICE)], "is in guild 1"),
        (
            "leader",
            vec![join(BOB, 1, BOB), guild("MemberLeft", &[ALICE])],
            "may not remove",
        ),
        (
            "rank",
            vec![join(BOB, 2, ALICE), guild("RankChanged", &[BOB, 2, ALICE])],
            "may not move",
        ),
        ("missing", vec![of(7, "MemberJoined", &[BOB, 1, BOB])], "no such guild"),
        (
            "level",
            vec![set(1, 2, 0), join(BOB, 1, BOB)],
            "is level 1, under the guild's 2",
        ),
        ("invite only", vec![set(3, 0, 0), join(BOB, 1, BOB)], "may not let"),
        (
            "no crowns",
            vec![set(1, 0, 100), join(BOB, 1, BOB)],
            "has 0 crowns, under the guild's 100",
        ),
        (
            "crowns held",
            vec![
                crowns("CrownsSet", BOB, &[120]),
                crowns("CrownsHeld", BOB, &[30, 90]),
                set(2, 0, 100),
                join(BOB, 2, ALICE),
            ],
            "has 90 crowns, under the guild's 100",
        ),
    ];
    for (name, events, reason) in cases {
        let node = FakeNode::start(1).await;
        node.with(|n| {
            n.mine(vec![vec![created(ALICE, NAME)]]);
            n.mine(vec![events]);
        });
        let indexer = followed(&node).await;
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
