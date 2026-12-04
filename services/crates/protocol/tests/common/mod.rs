//! The helpers of the tests that read `services/fixtures/e2e.json`.

#![allow(clippy::expect_used, clippy::unwrap_used, dead_code)]

use paved_protocol::Felt;
use paved_protocol::e2e::KeyPair;
use serde_json::Value;

pub fn fixture() -> Value {
    serde_json::from_str(include_str!("../../../../fixtures/e2e.json")).unwrap()
}

pub fn bytes<const N: usize>(value: &Value) -> [u8; N] {
    hex(value).try_into().unwrap()
}

pub fn hex(value: &Value) -> Vec<u8> {
    let text = value.as_str().unwrap();
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
        .collect()
}

pub fn felt(value: &Value) -> Felt {
    Felt::from_hex(value.as_str().unwrap()).unwrap()
}

pub fn key_pair(keys: &Value, name: &str) -> (Felt, KeyPair) {
    let k = &keys[name];
    let pair = KeyPair::from_secret(bytes(&k["secretKey"]), k["version"].as_u64().unwrap()).unwrap();
    assert_eq!(pair.public().bytes, bytes::<32>(&k["publicKey"]), "{name}");
    (felt(&k["player"]), pair)
}

/// Fixed randomness: `bytes`, drawn in order.
pub fn draws(bytes: Vec<u8>) -> impl FnMut(&mut [u8]) {
    let mut stream = bytes.into_iter();
    move |out: &mut [u8]| out.iter_mut().for_each(|b| *b = stream.next().unwrap())
}

/// The fixed randomness a message was sealed with: its franking key, then its nonce.
pub fn replay(franking: [u8; 32], nonce: [u8; 24]) -> impl FnMut(&mut [u8]) {
    draws([franking.as_slice(), nonce.as_slice()].concat())
}
