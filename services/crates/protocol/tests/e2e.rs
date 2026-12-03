//! The crate against `services/fixtures/e2e.json`, game-core's `e2e.ts` with fixed randomness (#1220 part 1): each
//! private conversation's key from both sides, each message sealed to the same bytes and opened, the refusals (a third
//! player, a changed header, nonce or ciphertext, a small-order key, a long text, a replayed counter), and a report's proof
//! checked by the service with no key of the conversation.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use paved_protocol::e2e::*;
use paved_protocol::franking::*;
use paved_protocol::*;
use serde_json::Value;

fn fixture() -> Value {
    serde_json::from_str(include_str!("../../../fixtures/e2e.json")).unwrap()
}

fn bytes<const N: usize>(value: &Value) -> [u8; N] {
    hex(value).try_into().unwrap()
}

fn hex(value: &Value) -> Vec<u8> {
    let text = value.as_str().unwrap();
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
        .collect()
}

fn felt(value: &Value) -> Felt {
    Felt::from_hex(value.as_str().unwrap()).unwrap()
}

fn key_pair(keys: &Value, name: &str) -> (Felt, KeyPair) {
    let k = &keys[name];
    let pair = KeyPair::from_secret(bytes(&k["secretKey"]), k["version"].as_u64().unwrap()).unwrap();
    assert_eq!(pair.public().bytes, bytes::<32>(&k["publicKey"]), "{name}");
    (felt(&k["player"]), pair)
}

/// The fixed randomness a vector was sealed with: its franking key, then its nonce.
fn replay(franking: [u8; 32], nonce: [u8; 24]) -> impl FnMut(&mut [u8]) {
    let mut stream = [franking.as_slice(), nonce.as_slice()].concat().into_iter();
    move |out: &mut [u8]| out.iter_mut().for_each(|b| *b = stream.next().unwrap())
}

fn header(h: &Value) -> Header {
    let v = h["versions"].as_array().unwrap();
    Header {
        conversation: h["conversation"].as_str().unwrap().to_owned(),
        sender: felt(&h["sender"]),
        scope: Scope::Private {
            versions: [v[0].as_u64().unwrap(), v[1].as_u64().unwrap()],
        },
        at: h["at"].as_u64().unwrap(),
        counter: h["counter"].as_u64().unwrap(),
        reply_to: h.get("replyTo").map(|r| r.as_str().unwrap().to_owned()),
    }
}

/// The conversation of A and B, as A derives it.
fn a_and_b(f: &Value) -> SymmetricKey {
    let c = &f["conversations"][0];
    assert_eq!((c["mine"].as_str(), c["theirs"].as_str()), (Some("a1"), Some("b1")));
    SymmetricKey::from_bytes(bytes(&c["key"]))
}

#[test]
fn the_conversation_keys_match_from_both_sides() {
    let f = fixture();
    let keys = &f["keys"];
    for c in f["conversations"].as_array().unwrap() {
        let id = c["conversation"].as_str().unwrap();
        let (me, mine) = key_pair(keys, c["mine"].as_str().unwrap());
        let (_, theirs) = key_pair(keys, c["theirs"].as_str().unwrap());
        let key = conversation_key(id, me, &mine, &theirs.public()).unwrap();
        assert_eq!(key.as_bytes(), &bytes::<32>(&c["key"]), "{id}");
        let versions = private_versions(id, me, mine.public().version, theirs.public().version).unwrap();
        let expected: Vec<u64> = c["versions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_u64().unwrap())
            .collect();
        assert_eq!(versions.to_vec(), expected, "{id}");
        // A third player of the fixture is not a player of this conversation.
        let (stranger, _) = key_pair(keys, "c1");
        if !id.contains(&stranger.to_hex_string()) {
            assert_eq!(
                conversation_key(id, stranger, &mine, &theirs.public()).err(),
                Some(E2eError::NotPrivate)
            );
        }
    }
    let (me, mine) = key_pair(keys, "a1");
    for not_private in ["world", "guild:7", "dm:0x2:0x1", "dm:0x1:0x1", "dm:0x1"] {
        assert_eq!(
            conversation_key(not_private, me, &mine, &mine.public()).err(),
            Some(E2eError::NotPrivate)
        );
    }
}

#[test]
fn a_small_order_public_key_is_refused() {
    let f = fixture();
    let (me, mine) = key_pair(&f["keys"], "a1");
    let id = f["conversations"][0]["conversation"].as_str().unwrap();
    for small in f["smallOrder"].as_array().unwrap() {
        let theirs = PublicKey {
            version: 1,
            bytes: bytes(small),
        };
        assert_eq!(
            conversation_key(id, me, &mine, &theirs).err(),
            Some(E2eError::SmallOrder)
        );
    }
    assert_eq!(KeyPair::from_secret([7; 32], 0).err(), Some(E2eError::Version));
}

#[test]
fn every_message_seals_to_the_vector_and_opens() {
    let f = fixture();
    let key = a_and_b(&f);
    let other = conversation_key(
        f["conversations"][3]["conversation"].as_str().unwrap(),
        key_pair(&f["keys"], "c1").0,
        &key_pair(&f["keys"], "c1").1,
        &key_pair(&f["keys"], "a1").1.public(),
    )
    .unwrap();
    for (i, e) in f["envelopes"].as_array().unwrap().iter().enumerate() {
        let h = header(&e["header"]);
        let text = e["text"].as_str().unwrap();
        assert_eq!(
            String::from_utf8(h.associated_data()).unwrap(),
            e["associatedData"].as_str().unwrap(),
            "{i}"
        );
        let mut random = replay(bytes(&e["frankingKey"]), bytes(&e["nonce"]));
        let sealed = seal(&key, &h, text, &mut random).unwrap();
        assert_eq!(sealed.nonce.to_vec(), hex(&e["nonce"]), "{i}");
        assert_eq!(sealed.ciphertext, hex(&e["ciphertext"]), "{i}");
        assert_eq!(sealed.ciphertext.len(), CIPHERTEXT_BYTES, "{i}");
        assert_eq!(sealed.commitment.to_vec(), hex(&e["commitment"]), "{i}");
        assert_eq!(
            sealed_hash(&sealed.nonce, &sealed.ciphertext).to_be_bytes().to_vec(),
            hex(&e["sealed"]),
            "{i}"
        );

        let opened = open(&key, &h, &sealed).unwrap();
        assert_eq!(opened.text, text, "{i}");
        assert_eq!(opened.franking_key.as_bytes().to_vec(), hex(&e["frankingKey"]), "{i}");

        // Another conversation's key, a changed header, nonce, ciphertext or commitment: unreadable.
        assert_eq!(open(&other, &h, &sealed).err(), Some(E2eError::Unreadable), "{i}");
        let mut moved = h.clone();
        moved.counter += 1;
        assert_eq!(open(&key, &moved, &sealed).err(), Some(E2eError::Unreadable), "{i}");
        let mut unreplied = h.clone();
        unreplied.reply_to = match h.reply_to {
            Some(_) => None,
            None => Some("msg-1".into()),
        };
        assert_eq!(open(&key, &unreplied, &sealed).err(), Some(E2eError::Unreadable), "{i}");
        for change in 0..3 {
            let mut bad = sealed.clone();
            match change {
                0 => bad.nonce[0] ^= 1,
                1 => bad.ciphertext[500] ^= 1,
                _ => bad.commitment[31] ^= 1,
            }
            assert_eq!(
                open(&key, &h, &bad).err(),
                Some(E2eError::Unreadable),
                "{i} change {change}"
            );
        }
        let mut short = sealed.clone();
        short.ciphertext.pop();
        assert_eq!(open(&key, &h, &short).err(), Some(E2eError::Size), "{i}");
    }
}

#[test]
fn a_text_past_the_padding_is_refused() {
    let f = fixture();
    let h = header(&f["envelopes"][0]["header"]);
    let mut random = |out: &mut [u8]| out.fill(9);
    // 2 + 990 + 32 = 1,024 bytes fit; one more does not.
    assert!(seal(&a_and_b(&f), &h, &"x".repeat(990), &mut random).is_ok());
    assert_eq!(
        seal(&a_and_b(&f), &h, &"x".repeat(991), &mut random).err(),
        Some(E2eError::TooLong)
    );
}

#[test]
fn a_report_is_proved_with_no_key_of_the_conversation() {
    let f = fixture();
    let envelopes = f["envelopes"].as_array().unwrap();
    for r in f["reports"].as_array().unwrap() {
        let message: Message = serde_json::from_value(r["message"].clone()).unwrap();
        let chain = short_string(r["chainId"].as_str().unwrap()).unwrap();
        let hash = message.message_hash(chain, message.sender);
        assert_eq!(hash, felt(&r["messageHash"]));
        let signature = Signature {
            r: felt(&r["signature"]["r"]),
            s: felt(&r["signature"]["s"]),
        };
        assert!(verify(felt(&r["publicKey"]), hash, &signature));

        let envelope = envelopes
            .iter()
            .find(|e| e["commitment"] == hex_of(message.commitment))
            .unwrap();
        check_envelope(&message, &hex(&envelope["nonce"]), &hex(&envelope["ciphertext"])).unwrap();
        let revealed = Opened {
            text: r["revealed"]["text"].as_str().unwrap().to_owned(),
            franking_key: FrankingKey::from_bytes(bytes(&r["revealed"]["frankingKey"])),
        };
        verify_report(&message, &revealed).unwrap();

        // Another text, another franking key, or a commitment the sender did not sign: refused.
        let other_text = Opened {
            text: format!("{} ", revealed.text),
            franking_key: revealed.franking_key.clone(),
        };
        assert_eq!(verify_report(&message, &other_text).err(), Some(E2eError::Commitment));
        let other_key = Opened {
            text: revealed.text.clone(),
            franking_key: FrankingKey::from_bytes([0; 32]),
        };
        assert_eq!(verify_report(&message, &other_key).err(), Some(E2eError::Commitment));
        let mut unsigned = message.clone();
        unsigned.commitment.low ^= 1;
        assert_eq!(verify_report(&unsigned, &revealed).err(), Some(E2eError::Commitment));

        // The service's checks of the envelope: its sizes and its signed `sealed` hash.
        let (nonce, ciphertext) = (hex(&envelope["nonce"]), hex(&envelope["ciphertext"]));
        assert_eq!(
            check_envelope(&message, &nonce[1..], &ciphertext).err(),
            Some(E2eError::Size)
        );
        assert_eq!(
            check_envelope(&message, &nonce, &ciphertext[1..]).err(),
            Some(E2eError::Size)
        );
        let mut changed = ciphertext.clone();
        changed[0] ^= 1;
        assert_eq!(
            check_envelope(&message, &nonce, &changed).err(),
            Some(E2eError::Unreadable)
        );
    }
}

fn hex_of(value: U256) -> Value {
    Value::String(value.to_be_bytes().iter().map(|b| format!("{b:02x}")).collect())
}

#[test]
fn a_replayed_counter_is_refused() {
    let (a, b) = (Felt::from(1u8), Felt::from(2u8));
    let mut counters = Counters::default();
    let seen: Vec<bool> = [(a, 1), (b, 1), (a, 2), (a, 2), (b, 1), (a, 1), (b, 5), (a, 0), (b, 6)]
        .into_iter()
        .map(|(sender, counter)| counters.accept(sender, counter))
        .collect();
    assert_eq!(seen, [true, true, true, false, false, false, true, false, true]);
}
