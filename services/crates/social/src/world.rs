//! The World's rules (#1233; game-core's `chat.ts`, `social.md` 5.3): the checks a World message passes, in game-core's
//! order. The routes that call them (the pages, the signed message, the deletion, the reports) come in the next part;
//! `services/fixtures/social-rules.json`'s `world` section is replayed against these functions by the tests.

use paved_protocol::text::{chat_length, normal_message};
use paved_protocol::wire::social::ErrorCode;
use sha2::{Digest, Sha256};

use crate::rules::{CHAT_MESSAGE_MAX, CHAT_WORLD_INTERVAL_S, CHAT_WORLD_MIN_LEVEL, CHAT_WORLD_PER_MINUTE};

/// What the repeat check compares of a text: the SHA-256 of its normal form in lower case. The store keeps it with a
/// message, so the check still holds once the author deletes the message and its text.
pub fn repeat_key(text: &str) -> [u8; 32] {
    Sha256::digest(normal_message(text).to_lowercase()).into()
}

/// One of the sender's own World messages, as the rates read it: when, and its text's `repeat_key`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Sent {
    pub at: u64,
    pub key: [u8; 32],
}

/// Why a World message is refused, or `None` (game-core's `sendRefusal`, in its order): the text (`empty`,
/// `too-long`), the level (`level-low`), then the rates on the sender's own messages (`sent`, any order): `too-fast`,
/// `per-minute`, `repeat`.
pub fn send_refusal(level: u64, sent: &[Sent], text: &str, now: u64) -> Option<ErrorCode> {
    let normal = normal_message(text);
    if normal.is_empty() {
        return Some(ErrorCode::Empty);
    }
    if chat_length(&normal) > CHAT_MESSAGE_MAX as usize {
        return Some(ErrorCode::TooLong);
    }
    if level < u64::from(CHAT_WORLD_MIN_LEVEL) {
        return Some(ErrorCode::LevelLow);
    }
    // The latest, the first of equals as game-core's stable sort takes it.
    let last = sent.iter().rev().max_by_key(|m| m.at)?;
    let since = |at: u64| i128::from(now) - i128::from(at);
    if since(last.at) < i128::from(CHAT_WORLD_INTERVAL_S) {
        return Some(ErrorCode::TooFast);
    }
    if sent.iter().filter(|m| since(m.at) < 60).count() >= CHAT_WORLD_PER_MINUTE as usize {
        return Some(ErrorCode::PerMinute);
    }
    (last.key == repeat_key(text)).then_some(ErrorCode::Repeat)
}
