//! The World's rules against game-core's (#1233): every case of `services/fixtures/social-rules.json`'s `world` section,
//! generated from game-core's `normalMessage`, `filterWords` and `sendRefusal`, gets game-core's answer.

#![allow(clippy::unwrap_used)]

use paved_protocol::text::{filter_words, normal_message};
use paved_social::world::{Sent, repeat_key, send_refusal};
use serde_json::Value;

fn world() -> Value {
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/social-rules.json")).unwrap();
    fixture["world"].clone()
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap()
}

#[test]
fn each_text_is_normalised_and_filtered_as_game_core_does() {
    let world = world();
    let words: Vec<String> = serde_json::from_value(world["words"].clone()).unwrap();
    for case in world["normal"].as_array().unwrap() {
        assert_eq!(normal_message(text(&case["text"])), text(&case["normal"]), "{case}");
    }
    for case in world["filter"].as_array().unwrap() {
        assert_eq!(
            filter_words(text(&case["text"]), &words),
            text(&case["filtered"]),
            "{case}"
        );
    }
}

#[test]
fn each_send_gets_game_cores_refusal() {
    for case in world()["send"].as_array().unwrap() {
        let sent = case["sent"].as_array().unwrap().iter().map(|m| Sent {
            at: m["at"].as_u64().unwrap(),
            key: repeat_key(text(&m["text"])),
        });
        let sent: Vec<Sent> = sent.collect();
        let refusal = send_refusal(
            case["level"].as_u64().unwrap(),
            &sent,
            text(&case["text"]),
            case["now"].as_u64().unwrap(),
        );
        assert_eq!(serde_json::to_value(refusal).unwrap(), case["refusal"], "{case}");
    }
}
