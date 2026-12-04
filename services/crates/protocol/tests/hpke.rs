//! HPKE's base mode against RFC 9180's vector of the suite (A.2.1), as `services/fixtures/e2e.json` copies it (#1220
//! part 2); game-core's `e2e.ts` passes the same vector.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use paved_protocol::e2e::E2eError;
use paved_protocol::hpke::{open_base, seal_base};
use serde_json::Value;

fn hex(value: &Value) -> Vec<u8> {
    let text = value.as_str().unwrap();
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
        .collect()
}

/// Fixed randomness: `bytes`, drawn in order.
fn draws(bytes: Vec<u8>) -> impl FnMut(&mut [u8]) {
    let mut stream = bytes.into_iter();
    move |out: &mut [u8]| out.iter_mut().for_each(|b| *b = stream.next().unwrap())
}

#[test]
fn hpke_matches_rfc_9180_for_its_suite() {
    let f: Value = serde_json::from_str(include_str!("../../../fixtures/e2e.json")).unwrap();
    let v = &f["hpke"];
    let pk: [u8; 32] = hex(&v["pkRm"]).try_into().unwrap();
    let sk: [u8; 32] = hex(&v["skRm"]).try_into().unwrap();
    let (info, aad, pt) = (hex(&v["info"]), hex(&v["aad"]), hex(&v["pt"]));
    let (enc, ct) = seal_base(&pk, &info, &aad, &pt, &mut draws(hex(&v["ikmE"]))).unwrap();
    assert_eq!(enc.to_vec(), hex(&v["enc"]));
    assert_eq!(ct, hex(&v["ct"]));
    assert_eq!(*open_base(&enc, &sk, &info, &aad, &ct).unwrap(), pt);

    // Another aad, info, key, enc or ciphertext: unreadable.
    let refused = Some(E2eError::Unreadable);
    assert_eq!(open_base(&enc, &sk, &info, b"Count-1", &ct).err(), refused);
    assert_eq!(open_base(&enc, &sk, b"", &aad, &ct).err(), refused);
    assert_eq!(open_base(&enc, &[7; 32], &info, &aad, &ct).err(), refused);
    let mut changed = enc;
    changed[0] ^= 1;
    assert!(open_base(&changed, &sk, &info, &aad, &ct).is_err());
    let mut cut = ct.clone();
    cut[0] ^= 1;
    assert_eq!(open_base(&enc, &sk, &info, &aad, &cut).err(), refused);
    assert_eq!(open_base(&enc, &sk, &info, &aad, &ct[..15]).err(), Some(E2eError::Size));
    // A small-order recipient gives a known secret: refused.
    assert_eq!(
        seal_base(&[0; 32], &info, &aad, &pt, &mut draws(vec![1; 32])).err(),
        Some(E2eError::SmallOrder)
    );
}
