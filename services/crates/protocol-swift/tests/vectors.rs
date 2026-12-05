//! The Swift bindings' functions against the shared vectors, on the Rust side (#1222): the same checks as the Swift
//! package's test (services/swift/Tests), so that a fault of this layer shows on Linux before the macOS job.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use paved_protocol_swift::*;
use serde_json::Value;

fn fixture(text: &str) -> Value {
    serde_json::from_str(text).unwrap()
}

fn bytes(value: &Value) -> Vec<u8> {
    let hex = value.as_str().unwrap();
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn str(value: &Value) -> &str {
    value.as_str().unwrap()
}

fn header(h: &Value) -> Header {
    let scope = match h.get("epoch") {
        Some(epoch) => Scope::Guild {
            epoch: epoch.as_u64().unwrap(),
        },
        None => Scope::Private {
            first: h["versions"][0].as_u64().unwrap(),
            second: h["versions"][1].as_u64().unwrap(),
        },
    };
    Header {
        conversation: str(&h["conversation"]).into(),
        sender: str(&h["sender"]).into(),
        scope,
        at: h["at"].as_u64().unwrap(),
        counter: h["counter"].as_u64().unwrap(),
        reply_to: h.get("replyTo").map(|r| str(r).into()),
    }
}

fn sealed(e: &Value) -> SealedMessage {
    SealedMessage {
        nonce: bytes(&e["nonce"]),
        commitment: bytes(&e["commitment"]),
        ciphertext: bytes(&e["ciphertext"]),
    }
}

#[test]
fn every_typed_data_vector_hashes_and_verifies() {
    let f = fixture(include_str!("../../../fixtures/typed-data.json"));
    let vectors = f["vectors"].as_array().unwrap();
    assert_eq!(vectors.len(), 18);
    for v in vectors {
        let key = &f["keys"][v["key"].as_u64().unwrap() as usize];
        let data = &v["typedData"];
        let message = data["message"].to_string();
        let chain = str(&data["domain"]["chainId"]);
        let hashes = typed_hashes(str(&data["primaryType"]), &message, chain, str(&key["address"])).unwrap();
        assert_eq!(hashes.domain_hash, str(&v["domainHash"]));
        assert_eq!(hashes.struct_hash, str(&v["structHash"]));
        assert_eq!(hashes.message_hash, str(&v["messageHash"]));
        let (r, s) = (str(&v["signature"]["r"]), str(&v["signature"]["s"]));
        assert!(verify(str(&key["publicKey"]), &hashes.message_hash, r, s).unwrap());
        assert!(!verify(str(&key["publicKey"]), str(&v["domainHash"]), r, s).unwrap());
    }
    for edge in f["edgeSignatures"].as_array().unwrap() {
        let ok = verify(
            str(&edge["publicKey"]),
            str(&edge["hash"]),
            str(&edge["r"]),
            str(&edge["s"]),
        );
        assert_eq!(ok.unwrap(), edge["valid"].as_bool().unwrap(), "{}", edge["about"]);
    }
    assert_eq!(
        typed_hashes("Nope", "{}", "SN_SEPOLIA", "0x1"),
        Err(ProtocolError::MessageType)
    );
}

#[test]
fn every_key_conversation_envelope_epoch_and_safety_code() {
    let f = fixture(include_str!("../../../fixtures/e2e.json"));
    for k in f["keys"].as_object().unwrap().values() {
        assert_eq!(hex(&public_key(&bytes(&k["secretKey"])).unwrap()), str(&k["publicKey"]));
    }
    for c in f["conversations"].as_array().unwrap() {
        let (mine, theirs) = (&f["keys"][str(&c["mine"])], &f["keys"][str(&c["theirs"])]);
        let first = str(&c["conversation"]).split(':').nth(1) == Some(str(&c["me"]));
        assert_eq!(mine_first(str(&c["conversation"]), str(&c["me"])).unwrap(), first);
        let (version, their_version) = (mine["version"].as_u64().unwrap(), theirs["version"].as_u64().unwrap());
        let key = conversation_key(
            str(&c["conversation"]),
            str(&c["me"]),
            &bytes(&mine["secretKey"]),
            version,
            &bytes(&theirs["publicKey"]),
            their_version,
        );
        assert_eq!(hex(&key.unwrap()), str(&c["key"]));
    }
    let key = bytes(&f["conversations"][0]["key"]);
    for e in f["envelopes"].as_array().unwrap() {
        let h = &e["header"];
        let opened = open(&key, header(h), sealed(e)).unwrap();
        assert_eq!(
            (hex(&opened.franking_key), opened.text.as_str()),
            (str(&e["frankingKey"]).into(), str(&e["text"]))
        );
        let (conversation, sender, at) = (str(&h["conversation"]), str(&h["sender"]), h["at"].as_u64().unwrap());
        let franking = bytes(&e["frankingKey"]);
        assert!(
            check_commitment(
                str(&e["text"]),
                &franking,
                conversation,
                sender,
                at,
                &bytes(&e["commitment"])
            )
            .unwrap()
        );
        let again = seal(&key, header(h), str(&e["text"]), &[7; 56]).unwrap();
        assert_eq!(open(&key, header(h), again).unwrap().text, str(&e["text"]));
        let mut flipped = sealed(e);
        flipped.ciphertext[0] ^= 1;
        assert_eq!(open(&key, header(h), flipped).unwrap_err(), ProtocolError::Unreadable);
    }
    let h = header(&f["envelopes"][0]["header"]);
    assert_eq!(seal(&key, h, "x", &[7; 55]).unwrap_err(), ProtocolError::Size);
    for e in f["epochs"].as_array().unwrap() {
        let (conversation, epoch) = (str(&e["conversation"]), e["epoch"].as_u64().unwrap());
        let commitment = bytes(&e["keyCommitment"]);
        for w in e["wraps"].as_array().unwrap() {
            let wrapped = WrappedKey {
                enc: bytes(&w["enc"]),
                ciphertext: bytes(&w["ciphertext"]),
            };
            let (secret, version) = (
                bytes(&f["keys"][str(&w["member"])]["secretKey"]),
                w["version"].as_u64().unwrap(),
            );
            let opened = open_epoch_key(
                wrapped,
                conversation,
                epoch,
                str(&w["player"]),
                &secret,
                version,
                &commitment,
            );
            assert_eq!(hex(&opened.unwrap()), str(&e["key"]));
        }
        let epoch_key = bytes(&e["key"]);
        assert_eq!(
            hex(&epoch_key_commitment(&epoch_key, conversation, epoch).unwrap()),
            str(&e["keyCommitment"])
        );
        let message_key = guild_message_key(&epoch_key, conversation, epoch).unwrap();
        assert_eq!(hex(&message_key), str(&e["messageKey"]));
        let envelope = &e["envelope"];
        let opened = open(&message_key, header(&envelope["header"]), sealed(envelope)).unwrap();
        assert_eq!(opened.text, str(&envelope["text"]));
        let w = &e["wraps"][0];
        let (player, version) = (str(&w["player"]), w["version"].as_u64().unwrap());
        let wrap = wrap_key(
            &epoch_key,
            conversation,
            epoch,
            player,
            &bytes(&w["publicKey"]),
            version,
            &bytes(&w["ikm"]),
        );
        let wrap = wrap.unwrap();
        assert_eq!(
            hex(&wrap.enc) + &hex(&wrap.ciphertext),
            format!("{}{}", str(&w["enc"]), str(&w["ciphertext"]))
        );
    }
    for s in f["safety"].as_array().unwrap() {
        let (a, b) = (&f["keys"][str(&s["a"])], &f["keys"][str(&s["b"])]);
        let code = safety_code(&bytes(&a["publicKey"]), &bytes(&b["publicKey"])).unwrap();
        assert_eq!(code, str(&s["code"]));
    }
}
