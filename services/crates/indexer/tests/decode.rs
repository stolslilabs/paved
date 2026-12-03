//! The payload check of the indexed events (#1225): exactly the members, each within its type's bounds, as `events.ts`.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use paved_chain::events::Indexed;
use paved_chain::selector;
use paved_indexer::decode::{MAX_TOURNAMENT_ID, check};

fn felts(values: &[&str]) -> Vec<String> {
    values.iter().map(|v| (*v).to_owned()).collect()
}

fn keys(event: Indexed, rest: &[&str]) -> Vec<String> {
    std::iter::once(selector(event.name())).chain(felts(rest)).collect()
}

fn why(event: Indexed, k: &[&str], d: &[&str]) -> String {
    check(event, &keys(event, k), &felts(d)).unwrap_err().0
}

#[test]
fn an_event_of_its_members_passes() {
    let spawned = keys(Indexed::GameSpawned, &["0x1", "0xa1"]);
    assert_eq!(
        check(
            Indexed::GameSpawned,
            &spawned,
            &felts(&["0x1", "0xb", "0xf4240", "0x0"])
        ),
        Ok(true)
    );
    // Spans and structs: a schedule, two tasks, one condition.
    let quest = keys(Indexed::QuestDefined, &["0x7"]);
    let data = felts(&[
        "0x1", "0x2", "0x3", "0x4", "0x2", "0x1", "0xa", "0x2", "0x14", "0x1", "0x5",
    ]);
    assert_eq!(check(Indexed::QuestDefined, &quest, &data), Ok(true));
    // A ByteArray: no full word, "ada" pending, 3 bytes; then cobbles and count.
    let renamed = keys(Indexed::Renamed, &["0xa1"]);
    assert_eq!(
        check(
            Indexed::Renamed,
            &renamed,
            &felts(&["0x0", "0x616461", "0x3", "0x5", "0x1"])
        ),
        Ok(true)
    );
}

#[test]
fn a_missing_or_extra_member_is_malformed() {
    assert!(why(Indexed::GameSpawned, &[], &[]).contains("game_id is missing"));
    assert!(why(Indexed::GameSpawned, &["0x1", "0xa1"], &["0x1", "0xb", "0xf4240"]).contains("price is missing"));
    let extra = why(
        Indexed::GameSpawned,
        &["0x1", "0xa1", "0x2"],
        &["0x1", "0xb", "0xf4240", "0x0"],
    );
    assert!(extra.contains("more than its members"), "{extra}");
    let more_data = why(Indexed::QuestRetired, &["0x1"], &["0x0"]);
    assert!(more_data.contains("more than its members"), "{more_data}");
}

#[test]
fn a_value_past_its_type_is_malformed() {
    let k = ["0x1", "0xa1"];
    assert!(why(Indexed::GameSpawned, &k, &["0x100", "0xb", "0x1", "0x0"]).contains("mode 0x100 is wider than u8"));
    assert!(
        why(
            Indexed::GameSpawned,
            &["0x100000000", "0xa1"],
            &["0x1", "0xb", "0x1", "0x0"]
        )
        .contains("wider than u32")
    );
    let late = format!("{:#x}", 1u64 << 53);
    assert!(why(Indexed::GameSpawned, &k, &["0x1", "0xb", &late, "0x0"]).contains("start_time"));
    let far = format!("{:#x}", MAX_TOURNAMENT_ID + 1);
    assert!(why(Indexed::GameSpawned, &k, &["0x1", &far, "0x1", "0x0"]).contains("day_id"));
    assert!(why(Indexed::Recorded, &["0x1"], &["0x5", "0x2"]).contains("expired is not a bool"));
    let prime = "0x800000000000011000000000000000000000000000000000000000000000001";
    assert!(why(Indexed::GameSpawned, &["0x1", prime], &["0x1", "0xb", "0x1", "0x0"]).contains("is not a felt"));
    assert!(why(Indexed::GameSpawned, &["0x1", "ada"], &["0x1", "0xb", "0x1", "0x0"]).contains("is not a felt"));
    // A span longer than its data, and a pending word wider than its length.
    assert!(why(Indexed::QuestDefined, &["0x7"], &["0x1", "0x2", "0x3", "0x4", "0xffff"]).contains("past its data"));
    assert!(why(Indexed::Renamed, &["0xa1"], &["0x0", "0x616461", "0x2", "0x5", "0x1"]).contains("not 2 bytes"));
}

#[test]
fn a_transfer_is_a_mint_of_a_game_token_and_a_tutorial_token_is_skipped() {
    let mint = |from: &str, low: &str, high: &str| {
        check(
            Indexed::Transfer,
            &keys(Indexed::Transfer, &[from, "0xa1", low, high]),
            &[],
        )
    };
    assert_eq!(mint("0x0", "0x7", "0x0"), Ok(true));
    assert_eq!(mint("0x0", "0x100000005", "0x0"), Ok(false));
    assert!(mint("0xb2", "0x7", "0x0").unwrap_err().0.contains("only mints"));
    assert!(
        mint("0x0", "0x200000000", "0x0")
            .unwrap_err()
            .0
            .contains("no game contract")
    );
    assert!(mint("0x0", "0x7", "0x1").unwrap_err().0.contains("no game contract"));
    assert!(mint("0x0", "0x0", "0x0").unwrap_err().0.contains("game id 0"));
}

#[test]
fn every_member_type_is_known() {
    for event in Indexed::ALL {
        let error = check(event, &[selector(event.name())], &[]).err();
        let text = error.map(|e| e.0).unwrap_or_default();
        assert!(
            !text.contains("no type") && !text.contains("not understood"),
            "{}: {text}",
            event.name()
        );
    }
}

/// The vectors `differential.test.ts` writes with `events.ts`'s verdicts: each event as the fake node's builders write
/// it, one member short or long, and each felt as wide as u64 or u128. This indexer's routing and check agree on each.
#[test]
fn the_verdicts_are_the_typescript_decoders() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/differential/vectors/decode.json");
    let vectors: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let list = |value: &serde_json::Value| -> Vec<String> {
        value
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_owned())
            .collect()
    };
    let mut disagreements = Vec::new();
    for vector in vectors.as_array().unwrap() {
        let name = vector["source"].as_str().unwrap();
        let source = paved_chain::Source::ALL.into_iter().find(|s| s.name() == name).unwrap();
        let (keys, data) = (list(&vector["keys"]), list(&vector["data"]));
        let ours = match paved_chain::events::route(source, keys.first().map(String::as_str)) {
            Ok(Some(event)) => match check(event, &keys, &data) {
                Ok(true) => "indexed",
                Ok(false) => "skipped",
                Err(_) => "refused",
            },
            Ok(None) => "skipped",
            Err(_) => "refused",
        };
        if ours != vector["verdict"] {
            disagreements.push(format!("{}: {ours}, events.ts {}", vector["case"], vector["verdict"]));
        }
    }
    assert!(vectors.as_array().unwrap().len() > 300);
    assert!(disagreements.is_empty(), "{}", disagreements.join("\n"));
}
