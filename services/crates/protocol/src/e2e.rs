//! The end-to-end encryption of the private conversations (`messaging-encryption.md` 2 and 5, #1220 part 1): the
//! messaging key pairs (X25519), a private conversation's key (HKDF-SHA-256), and sealing and opening a message
//! (XChaCha20-Poly1305, padded to 1,024 bytes, with its franking key inside and its commitment beside it). The same
//! scheme as game-core's `social/e2e.ts`; the shared vectors are `services/fixtures/e2e.json`.
//!
//! Nothing here reads a clock or a random source: a time is the caller's, and every random value comes from the
//! [`Randomness`] the caller passes. Secrets (a private key, a conversation's key, the padded text) are zeroed on drop.

use crate::franking::{FrankingKey, commitment, json_string};
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use sha2::{Digest, Sha256};
use starknet_types_core::felt::Felt;
use x25519_dalek::{PublicKey as XPublic, StaticSecret};
use zeroize::{Zeroize, Zeroizing};

/// A key (X25519's, a conversation's, a franking key), in bytes.
pub const KEY_BYTES: usize = 32;
/// XChaCha20-Poly1305's nonce: 24 random bytes.
pub const NONCE_BYTES: usize = 24;
/// Poly1305's tag, at the ciphertext's end.
pub const TAG_BYTES: usize = 16;
/// A sealed message's plain part, padded to this length whatever its text.
pub const PADDED_BYTES: usize = 1024;
/// A sealed message's ciphertext: the padded part and the tag.
pub const CIPHERTEXT_BYTES: usize = PADDED_BYTES + TAG_BYTES;

/// Why an operation of the encryption is refused. Opening never says more than [`E2eError::Unreadable`]: a wrong key,
/// a changed header, nonce or ciphertext and a broken commitment read alike.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum E2eError {
    /// A key, a nonce or a ciphertext of the wrong length.
    Size,
    /// A key's version below 1.
    Version,
    /// A public key of small order: the shared secret would be known to anyone.
    SmallOrder,
    /// Not a private conversation's id, or `me` is not one of its players.
    NotPrivate,
    /// The text does not fit the padded part.
    TooLong,
    /// The message does not open under this key and header.
    Unreadable,
    /// A revealed text and franking key that do not give the signed commitment, or an epoch's key that does not give
    /// its signed key commitment.
    Commitment,
    /// An epoch's wraps out of order, or not those its signed record hashes.
    Epoch,
}

/// The caller's random source: the platform's CSPRNG in a client, a fixed stream in a test.
pub trait Randomness {
    fn fill(&mut self, out: &mut [u8]);
}

impl<F: FnMut(&mut [u8])> Randomness for F {
    fn fill(&mut self, out: &mut [u8]) {
        self(out)
    }
}

/// A messaging key as the directory serves it: its public part and version.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PublicKey {
    pub version: u64,
    pub bytes: [u8; KEY_BYTES],
}

/// A player's messaging key (X25519) with its version (1, then one more at each change). The private part is zeroed on
/// drop and never printed.
pub struct KeyPair {
    secret: StaticSecret,
    public: PublicKey,
}

impl KeyPair {
    /// The pair of a 32-byte private key (X25519 clamps it).
    pub fn from_secret(mut secret: [u8; KEY_BYTES], version: u64) -> Result<Self, E2eError> {
        let secret_key = StaticSecret::from(secret);
        secret.zeroize();
        if version < 1 {
            return Err(E2eError::Version);
        }
        let bytes = XPublic::from(&secret_key).to_bytes();
        Ok(Self {
            secret: secret_key,
            public: PublicKey { version, bytes },
        })
    }

    /// A new pair, from 32 bytes of `random`.
    pub fn generate(version: u64, random: &mut impl Randomness) -> Result<Self, E2eError> {
        let mut secret = [0; KEY_BYTES];
        random.fill(&mut secret);
        Self::from_secret(secret, version)
    }

    /// A pair derived from a label by SHA-256, the same on every device (game-core's `labelledKeyPair`): for a fixture or
    /// the mock's players, never for a real player.
    pub fn labelled(label: &str, version: u64) -> Result<Self, E2eError> {
        let seed = Sha256::digest(format!("paved/labelled-key/v1|{label}|{version}"));
        Self::from_secret(seed.into(), version)
    }

    pub fn public(&self) -> PublicKey {
        self.public
    }

    /// The private part's bytes, for the key ring's storage (out of this crate).
    pub fn secret_bytes(&self) -> Zeroizing<[u8; KEY_BYTES]> {
        Zeroizing::new(self.secret.to_bytes())
    }

    /// X25519 with `theirs`, refused when it gives the all-zero secret (a public key of small order, RFC 7748 6.1).
    fn shared(&self, theirs: &[u8; KEY_BYTES]) -> Result<Zeroizing<[u8; KEY_BYTES]>, E2eError> {
        let shared = self.secret.diffie_hellman(&XPublic::from(*theirs));
        if !shared.was_contributory() {
            return Err(E2eError::SmallOrder);
        }
        Ok(Zeroizing::new(shared.to_bytes()))
    }
}

impl std::fmt::Debug for KeyPair {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("KeyPair")
            .field("public", &self.public)
            .finish_non_exhaustive()
    }
}

/// A conversation's key: 32 bytes, zeroed on drop.
pub struct SymmetricKey(Zeroizing<[u8; KEY_BYTES]>);

impl SymmetricKey {
    pub fn from_bytes(bytes: [u8; KEY_BYTES]) -> Self {
        Self(Zeroizing::new(bytes))
    }

    pub fn as_bytes(&self) -> &[u8; KEY_BYTES] {
        &self.0
    }
}

/// A player's key in a conversation's id and a header: an address as minimal lowercase hexadecimal (game-core's
/// `playerKey`).
pub fn player_key(address: Felt) -> String {
    address.to_hex_string()
}

/// The two players of a private conversation's id (`dm:<a>:<b>`, sorted, distinct), and which one `me` is.
fn private_side(conversation: &str, me: Felt) -> Result<bool, E2eError> {
    let mut parts = conversation.strip_prefix("dm:").ok_or(E2eError::NotPrivate)?.split(':');
    let (Some(a), Some(b), None) = (parts.next(), parts.next(), parts.next()) else {
        return Err(E2eError::NotPrivate);
    };
    let me = player_key(me);
    match (a < b, me == a, me == b) {
        (true, true, _) => Ok(true),
        (true, _, true) => Ok(false),
        _ => Err(E2eError::NotPrivate),
    }
}

/// Both keys' versions of a private conversation in its players' order, as `me` sees them: what its headers carry.
pub fn private_versions(conversation: &str, me: Felt, mine: u64, theirs: u64) -> Result<[u64; 2], E2eError> {
    Ok(if private_side(conversation, me)? {
        [mine, theirs]
    } else {
        [theirs, mine]
    })
}

/// A private conversation's key: `HKDF-SHA-256(ikm = X25519(mine, theirs), salt = the conversation's id,
/// info = 'paved/dm/v1' || both public keys || both versions)`, the keys and versions (8 bytes big-endian each) in the
/// conversation's order, so that both players derive the same key.
pub fn conversation_key(
    conversation: &str,
    me: Felt,
    mine: &KeyPair,
    theirs: &PublicKey,
) -> Result<SymmetricKey, E2eError> {
    let first = private_side(conversation, me)?;
    let (a, b) = if first {
        (&mine.public, theirs)
    } else {
        (theirs, &mine.public)
    };
    let mut info = Vec::with_capacity(11 + 2 * KEY_BYTES + 16);
    info.extend_from_slice(b"paved/dm/v1");
    info.extend_from_slice(&a.bytes);
    info.extend_from_slice(&b.bytes);
    info.extend_from_slice(&a.version.to_be_bytes());
    info.extend_from_slice(&b.version.to_be_bytes());
    let shared = mine.shared(&theirs.bytes)?;
    let mut key = Zeroizing::new([0; KEY_BYTES]);
    Hkdf::<Sha256>::new(Some(conversation.as_bytes()), shared.as_ref())
        .expand(&info, key.as_mut())
        .map_err(|_| E2eError::Size)?;
    Ok(SymmetricKey(key))
}

/// What a header seals for: a private conversation's two versions (`private_versions`) or a guild's epoch.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    Private { versions: [u64; 2] },
    Guild { epoch: u64 },
}

/// A message's header, in clear beside its ciphertext: its conversation, sender, scope, time (seconds), the sender's
/// counter (from 1), and for a reply the answered message's id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Header {
    pub conversation: String,
    pub sender: Felt,
    pub scope: Scope,
    pub at: u64,
    pub counter: u64,
    pub reply_to: Option<String>,
}

impl Header {
    /// The associated data (game-core's `headerBytes`): the JSON array `["paved/e2e/v1", conversation, sender, scope,
    /// at, counter]`, the reply's target appended only for a reply.
    pub fn associated_data(&self) -> Vec<u8> {
        let scope = match self.scope {
            Scope::Private { versions: [a, b] } => format!(r#"["dm",{a},{b}]"#),
            Scope::Guild { epoch } => format!(r#"["guild",{epoch}]"#),
        };
        let mut out = format!(
            r#"["paved/e2e/v1",{},{},{scope},{},{}"#,
            json_string(&self.conversation),
            json_string(&player_key(self.sender)),
            self.at,
            self.counter
        );
        if let Some(reply_to) = &self.reply_to {
            out.push(',');
            out.push_str(&json_string(reply_to));
        }
        out.push(']');
        out.into_bytes()
    }
}

/// A sealed message's bytes: the nonce, the ciphertext (its tag at the end) and the franking commitment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Sealed {
    pub nonce: [u8; NONCE_BYTES],
    pub ciphertext: Vec<u8>,
    pub commitment: [u8; KEY_BYTES],
}

/// An opened message: its text and the franking key a report reveals.
#[derive(Debug, PartialEq, Eq)]
pub struct Opened {
    pub text: String,
    pub franking_key: FrankingKey,
}

/// The text and franking key padded to [`PADDED_BYTES`]: the text's length on 2 bytes, the text, the key, zeros.
fn pad(text: &str, franking_key: &FrankingKey) -> Result<Zeroizing<Vec<u8>>, E2eError> {
    let bytes = text.as_bytes();
    let length = u16::try_from(bytes.len()).map_err(|_| E2eError::TooLong)?;
    if 2 + bytes.len() + KEY_BYTES > PADDED_BYTES {
        return Err(E2eError::TooLong);
    }
    let mut out = Zeroizing::new(vec![0; PADDED_BYTES]);
    out[..2].copy_from_slice(&length.to_be_bytes());
    out[2..2 + bytes.len()].copy_from_slice(bytes);
    out[2 + bytes.len()..2 + bytes.len() + KEY_BYTES].copy_from_slice(franking_key.as_bytes());
    Ok(out)
}

fn unpad(padded: &[u8]) -> Option<(String, FrankingKey)> {
    let length = usize::from(u16::from_be_bytes([*padded.first()?, *padded.get(1)?]));
    let end = 2 + length + KEY_BYTES;
    if padded.len() != PADDED_BYTES || end > PADDED_BYTES || padded[end..].iter().any(|&b| b != 0) {
        return None;
    }
    let text = std::str::from_utf8(&padded[2..2 + length]).ok()?.to_owned();
    let key: [u8; KEY_BYTES] = padded[2 + length..end].try_into().ok()?;
    Some((text, FrankingKey::from_bytes(key)))
}

/// Seals a message (its text as typed, before the word filter): a random franking key then a random nonce, the text
/// and key padded, XChaCha20-Poly1305 under `key` with the header as associated data, and the commitment.
pub fn seal(key: &SymmetricKey, header: &Header, text: &str, random: &mut impl Randomness) -> Result<Sealed, E2eError> {
    let mut franking = [0; KEY_BYTES];
    random.fill(&mut franking);
    let franking_key = FrankingKey::from_bytes(franking);
    franking.zeroize();
    let mut nonce = [0; NONCE_BYTES];
    random.fill(&mut nonce);
    let padded = pad(text, &franking_key)?;
    let aad = header.associated_data();
    let payload = Payload {
        msg: padded.as_ref(),
        aad: &aad,
    };
    let ciphertext = XChaCha20Poly1305::new(key.as_bytes().into())
        .encrypt(XNonce::from_slice(&nonce), payload)
        .map_err(|_| E2eError::TooLong)?;
    let commitment = commitment(&franking_key, text, &header.conversation, header.sender, header.at)?;
    Ok(Sealed {
        nonce,
        ciphertext,
        commitment,
    })
}

/// Opens a message with its conversation's key, or [`E2eError::Unreadable`]: a wrong key, a changed header, nonce or
/// ciphertext, a malformed padding, or a commitment its text and franking key do not give.
pub fn open(key: &SymmetricKey, header: &Header, sealed: &Sealed) -> Result<Opened, E2eError> {
    if sealed.ciphertext.len() != CIPHERTEXT_BYTES {
        return Err(E2eError::Size);
    }
    let aad = header.associated_data();
    let payload = Payload {
        msg: &sealed.ciphertext,
        aad: &aad,
    };
    let padded = Zeroizing::new(
        XChaCha20Poly1305::new(key.as_bytes().into())
            .decrypt(XNonce::from_slice(&sealed.nonce), payload)
            .map_err(|_| E2eError::Unreadable)?,
    );
    let (text, franking_key) = unpad(&padded).ok_or(E2eError::Unreadable)?;
    let opened = Opened { text, franking_key };
    crate::franking::check_commitment(
        &opened,
        &header.conversation,
        header.sender,
        header.at,
        &sealed.commitment,
    )
    .map_err(|_| E2eError::Unreadable)?;
    Ok(opened)
}

/// The safety code of two public keys, the same for both players (game-core's `safetyCode`, `messaging-encryption.md`
/// 9): `SHA-256('paved/safety/v1' || the smaller key || the other)`, its first 20 bytes read as 4 numbers of 5 bytes
/// (big-endian), each written as its last 5 decimal digits; the groups joined by a space.
pub fn safety_code(a: &[u8; KEY_BYTES], b: &[u8; KEY_BYTES]) -> String {
    let (x, y) = if a <= b { (a, b) } else { (b, a) };
    let hash = Sha256::new()
        .chain_update(b"paved/safety/v1")
        .chain_update(x)
        .chain_update(y)
        .finalize();
    hash[..20]
        .chunks(5)
        .map(|group| {
            let n = group.iter().fold(0u64, |n, &byte| (n << 8) | u64::from(byte));
            format!("{:05}", n % 100_000)
        })
        .collect::<Vec<_>>()
        .join(" ")
}
