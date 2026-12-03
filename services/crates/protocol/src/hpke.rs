//! HPKE's base mode, single-shot (RFC 9180, sections 4, 5.1 and 6.1), for the one suite of `messaging-encryption.md`
//! 2.3: KEM `0x0020` DHKEM(X25519, HKDF-SHA256), KDF `0x0001` HKDF-SHA256, AEAD `0x0003` ChaCha20Poly1305. Written on the
//! crate's primitives (no HPKE crate: the maintained one pulls an `x25519-dalek` that cargo-deny refuses) and checked
//! against the RFC's vectors for this suite (Appendix A.2.1, `tests/epoch.rs`), as game-core's `e2e.ts` is.
//!
//! The ephemeral key comes from the caller's [`Randomness`]: 32 bytes of `ikmE`, through `DeriveKeyPair` (7.1.3).

use crate::e2e::{E2eError, KEY_BYTES, Randomness, TAG_BYTES};
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use hkdf::Hkdf;
use sha2::Sha256;
use x25519_dalek::{PublicKey as XPublic, StaticSecret};
use zeroize::{Zeroize, Zeroizing};

/// `enc`: the ephemeral public key.
pub const ENC_BYTES: usize = 32;
/// ChaCha20Poly1305's nonce in HPKE (`Nn`).
const NONCE_BYTES: usize = 12;
/// The KEM's `suite_id`: `"KEM" || I2OSP(kem_id, 2)`.
const KEM_SUITE: &[u8] = b"KEM\x00\x20";
/// HPKE's `suite_id`: `"HPKE" || kem_id || kdf_id || aead_id`.
const HPKE_SUITE: &[u8] = b"HPKE\x00\x20\x00\x01\x00\x03";

/// `LabeledExtract(salt, label, ikm)`: HKDF-Extract of `"HPKE-v1" || suite_id || label || ikm`.
fn labeled_extract(suite: &[u8], salt: &[u8], label: &[u8], ikm: &[u8]) -> Zeroizing<[u8; KEY_BYTES]> {
    let mut labeled = Zeroizing::new([b"HPKE-v1".as_slice(), suite, label, ikm].concat());
    let (prk, _) = Hkdf::<Sha256>::extract(Some(salt), &labeled);
    labeled.zeroize();
    Zeroizing::new(prk.into())
}

/// `LabeledExpand(prk, label, info, L)`: HKDF-Expand with `I2OSP(L, 2) || "HPKE-v1" || suite_id || label || info`.
fn labeled_expand<const L: usize>(
    suite: &[u8],
    prk: &[u8; KEY_BYTES],
    label: &[u8],
    info: &[u8],
) -> Result<Zeroizing<[u8; L]>, E2eError> {
    let length = u16::try_from(L).map_err(|_| E2eError::Size)?.to_be_bytes();
    let labeled = [length.as_slice(), b"HPKE-v1", suite, label, info].concat();
    let mut out = Zeroizing::new([0; L]);
    // A 32-byte PRK and at most 255 blocks of output: never refused.
    let hkdf = Hkdf::<Sha256>::from_prk(prk).map_err(|_| E2eError::Size)?;
    hkdf.expand(&labeled, out.as_mut()).map_err(|_| E2eError::Size)?;
    Ok(out)
}

/// DHKEM's `DeriveKeyPair(ikm)` for X25519 (7.1.3): the private key is `LabeledExpand(dkp_prk, "sk", "", 32)`.
fn derive_key_pair(ikm: &[u8]) -> Result<(StaticSecret, [u8; KEY_BYTES]), E2eError> {
    let prk = labeled_extract(KEM_SUITE, b"", b"dkp_prk", ikm);
    let sk = labeled_expand::<KEY_BYTES>(KEM_SUITE, &prk, b"sk", b"")?;
    let secret = StaticSecret::from(*sk);
    let public = XPublic::from(&secret).to_bytes();
    Ok((secret, public))
}

/// DHKEM's shared secret: `ExtractAndExpand(DH(sk, pk), enc || pkR)`; refuses a public key of small order (4.1).
fn shared_secret(
    secret: &StaticSecret,
    theirs: &[u8; KEY_BYTES],
    enc: &[u8; ENC_BYTES],
    recipient: &[u8; KEY_BYTES],
) -> Result<Zeroizing<[u8; KEY_BYTES]>, E2eError> {
    let dh = secret.diffie_hellman(&XPublic::from(*theirs));
    if !dh.was_contributory() {
        return Err(E2eError::SmallOrder);
    }
    let prk = labeled_extract(KEM_SUITE, b"", b"eae_prk", dh.as_bytes());
    let context = [enc.as_slice(), recipient].concat();
    labeled_expand(KEM_SUITE, &prk, b"shared_secret", &context)
}

/// The base mode's key schedule (5.1): the AEAD's key, and its nonce for the sequence number 0 (the only one sealed).
fn key_schedule(shared: &[u8; KEY_BYTES], info: &[u8]) -> Result<(ChaCha20Poly1305, [u8; NONCE_BYTES]), E2eError> {
    let psk_id_hash = labeled_extract(HPKE_SUITE, b"", b"psk_id_hash", b"");
    let info_hash = labeled_extract(HPKE_SUITE, b"", b"info_hash", info);
    let context = [[0u8].as_slice(), psk_id_hash.as_ref(), info_hash.as_ref()].concat();
    let secret = labeled_extract(HPKE_SUITE, shared, b"secret", b"");
    let key = labeled_expand::<KEY_BYTES>(HPKE_SUITE, &secret, b"key", &context)?;
    let nonce = labeled_expand::<NONCE_BYTES>(HPKE_SUITE, &secret, b"base_nonce", &context)?;
    Ok((ChaCha20Poly1305::new(key.as_ref().into()), *nonce))
}

/// `SealBase(pkR, info, aad, pt)` (6.1): `enc` and the ciphertext (the plaintext's length and a 16-byte tag).
pub fn seal_base(
    recipient: &[u8; KEY_BYTES],
    info: &[u8],
    aad: &[u8],
    plaintext: &[u8],
    random: &mut impl Randomness,
) -> Result<([u8; ENC_BYTES], Vec<u8>), E2eError> {
    let mut ikm = Zeroizing::new([0; KEY_BYTES]);
    random.fill(ikm.as_mut());
    let (ephemeral, enc) = derive_key_pair(ikm.as_ref())?;
    let shared = shared_secret(&ephemeral, recipient, &enc, recipient)?;
    let (aead, nonce) = key_schedule(&shared, info)?;
    let payload = Payload { msg: plaintext, aad };
    let ciphertext = aead
        .encrypt(Nonce::from_slice(&nonce), payload)
        .map_err(|_| E2eError::TooLong)?;
    Ok((enc, ciphertext))
}

/// `OpenBase(enc, skR, info, aad, ct)` (6.1): the plaintext, or [`E2eError::Unreadable`].
pub fn open_base(
    enc: &[u8; ENC_BYTES],
    secret: &[u8; KEY_BYTES],
    info: &[u8],
    aad: &[u8],
    ciphertext: &[u8],
) -> Result<Zeroizing<Vec<u8>>, E2eError> {
    if ciphertext.len() < TAG_BYTES {
        return Err(E2eError::Size);
    }
    let secret = StaticSecret::from(*secret);
    let recipient = XPublic::from(&secret).to_bytes();
    let shared = shared_secret(&secret, enc, enc, &recipient)?;
    let (aead, nonce) = key_schedule(&shared, info)?;
    let payload = Payload { msg: ciphertext, aad };
    aead.decrypt(Nonce::from_slice(&nonce), payload)
        .map(Zeroizing::new)
        .map_err(|_| E2eError::Unreadable)
}
