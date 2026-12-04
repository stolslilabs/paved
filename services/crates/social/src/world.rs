//! The World (#1233; game-core's `chat.ts`, `social.md` 5.3): the checks a World message passes, in game-core's order,
//! and what they read besides the store: the players' levels (from the indexer, kept a minute) and the served word list
//! (`GET /v1/words`). The routes that write, read, delete and report come in the next parts;
//! `services/fixtures/social-rules.json`'s `world` section is replayed against these functions by the tests.

use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::Response;
use paved_protocol::Felt;
use paved_protocol::text::{chat_length, normal_message};
use paved_protocol::wire::social::{ErrorCode, WordList};
use sha2::{Digest, Sha256};

use crate::Social;
use crate::levels::{LEVEL_KEPT_S, Levels};
use crate::refusal::{Refusal, json};
use crate::rules::{CHAT_MESSAGE_MAX, CHAT_WORLD_INTERVAL_S, CHAT_WORLD_MIN_LEVEL, CHAT_WORLD_PER_MINUTE};

/// Past this many levels kept, the stale ones are dropped.
const LEVELS_KEPT_MAX: usize = 10_000;

/// What the World needs besides the store: the players' levels and the word list.
pub struct WorldSetup {
    pub levels: Arc<dyn Levels>,
    pub words: Vec<String>,
}

impl WorldSetup {
    /// The words of a list file: one a line, blank lines and `#` comments skipped.
    pub fn parse_words(list: &str) -> Vec<String> {
        let words = list.lines().map(str::trim);
        words
            .filter(|w| !w.is_empty() && !w.starts_with('#'))
            .map(String::from)
            .collect()
    }

    /// The list's version (`GET /v1/config`): 0 for none, else the first 4 bytes of the SHA-256 of its lines.
    pub fn version(&self) -> u32 {
        let digest = Sha256::digest(self.words.iter().map(|w| format!("{w}\n")).collect::<String>());
        let version = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]);
        if self.words.is_empty() { 0 } else { version.max(1) }
    }
}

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

impl Social {
    /// `account`'s level, kept `LEVEL_KEPT_S`; `chain-unavailable` when the indexer cannot tell it.
    pub async fn level(&self, account: Felt) -> Result<u64, Refusal> {
        let now = self.now();
        let kept = |levels: &mut std::collections::HashMap<Felt, (u64, u64)>| {
            if levels.len() > LEVELS_KEPT_MAX {
                levels.retain(|_, (_, at)| now < *at + LEVEL_KEPT_S);
            }
            let (level, at) = levels.get(&account)?;
            (now < at + LEVEL_KEPT_S).then_some(*level)
        };
        if let Some(level) = kept(&mut self.inner.levels.lock().unwrap_or_else(|p| p.into_inner())) {
            return Ok(level);
        }
        let level = self.inner.world.levels.level(account).await.map_err(|e| {
            tracing::warn!(error = %e, "a level could not be read from the indexer");
            Refusal::new(ErrorCode::ChainUnavailable, "the chain cannot be read: try again later")
        })?;
        self.inner
            .levels
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(account, (level, now));
        Ok(level)
    }
}

fn answer(body: Result<String, serde_json::Error>) -> Result<Response, Refusal> {
    Ok(json(StatusCode::OK, body.map_err(|e| Refusal::internal(&e))?))
}

/// `GET /v1/words`.
pub async fn words(State(social): State<Social>) -> Result<Response, Refusal> {
    let setup = &social.inner.world;
    answer(serde_json::to_string(&WordList {
        version: setup.version(),
        words: setup.words.clone(),
    }))
}
