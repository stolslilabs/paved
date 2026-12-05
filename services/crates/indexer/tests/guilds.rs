//! The guilds (#1230, part 1a): Guild's events read through the fake node, decoded and kept in `events` (their tables
//! come in part 1a'), and the decoder's ranges.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::fake::{FakeEvent, FakeNode, event};
use paved_indexer::decode::check;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::store::Store;
use serde_json::json;

const ALICE: u64 = 0xa1;
const BOB: u64 = 0xb0b;
/// "The Mill", a short string.
const NAME: u64 = 0x5468_6520_4d69_6c6c;
/// Icon 3, colours 1, 2 and 4.
const EMBLEM: u64 = 0x0402_0103;

fn guild(name: &str, data: &[u64]) -> FakeEvent {
    event(Source::Guild, name, &[1], data)
}

#[tokio::test]
async fn guild_s_events_are_read_and_kept_with_a_guild_in_the_deployment() {
    let node = FakeNode::start(1).await;
    node.with(|n| {
        n.mine(vec![vec![guild("GuildCreated", &[ALICE, NAME, EMBLEM, 1, 0, 0])]]);
        n.mine(vec![
            vec![guild("MemberJoined", &[BOB, 1, BOB])],
            vec![guild("RankChanged", &[BOB, 1, ALICE]), guild("MemberLeft", &[BOB])],
        ]);
    });
    let scenario = json!({"options": {"depth": 1000, "contracts": ["guild"]}});
    let (chain, options) = (common::chain(&node, &scenario), common::options(&scenario));
    let store = Store::open(":memory:", false).unwrap();
    let mut indexer = Indexer::new(chain, store, &common::config(&scenario), options).unwrap();
    indexer.settle().await.unwrap();
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let names: Vec<String> = indexer.store().dump().unwrap()["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| format!("{} {}", e["source"].as_str().unwrap(), e["name"].as_str().unwrap()))
        .collect();
    assert_eq!(
        names,
        [
            "guild GuildCreated",
            "guild MemberJoined",
            "guild RankChanged",
            "guild MemberLeft"
        ]
    );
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
