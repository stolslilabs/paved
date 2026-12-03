//! Message franking (`messaging-encryption.md` 8) and the service's checks that need no key (#1220 part 1): a sealed
//! message's sizes and `sealed` hash, a report's proof against the signed commitment, and the replays a sender's
//! counter reveals.

use crate::e2e::{CIPHERTEXT_BYTES, E2eError, KEY_BYTES, NONCE_BYTES, Opened, player_key};
use crate::{Message, U256};
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use starknet_types_core::felt::Felt;
use std::collections::HashMap;
use zeroize::Zeroizing;

/// A message's franking key: 32 random bytes, sealed inside it and revealed by a report.
#[derive(Clone, PartialEq, Eq)]
pub struct FrankingKey(Zeroizing<[u8; KEY_BYTES]>);

impl FrankingKey {
    pub fn from_bytes(bytes: [u8; KEY_BYTES]) -> Self {
        Self(Zeroizing::new(bytes))
    }

    pub fn as_bytes(&self) -> &[u8; KEY_BYTES] {
        &self.0
    }
}

impl std::fmt::Debug for FrankingKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("FrankingKey(..)")
    }
}

fn frank(key: &FrankingKey, text: &str, conversation: &str, sender: Felt, at: u64) -> Result<Hmac<Sha256>, E2eError> {
    // HMAC takes a key of any length: this never fails.
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(key.as_bytes()).map_err(|_| E2eError::Size)?;
    let sender = player_key(sender);
    let fields: [&[u8]; 5] = [
        b"paved/frank/v1",
        text.as_bytes(),
        conversation.as_bytes(),
        sender.as_bytes(),
        &at.to_be_bytes(),
    ];
    for field in fields {
        // A field is at most a message's length, far below 2^32 bytes.
        mac.update(&(field.len() as u32).to_be_bytes());
        mac.update(field);
    }
    Ok(mac)
}

/// A message's commitment: `HMAC-SHA-256(franking key, 'paved/frank/v1' || text || conversation || sender || time)`,
/// each field preceded by its length (4 bytes big-endian), the sender as its player key, the time as 8 bytes
/// big-endian.
pub fn commitment(
    key: &FrankingKey,
    text: &str,
    conversation: &str,
    sender: Felt,
    at: u64,
) -> Result<[u8; KEY_BYTES], E2eError> {
    Ok(frank(key, text, conversation, sender, at)?
        .finalize()
        .into_bytes()
        .into())
}

/// Whether an opened (or revealed) text and franking key give `expected`, compared in constant time.
pub fn check_commitment(
    opened: &Opened,
    conversation: &str,
    sender: Felt,
    at: u64,
    expected: &[u8; KEY_BYTES],
) -> Result<(), E2eError> {
    frank(&opened.franking_key, &opened.text, conversation, sender, at)?
        .verify_slice(expected)
        .map_err(|_| E2eError::Commitment)
}

/// The `sealed` field of a signed `Message`: SHA-256 of the nonce then the ciphertext.
pub fn sealed_hash(nonce: &[u8], ciphertext: &[u8]) -> U256 {
    U256::from_be_bytes(
        &Sha256::new()
            .chain_update(nonce)
            .chain_update(ciphertext)
            .finalize()
            .into(),
    )
}

/// The service's check of an envelope it stores, with no key: a 24-byte nonce, a 1,040-byte ciphertext, and the signed
/// `sealed` hash that they give. The signature itself is `verify`'s.
pub fn check_envelope(message: &Message, nonce: &[u8], ciphertext: &[u8]) -> Result<(), E2eError> {
    if nonce.len() != NONCE_BYTES || ciphertext.len() != CIPHERTEXT_BYTES {
        return Err(E2eError::Size);
    }
    if sealed_hash(nonce, ciphertext) != message.sealed {
        return Err(E2eError::Unreadable);
    }
    Ok(())
}

/// A report's proof of one message, with no key of the conversation: the revealed text and franking key give the
/// commitment its sender signed (`message`, whose signature `verify` checks).
pub fn verify_report(message: &Message, revealed: &Opened) -> Result<(), E2eError> {
    let expected = message.commitment.to_be_bytes();
    check_commitment(revealed, &message.conversation, message.sender, message.at, &expected)
}

/// The replays of a conversation, as its envelopes come oldest first (game-core's `replayedEnvelopes`): a counter not
/// above its sender's last one is a replay. Feed only envelopes that opened (or whose signature verified), so that a
/// forged counter does not move its sender's count.
#[derive(Debug, Default)]
pub struct Counters {
    last: HashMap<Felt, u64>,
}

impl Counters {
    /// Whether `counter` is new for `sender` (from 1, above their last one); a new one becomes their last.
    pub fn accept(&mut self, sender: Felt, counter: u64) -> bool {
        let fresh = counter >= 1 && self.last.get(&sender).is_none_or(|&last| counter > last);
        if fresh {
            self.last.insert(sender, counter);
        }
        fresh
    }
}

/// A JSON string as `JSON.stringify` writes it (the escapes of `"`, `\` and the control characters).
pub(crate) fn json_string(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}
