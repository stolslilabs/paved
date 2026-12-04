//! A guild's epochs (`messaging-encryption.md` 2.3 and 6, #1220 part 4): a random 32-byte key per epoch, wrapped for
//! each member's messaging key with HPKE's base mode ([`crate::hpke`]), its commitment, the key its messages are sealed
//! with, and the service's check of a record with no key (the sizes, the order, the signed `members` and `wraps`
//! hashes). The same scheme as game-core's `social/e2e.ts`; the shared vectors are `services/fixtures/e2e.json`.
//!
//! A guild's conversation is `guild:<id>`; an epoch's number counts from 1.

use crate::Epoch;
use crate::U256;
use crate::e2e::{E2eError, KEY_BYTES, KeyPair, PublicKey, Randomness, SymmetricKey, TAG_BYTES, player_key};
use crate::franking::json_string;
use crate::hpke::{self, ENC_BYTES};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use starknet_types_core::felt::Felt;
use zeroize::Zeroizing;

/// HPKE's `info` of every wrap.
pub const WRAP_INFO: &[u8] = b"paved/epoch/v1";
/// A wrap's ciphertext: the 32-byte key and ChaCha20Poly1305's tag.
pub const WRAP_CIPHERTEXT_BYTES: usize = KEY_BYTES + TAG_BYTES;

/// A guild's conversation id.
pub fn guild_conversation(guild: u128) -> String {
    format!("guild:{guild}")
}

/// An epoch's key wrapped for one member's messaging key version: HPKE's `enc` and ciphertext.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Wrap {
    pub member: Felt,
    pub version: u64,
    pub enc: [u8; ENC_BYTES],
    pub ciphertext: Vec<u8>,
}

/// A wrap's associated data, the epoch's header (game-core's `wrapHeader`): the JSON array `["paved/epoch/v1",
/// conversation, epoch, member, version]`, so that a wrap opens for no other guild, epoch, member or key version.
pub fn wrap_associated_data(guild: u128, epoch: u64, member: Felt, version: u64) -> Vec<u8> {
    format!(
        r#"["paved/epoch/v1",{},{epoch},{},{version}]"#,
        json_string(&guild_conversation(guild)),
        json_string(&player_key(member))
    )
    .into_bytes()
}

/// A new epoch's key: 32 bytes of `random`.
pub fn new_key(random: &mut impl Randomness) -> SymmetricKey {
    let mut key = Zeroizing::new([0; KEY_BYTES]);
    random.fill(key.as_mut());
    SymmetricKey::from_bytes(*key)
}

/// Wraps an epoch's key for `member`'s public key: `SealBase(pkR, 'paved/epoch/v1', header, key)`, its ephemeral key
/// from 32 bytes of `random`.
pub fn wrap(
    key: &SymmetricKey,
    guild: u128,
    epoch: u64,
    member: Felt,
    recipient: &PublicKey,
    random: &mut impl Randomness,
) -> Result<Wrap, E2eError> {
    if recipient.version < 1 {
        return Err(E2eError::Version);
    }
    let aad = wrap_associated_data(guild, epoch, member, recipient.version);
    let (enc, ciphertext) = hpke::seal_base(&recipient.bytes, WRAP_INFO, &aad, key.as_bytes(), random)?;
    Ok(Wrap {
        member,
        version: recipient.version,
        enc,
        ciphertext,
    })
}

/// Unwraps an epoch's key with the member's key pair of the wrap's version, or [`E2eError::Unreadable`]: another key,
/// guild, epoch or member, or a changed `enc` or ciphertext.
pub fn unwrap(wrap: &Wrap, guild: u128, epoch: u64, mine: &KeyPair) -> Result<SymmetricKey, E2eError> {
    if wrap.ciphertext.len() != WRAP_CIPHERTEXT_BYTES {
        return Err(E2eError::Size);
    }
    if mine.public().version != wrap.version {
        return Err(E2eError::Unreadable);
    }
    let aad = wrap_associated_data(guild, epoch, wrap.member, wrap.version);
    let plain = hpke::open_base(&wrap.enc, &mine.secret_bytes(), WRAP_INFO, &aad, &wrap.ciphertext)?;
    let key: Zeroizing<[u8; KEY_BYTES]> =
        Zeroizing::new(plain.as_slice().try_into().map_err(|_| E2eError::Unreadable)?);
    Ok(SymmetricKey::from_bytes(*key))
}

fn commit(key: &SymmetricKey, guild: u128, epoch: u64) -> Result<Hmac<Sha256>, E2eError> {
    // HMAC takes a key of any length: this never fails.
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(key.as_bytes()).map_err(|_| E2eError::Size)?;
    let conversation = guild_conversation(guild);
    let fields: [&[u8]; 3] = [b"paved/epoch/commit", conversation.as_bytes(), &epoch.to_be_bytes()];
    for field in fields {
        // A field is at most a guild's id, far below 2^32 bytes.
        mac.update(&(field.len() as u32).to_be_bytes());
        mac.update(field);
    }
    Ok(mac)
}

/// An epoch's key commitment (6.4): `HMAC-SHA-256(epoch key, 'paved/epoch/commit' || guild || number)`, each field
/// preceded by its length (4 bytes big-endian) as the franking's are, the guild as its conversation, the number as 8
/// bytes big-endian.
pub fn key_commitment(key: &SymmetricKey, guild: u128, epoch: u64) -> Result<[u8; KEY_BYTES], E2eError> {
    Ok(commit(key, guild, epoch)?.finalize().into_bytes().into())
}

/// An epoch's key as a member opens it: unwrapped, then checked against the signed commitment in constant time
/// ([`E2eError::Commitment`]: the creator wrapped another key for someone).
pub fn open(
    wrap: &Wrap,
    guild: u128,
    epoch: u64,
    mine: &KeyPair,
    expected: &[u8; KEY_BYTES],
) -> Result<SymmetricKey, E2eError> {
    let key = unwrap(wrap, guild, epoch, mine)?;
    commit(&key, guild, epoch)?
        .verify_slice(expected)
        .map_err(|_| E2eError::Commitment)?;
    Ok(key)
}

/// The key a guild's messages are sealed with in an epoch (`e2e::seal`, `Scope::Guild`): `HKDF-SHA-256(ikm = epoch key,
/// salt = conversation, info = 'paved/guild/v1|<number>')`.
pub fn message_key(key: &SymmetricKey, guild: u128, epoch: u64) -> Result<SymmetricKey, E2eError> {
    let conversation = guild_conversation(guild);
    let mut out = Zeroizing::new([0; KEY_BYTES]);
    Hkdf::<Sha256>::new(Some(conversation.as_bytes()), key.as_bytes())
        .expand(format!("paved/guild/v1|{epoch}").as_bytes(), out.as_mut())
        .map_err(|_| E2eError::Size)?;
    Ok(SymmetricKey::from_bytes(*out))
}

/// The signed `members` hash: SHA-256 of the members' addresses (32 bytes big-endian each), in the wraps' order.
pub fn members_hash(wraps: &[Wrap]) -> U256 {
    let mut sha = Sha256::new();
    for w in wraps {
        sha.update(w.member.to_bytes_be());
    }
    U256::from_be_bytes(&sha.finalize().into())
}

/// The signed `wraps` hash: SHA-256 of each wrap in order, its member (32 bytes), its version (8 bytes big-endian), its
/// `enc` and its ciphertext.
pub fn wraps_hash(wraps: &[Wrap]) -> U256 {
    let mut sha = Sha256::new();
    for w in wraps {
        sha.update(w.member.to_bytes_be());
        sha.update(w.version.to_be_bytes());
        sha.update(w.enc);
        sha.update(&w.ciphertext);
    }
    U256::from_be_bytes(&sha.finalize().into())
}

/// The service's check of an epoch it stores, with no key: a number from 1, one wrap per member in ascending address
/// order, each of a version from 1 and of [`WRAP_CIPHERTEXT_BYTES`], and the `members` and `wraps` hashes its creator
/// signed (`epoch`, whose signature `verify` checks). The key commitment is each member's check ([`open`]).
pub fn check_record(epoch: &Epoch, wraps: &[Wrap]) -> Result<(), E2eError> {
    if wraps.iter().any(|w| w.ciphertext.len() != WRAP_CIPHERTEXT_BYTES) {
        return Err(E2eError::Size);
    }
    let ordered = wraps.windows(2).all(|pair| pair[0].member < pair[1].member);
    if epoch.number < 1 || wraps.is_empty() || !ordered || wraps.iter().any(|w| w.version < 1) {
        return Err(E2eError::Epoch);
    }
    if members_hash(wraps) != epoch.members || wraps_hash(wraps) != epoch.wraps {
        return Err(E2eError::Epoch);
    }
    Ok(())
}
