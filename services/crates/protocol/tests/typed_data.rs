//! The crate against `services/fixtures/typed-data.json`, starknet.js's hashes and signatures (#1219): every message type
//! hashes to the fixture's value, its signature verifies, and a changed field, domain or chain id fails.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use paved_protocol::*;
use serde::de::DeserializeOwned;
use serde_json::Value;
use starknet_curve::curve_params::GENERATOR;
use starknet_types_core::curve::ProjectivePoint;
use starknet_types_core::hash::{Poseidon, StarkHash};

fn fixture() -> Value {
    let text = include_str!("../../../fixtures/typed-data.json");
    serde_json::from_str(text).unwrap()
}

fn felt(value: &Value) -> Felt {
    Felt::from_hex(value.as_str().unwrap()).unwrap()
}

/// starknet.js's reading of a short-string field: a `0x` text is a number, any other its characters.
fn chain_id(value: &Value) -> Felt {
    let text = value.as_str().unwrap();
    if text.starts_with("0x") {
        felt(value)
    } else {
        short_string(text).unwrap()
    }
}

struct Hashed {
    struct_hash: Felt,
    message_hash: Felt,
    /// The hash with one field changed (the message's JSON, re-read), with another chain id, under another domain.
    changed: Vec<Felt>,
}

fn hashed<T: TypedMessage + DeserializeOwned>(message: &Value, chain: Felt, signer: Felt) -> Hashed {
    let typed: T = serde_json::from_value(message.clone()).unwrap();
    let mut changed = vec![typed.message_hash(chain + Felt::ONE, signer)];
    let other = Domain {
        name: if T::DOMAIN == PAVED_SOCIAL {
            PAVED_GUILD
        } else {
            PAVED_SOCIAL
        },
        chain_id: chain,
    };
    let prefix = Felt::from_bytes_be_slice(b"StarkNet Message");
    changed.push(Poseidon::hash_array(&[
        prefix,
        other.hash(),
        signer,
        typed.struct_hash(),
    ]));
    for (field, value) in message.as_object().unwrap() {
        let mut altered = message.clone();
        altered[field] = match value {
            Value::String(s) if s.starts_with("0x") => Value::String(format!("{:#x}", felt(value) + Felt::ONE)),
            Value::String(s) if !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) => {
                Value::String(if s == "0" { "1".into() } else { "0".into() })
            }
            Value::String(s) => Value::String(format!("{s}!")),
            Value::Object(_) => serde_json::json!({ "low": "0x7", "high": "0x9" }),
            _ => panic!("unexpected field {field}"),
        };
        let altered: T = serde_json::from_value(altered).unwrap();
        changed.push(altered.message_hash(chain, signer));
    }
    Hashed {
        struct_hash: typed.struct_hash(),
        message_hash: typed.message_hash(chain, signer),
        changed,
    }
}

#[test]
fn every_vector_hashes_and_verifies_as_starknet_js() {
    let fixture = fixture();
    let keys = fixture["keys"].as_array().unwrap();
    let vectors = fixture["vectors"].as_array().unwrap();
    assert_eq!(vectors.len(), 20);
    for (i, vector) in vectors.iter().enumerate() {
        let key = &keys[vector["key"].as_u64().unwrap() as usize];
        let (public_key, signer) = (felt(&key["publicKey"]), felt(&key["address"]));
        let data = &vector["typedData"];
        let domain = &data["domain"];
        assert_eq!(
            (domain["version"].as_str(), domain["revision"].as_str()),
            (Some("1"), Some("1"))
        );
        let chain = chain_id(&domain["chainId"]);
        let message = &data["message"];
        let (hashed, domain_name) = match data["primaryType"].as_str().unwrap() {
            "Login" => (hashed::<Login>(message, chain, signer), Login::DOMAIN),
            "WorldMessage" => (hashed::<WorldMessage>(message, chain, signer), WorldMessage::DOMAIN),
            "Message" => (hashed::<Message>(message, chain, signer), Message::DOMAIN),
            "Epoch" => (hashed::<Epoch>(message, chain, signer), Epoch::DOMAIN),
            "MessagingKey" => (hashed::<MessagingKey>(message, chain, signer), MessagingKey::DOMAIN),
            "JoinRequest" => (hashed::<JoinRequest>(message, chain, signer), JoinRequest::DOMAIN),
            "Invitation" => (hashed::<Invitation>(message, chain, signer), Invitation::DOMAIN),
            "Follow" => (hashed::<Follow>(message, chain, signer), Follow::DOMAIN),
            "DataDeletion" => (hashed::<DataDeletion>(message, chain, signer), DataDeletion::DOMAIN),
            other => panic!("unknown type {other}"),
        };
        assert_eq!(domain["name"].as_str(), Some(domain_name), "vector {i}");
        assert_eq!(
            Domain {
                name: domain_name,
                chain_id: chain
            }
            .hash(),
            felt(&vector["domainHash"]),
            "vector {i}"
        );
        assert_eq!(hashed.struct_hash, felt(&vector["structHash"]), "vector {i}");
        assert_eq!(hashed.message_hash, felt(&vector["messageHash"]), "vector {i}");
        let signature: Signature = serde_json::from_value(vector["signature"].clone()).unwrap();
        assert!(verify(public_key, hashed.message_hash, &signature), "vector {i}");
        for changed in &hashed.changed {
            assert_ne!(*changed, hashed.message_hash, "vector {i}");
            assert!(!verify(public_key, *changed, &signature), "vector {i}");
        }
        let other = felt(&keys[1 - vector["key"].as_u64().unwrap() as usize]["publicKey"]);
        assert!(!verify(other, hashed.message_hash, &signature), "vector {i}");
    }
}

#[test]
fn every_type_hash_is_the_fixtures() {
    let fixture = fixture();
    let types = &fixture["types"];
    let ours = [
        ("Login", Login::ENCODED_TYPE, Login::type_hash()),
        ("WorldMessage", WorldMessage::ENCODED_TYPE, WorldMessage::type_hash()),
        ("Message", Message::ENCODED_TYPE, Message::type_hash()),
        ("Epoch", Epoch::ENCODED_TYPE, Epoch::type_hash()),
        ("MessagingKey", MessagingKey::ENCODED_TYPE, MessagingKey::type_hash()),
        ("JoinRequest", JoinRequest::ENCODED_TYPE, JoinRequest::type_hash()),
        ("Invitation", Invitation::ENCODED_TYPE, Invitation::type_hash()),
        ("Follow", Follow::ENCODED_TYPE, Follow::type_hash()),
        ("DataDeletion", DataDeletion::ENCODED_TYPE, DataDeletion::type_hash()),
    ];
    assert_eq!(types.as_object().unwrap().len(), ours.len());
    for (name, encoded, hash) in ours {
        assert_eq!(types[name]["encodedType"].as_str(), Some(encoded), "{name}");
        assert_eq!(hash, felt(&types[name]["typeHash"]), "{name}");
    }
}

#[test]
fn a_text_hashes_as_the_fixtures_utf8_byte_array() {
    for entry in fixture()["texts"].as_array().unwrap() {
        assert_eq!(
            string_hash(entry["text"].as_str().unwrap()),
            felt(&entry["hash"]),
            "{entry}"
        );
    }
}

#[test]
fn a_key_has_the_fixtures_public_key_and_the_counterfactual_address_of_chain() {
    let fixture = fixture();
    assert_eq!(felt(&fixture["accountClassHash"]), OZ_ACCOUNT_CLASS_HASH);
    for key in fixture["keys"].as_array().unwrap() {
        let public_key = public_key_of(felt(&key["privateKey"]));
        assert_eq!(public_key, felt(&key["publicKey"]));
        assert_eq!(account_address(public_key), felt(&key["address"]));
    }
}

/// The x of the private key times the generator (the tests' only use of a private key).
fn public_key_of(private_key: Felt) -> Felt {
    let generator = ProjectivePoint::from_affine_unchecked(GENERATOR.x(), GENERATOR.y());
    (&generator * private_key).to_affine().unwrap().x()
}

#[test]
fn a_value_out_of_range_or_a_key_off_the_curve_is_refused() {
    let fixture = fixture();
    let vector = &fixture["vectors"][0];
    let key = felt(&fixture["keys"][0]["publicKey"]);
    let hash = felt(&vector["messageHash"]);
    let signature: Signature = serde_json::from_value(vector["signature"].clone()).unwrap();
    assert!(verify(key, hash, &signature));
    let big = Felt::from(2u8).pow(251u32);
    for bad in [
        Signature {
            r: Felt::ZERO,
            ..signature
        },
        Signature {
            s: Felt::ZERO,
            ..signature
        },
        Signature { r: big, ..signature },
    ] {
        assert!(!verify(key, hash, &bad));
    }
    assert!(!verify(key, big, &signature));
    // The first x that is not a point's (y^2 = x^3 + x + beta has no root there).
    let off = (0u64..).map(Felt::from).find(|x| {
        (x.square() * *x + *x + starknet_curve::curve_params::BETA)
            .sqrt()
            .is_none()
    });
    assert!(!verify(off.unwrap(), hash, &signature));
}

#[test]
fn the_fixtures_edge_signatures_are_judged_as_starknet_js_judges_them() {
    // Private key 1, nonce 1: s = 2^251 + 1 (valid, below the curve's order), then s = the order (refused).
    let edges = fixture()["edgeSignatures"].as_array().unwrap().clone();
    assert_eq!(edges.len(), 2);
    for edge in &edges {
        let signature = Signature {
            r: felt(&edge["r"]),
            s: felt(&edge["s"]),
        };
        let valid = verify(felt(&edge["publicKey"]), felt(&edge["hash"]), &signature);
        assert_eq!(Some(valid), edge["valid"].as_bool(), "{}", edge["about"]);
    }
    assert_eq!(edges[0]["valid"].as_bool(), Some(true));
}

#[test]
fn a_message_reads_back_as_its_json_and_refuses_a_loose_number() {
    let vector = &fixture()["vectors"][6]["typedData"]["message"];
    let message: Message = serde_json::from_value(vector.clone()).unwrap();
    let again: Message = serde_json::from_value(serde_json::to_value(&message).unwrap()).unwrap();
    assert_eq!(again, message);
    for (field, bad) in [
        ("counter", "0x12"),
        ("counter", "-1"),
        ("counter", ""),
        ("at", "18446744073709551616"),
    ] {
        let mut altered = vector.clone();
        altered[field] = Value::String(bad.into());
        assert!(serde_json::from_value::<Message>(altered).is_err(), "{field} {bad}");
    }
    let mut altered = vector.clone();
    altered["sealed"] = serde_json::json!({ "low": "0x1", "high": "0x100000000000000000000000000000000" });
    assert!(serde_json::from_value::<Message>(altered).is_err());
}

#[test]
fn a_short_string_is_31_ascii_bytes_at_most() {
    assert_eq!(
        short_string("SN_SEPOLIA").unwrap(),
        Felt::from_hex("0x534e5f5345504f4c4941").unwrap()
    );
    assert!(short_string(&"x".repeat(31)).is_ok());
    assert_eq!(short_string(&"x".repeat(32)), Err(NotShortString));
    assert_eq!(short_string("é"), Err(NotShortString));
    assert_eq!(
        U256::from_be_bytes(&[0xff; 32]),
        U256 {
            low: u128::MAX,
            high: u128::MAX
        }
    );
}
