//! The guild epochs against `services/fixtures/e2e.json` (#1220 part 2): HPKE's base mode against RFC 9180's vector of
//! the suite, each epoch's wraps made to the same bytes from game-core's fixed randomness and opened by each member and
//! by no one else, the key commitment, the signed `Epoch` and the service's check of its record, and a guild message
//! sealed by either side opening in the other.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use paved_protocol::e2e::*;
use paved_protocol::epoch::{
    Wrap, check_record, guild_conversation, key_commitment, members_hash, message_key, new_key, unwrap, wrap,
    wrap_associated_data, wraps_hash,
};
use paved_protocol::*;
use serde_json::Value;

mod common;
use common::*;

#[test]
fn hpke_matches_rfc_9180_for_its_suite() {
    let v = &fixture()["hpke"];
    let mut random = draws(hex(&v["ikmE"]));
    let pk: [u8; 32] = bytes(&v["pkRm"]);
    let (info, aad, pt) = (hex(&v["info"]), hex(&v["aad"]), hex(&v["pt"]));
    let (enc, ct) = hpke::seal_base(&pk, &info, &aad, &pt, &mut random).unwrap();
    assert_eq!(enc.to_vec(), hex(&v["enc"]));
    assert_eq!(ct, hex(&v["ct"]));
    let sk: [u8; 32] = bytes(&v["skRm"]);
    assert_eq!(*hpke::open_base(&enc, &sk, &info, &aad, &ct).unwrap(), pt);
    assert_eq!(
        hpke::open_base(&enc, &sk, &info, b"Count-1", &ct).err(),
        Some(E2eError::Unreadable)
    );
    assert_eq!(
        hpke::open_base(&enc, &sk, b"", &aad, &ct).err(),
        Some(E2eError::Unreadable)
    );
    // A small-order recipient gives a known secret: refused.
    assert_eq!(
        hpke::seal_base(&[0; 32], &info, &aad, &pt, &mut draws(vec![1; 32])).err(),
        Some(E2eError::SmallOrder)
    );
}

fn wrap_of(w: &Value) -> Wrap {
    Wrap {
        member: felt(&w["player"]),
        version: w["version"].as_u64().unwrap(),
        enc: bytes(&w["enc"]),
        ciphertext: hex(&w["ciphertext"]),
    }
}

fn epochs(f: &Value) -> impl Iterator<Item = &Value> {
    f["epochs"].as_array().unwrap().iter()
}

#[test]
fn every_epoch_wraps_to_the_vector_and_opens_for_its_members_only() {
    let f = fixture();
    let keys = &f["keys"];
    for e in epochs(&f) {
        let (guild, number) = (e["guild"].as_u64().unwrap().into(), e["epoch"].as_u64().unwrap());
        assert_eq!(guild_conversation(guild), e["conversation"].as_str().unwrap());
        let key = new_key(&mut draws(hex(&e["key"])));
        let commitment: [u8; 32] = bytes(&e["keyCommitment"]);
        assert_eq!(key_commitment(&key, guild, number).unwrap(), commitment, "{number}");
        assert_eq!(
            message_key(&key, guild, number).unwrap().as_bytes(),
            &bytes::<32>(&e["messageKey"])
        );
        let wraps: Vec<Wrap> = e["wraps"].as_array().unwrap().iter().map(wrap_of).collect();
        for (w, expected) in e["wraps"].as_array().unwrap().iter().zip(&wraps) {
            let (member, pair) = key_pair(keys, w["member"].as_str().unwrap());
            assert_eq!(
                String::from_utf8(wrap_associated_data(guild, number, member, pair.public().version)).unwrap(),
                w["associatedData"].as_str().unwrap()
            );
            let made = wrap(&key, guild, number, member, &pair.public(), &mut draws(hex(&w["ikm"]))).unwrap();
            assert_eq!(&made, expected, "{number} {member}");
            assert_eq!(
                epoch::open(&made, guild, number, &pair, &commitment)
                    .unwrap()
                    .as_bytes(),
                key.as_bytes()
            );

            // Another key (the next member's, or a key of no member), guild, epoch or member: unreadable.
            for other in ["a1", "a2", "b1", "c1"] {
                let (_, stranger) = key_pair(keys, other);
                if stranger.public() != pair.public() {
                    assert!(unwrap(&made, guild, number, &stranger).is_err(), "{number} {other}");
                }
            }
            assert_eq!(
                unwrap(&made, guild + 1, number, &pair).err(),
                Some(E2eError::Unreadable)
            );
            assert_eq!(
                unwrap(&made, guild, number + 1, &pair).err(),
                Some(E2eError::Unreadable)
            );
            let moved = Wrap {
                member: member + Felt::ONE,
                ..made.clone()
            };
            assert_eq!(unwrap(&moved, guild, number, &pair).err(), Some(E2eError::Unreadable));
            let mut changed = made.clone();
            changed.enc[0] ^= 1;
            assert!(unwrap(&changed, guild, number, &pair).is_err());
            changed = made.clone();
            changed.ciphertext[0] ^= 1;
            assert_eq!(unwrap(&changed, guild, number, &pair).err(), Some(E2eError::Unreadable));
            changed.ciphertext.pop();
            assert_eq!(unwrap(&changed, guild, number, &pair).err(), Some(E2eError::Size));

            // A creator who wrapped another key for this member: its commitment does not match.
            let mut wrong = commitment;
            wrong[0] ^= 1;
            assert_eq!(
                epoch::open(&made, guild, number, &pair, &wrong).err(),
                Some(E2eError::Commitment)
            );
            let split = new_key(&mut draws(vec![3; 32]));
            let other = wrap(&split, guild, number, member, &pair.public(), &mut draws(vec![5; 32])).unwrap();
            assert_eq!(
                epoch::open(&other, guild, number, &pair, &commitment).err(),
                Some(E2eError::Commitment)
            );
        }
    }
}

#[test]
fn the_service_checks_a_signed_epoch_with_no_key() {
    let f = fixture();
    for e in epochs(&f) {
        let s = &e["signed"];
        let epoch: Epoch = serde_json::from_value(s["message"].clone()).unwrap();
        let hash = epoch.message_hash(short_string(s["chainId"].as_str().unwrap()).unwrap(), epoch.creator);
        assert_eq!(hash, felt(&s["messageHash"]));
        let signature = Signature {
            r: felt(&s["signature"]["r"]),
            s: felt(&s["signature"]["s"]),
        };
        assert!(verify(felt(&s["publicKey"]), hash, &signature));
        assert_eq!(epoch.key_commitment.to_be_bytes().to_vec(), hex(&e["keyCommitment"]));

        let wraps: Vec<Wrap> = e["wraps"].as_array().unwrap().iter().map(wrap_of).collect();
        assert_eq!(
            members_hash(&wraps).to_be_bytes().to_vec(),
            hex(&e["digests"]["members"])
        );
        assert_eq!(wraps_hash(&wraps).to_be_bytes().to_vec(), hex(&e["digests"]["wraps"]));
        check_record(&epoch, &wraps).unwrap();

        // A wrap dropped, changed, cut or repeated, the order changed, or a number 0: refused.
        assert_eq!(check_record(&epoch, &wraps[1..]).err(), Some(E2eError::Epoch));
        let mut changed = wraps.clone();
        changed[0].enc[0] ^= 1;
        assert_eq!(check_record(&epoch, &changed).err(), Some(E2eError::Epoch));
        changed = wraps.clone();
        changed[0].ciphertext.pop();
        assert_eq!(check_record(&epoch, &changed).err(), Some(E2eError::Size));
        changed = wraps.clone();
        changed.reverse();
        assert_eq!(check_record(&epoch, &changed).err(), Some(E2eError::Epoch));
        changed = [wraps.clone(), wraps.clone()].concat();
        changed.sort_by_key(|w| w.member);
        assert_eq!(check_record(&epoch, &changed).err(), Some(E2eError::Epoch));
        let zero = Epoch {
            number: 0,
            ..epoch.clone()
        };
        assert_eq!(check_record(&zero, &wraps).err(), Some(E2eError::Epoch));
        assert_eq!(check_record(&epoch, &[]).err(), Some(E2eError::Epoch));
    }
}

#[test]
fn a_guild_message_seals_to_the_vector_and_opens() {
    let f = fixture();
    for e in epochs(&f) {
        let (guild, number) = (e["guild"].as_u64().unwrap().into(), e["epoch"].as_u64().unwrap());
        let key = message_key(&SymmetricKey::from_bytes(bytes(&e["key"])), guild, number).unwrap();
        let v = &e["envelope"];
        let h = &v["header"];
        let header = Header {
            conversation: h["conversation"].as_str().unwrap().to_owned(),
            sender: felt(&h["sender"]),
            scope: Scope::Guild {
                epoch: h["epoch"].as_u64().unwrap(),
            },
            at: h["at"].as_u64().unwrap(),
            counter: h["counter"].as_u64().unwrap(),
            reply_to: None,
        };
        assert_eq!(
            String::from_utf8(header.associated_data()).unwrap(),
            v["associatedData"].as_str().unwrap()
        );
        let text = v["text"].as_str().unwrap();
        let sealed = seal(
            &key,
            &header,
            text,
            &mut replay(bytes(&v["frankingKey"]), bytes(&v["nonce"])),
        )
        .unwrap();
        assert_eq!(sealed.ciphertext, hex(&v["ciphertext"]));
        assert_eq!(sealed.commitment.to_vec(), hex(&v["commitment"]));
        assert_eq!(open(&key, &header, &sealed).unwrap().text, text);

        // Another epoch's key, or the header moved to another epoch: unreadable.
        let next = message_key(&SymmetricKey::from_bytes(bytes(&e["key"])), guild, number + 1).unwrap();
        assert_eq!(e2e::open(&next, &header, &sealed).err(), Some(E2eError::Unreadable));
        let moved = Header {
            scope: Scope::Guild { epoch: number + 1 },
            ..header.clone()
        };
        assert_eq!(e2e::open(&key, &moved, &sealed).err(), Some(E2eError::Unreadable));
    }
}
