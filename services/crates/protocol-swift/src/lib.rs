//! The protocol crate for Swift (#1222): what a native client must do itself, as the web client's WASM (`protocol-wasm`,
//! #1221) exposes it, through UniFFI. The typed data's hashes and the signature's check; a private conversation's key,
//! seal and open; a report's commitment; a guild's epoch keys, wrapped and opened. Nothing here draws a random byte: the
//! caller passes the platform's random bytes, exactly as many as the operation draws.
//!
//! A refusal is a `ProtocolError`: the crate's `E2eError` (`Unreadable`, `Size`, ...), or `Player`, `Guild`, `Felt` and
//! `MessageType` for an argument this layer cannot read. The vectors are `services/fixtures/typed-data.json` and
//! `services/fixtures/e2e.json`, run by the Swift package's test (services/swift).

// The bindings take `e2e.ts`'s arguments one for one, as the WASM's do.
#![allow(clippy::too_many_arguments)]

use paved_protocol::e2e::{self, E2eError, KEY_BYTES, KeyPair, NONCE_BYTES, Opened, PublicKey, Sealed, SymmetricKey};
use paved_protocol::epoch::{self, Wrap};
use paved_protocol::franking::{self, FrankingKey};
use paved_protocol::{
    DataDeletion, Domain, Epoch, Felt, Follow, Invitation, JoinRequest, Login, Message, MessagingKey, Signature,
    TypedMessage, WorldMessage, short_string,
};
use serde::de::DeserializeOwned;

uniffi::setup_scaffolding!("paved_protocol");

/// Why an operation is refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Error)]
pub enum ProtocolError {
    Size,
    Version,
    SmallOrder,
    NotPrivate,
    TooLong,
    Unreadable,
    Commitment,
    Epoch,
    /// A player's address that is not a felt in hexadecimal.
    Player,
    /// A conversation that is not a guild's (`guild:<id>`).
    Guild,
    /// A hash, a key or a signature's part that is not a felt, or a chain id that is not a short string.
    Felt,
    /// A primary type the protocol does not sign, or a message that is not its JSON.
    MessageType,
}

impl std::fmt::Display for ProtocolError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self, f)
    }
}

impl std::error::Error for ProtocolError {}

impl From<E2eError> for ProtocolError {
    fn from(e: E2eError) -> Self {
        match e {
            E2eError::Size => Self::Size,
            E2eError::Version => Self::Version,
            E2eError::SmallOrder => Self::SmallOrder,
            E2eError::NotPrivate => Self::NotPrivate,
            E2eError::TooLong => Self::TooLong,
            E2eError::Unreadable => Self::Unreadable,
            E2eError::Commitment => Self::Commitment,
            E2eError::Epoch => Self::Epoch,
        }
    }
}

type Answer<T> = Result<T, ProtocolError>;

/// A message's header: its conversation, sender, time and counter, its scope, and the message it replies to.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Header {
    pub conversation: String,
    /// The sender's address in hexadecimal (`0x...`).
    pub sender: String,
    pub scope: Scope,
    pub at: u64,
    pub counter: u64,
    pub reply_to: Option<String>,
}

/// A private conversation's two key versions (in its players' order), or a guild's epoch.
#[derive(Debug, Clone, uniffi::Enum)]
pub enum Scope {
    Private { first: u64, second: u64 },
    Guild { epoch: u64 },
}

/// A sealed message: its nonce (24 bytes), its commitment (32) and its ciphertext.
#[derive(Debug, Clone, uniffi::Record)]
pub struct SealedMessage {
    pub nonce: Vec<u8>,
    pub commitment: Vec<u8>,
    pub ciphertext: Vec<u8>,
}

/// An opened message: its franking key (32 bytes) and its text.
#[derive(Debug, Clone, uniffi::Record)]
pub struct OpenedMessage {
    pub franking_key: Vec<u8>,
    pub text: String,
}

/// An epoch's key wrapped for a member: HPKE's `enc` (32 bytes) and the ciphertext.
#[derive(Debug, Clone, uniffi::Record)]
pub struct WrappedKey {
    pub enc: Vec<u8>,
    pub ciphertext: Vec<u8>,
}

/// A typed message's hashes, each a felt in hexadecimal: its domain's, its struct's and the one the signer's key signs.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TypedHashes {
    pub domain_hash: String,
    pub struct_hash: String,
    pub message_hash: String,
}

fn felt(hex: &str) -> Answer<Felt> {
    Felt::from_hex(hex).map_err(|_| ProtocolError::Felt)
}

fn player(address: &str) -> Answer<Felt> {
    Felt::from_hex(address).map_err(|_| ProtocolError::Player)
}

fn guild(conversation: &str) -> Answer<u128> {
    let id = conversation.strip_prefix("guild:").and_then(|id| id.parse().ok());
    id.filter(|id| epoch::guild_conversation(*id) == conversation)
        .ok_or(ProtocolError::Guild)
}

fn array<const N: usize>(bytes: &[u8]) -> Answer<[u8; N]> {
    bytes.try_into().map_err(|_| ProtocolError::Size)
}

fn symmetric(key: &[u8]) -> Answer<SymmetricKey> {
    Ok(SymmetricKey::from_bytes(array(key)?))
}

fn pair(secret: &[u8], version: u64) -> Answer<KeyPair> {
    Ok(KeyPair::from_secret(array(secret)?, version)?)
}

/// The caller's random bytes, handed out in order: exactly as many as the operation draws, checked before the call.
fn stream(bytes: &[u8]) -> impl FnMut(&mut [u8]) + '_ {
    let mut rest = bytes;
    move |out: &mut [u8]| {
        let (now, later) = rest.split_at(out.len().min(rest.len()));
        out[..now.len()].copy_from_slice(now);
        rest = later;
    }
}

fn header(header: Header) -> Answer<e2e::Header> {
    let scope = match header.scope {
        Scope::Private { first, second } => e2e::Scope::Private {
            versions: [first, second],
        },
        Scope::Guild { epoch } => e2e::Scope::Guild { epoch },
    };
    Ok(e2e::Header {
        sender: player(&header.sender)?,
        conversation: header.conversation,
        scope,
        at: header.at,
        counter: header.counter,
        reply_to: header.reply_to,
    })
}

fn hashes<T: TypedMessage + DeserializeOwned>(message: &str, chain_id: Felt, signer: Felt) -> Answer<TypedHashes> {
    let typed: T = serde_json::from_str(message).map_err(|_| ProtocolError::MessageType)?;
    let domain = Domain {
        name: T::DOMAIN,
        chain_id,
    };
    Ok(TypedHashes {
        domain_hash: format!("{:#x}", domain.hash()),
        struct_hash: format!("{:#x}", typed.struct_hash()),
        message_hash: format!("{:#x}", typed.message_hash(chain_id, signer)),
    })
}

/// The hashes of a message of `primary_type` (its JSON as the typed data's `message`), on `chain_id` (a felt in
/// hexadecimal, or a short string such as `SN_SEPOLIA`, as starknet.js reads it), signed by `signer`'s account.
#[uniffi::export]
pub fn typed_hashes(primary_type: &str, message: &str, chain_id: &str, signer: &str) -> Answer<TypedHashes> {
    let chain_id = match chain_id.starts_with("0x") {
        true => felt(chain_id)?,
        false => short_string(chain_id).map_err(|_| ProtocolError::Felt)?,
    };
    let signer = player(signer)?;
    match primary_type {
        "Login" => hashes::<Login>(message, chain_id, signer),
        "WorldMessage" => hashes::<WorldMessage>(message, chain_id, signer),
        "Message" => hashes::<Message>(message, chain_id, signer),
        "Epoch" => hashes::<Epoch>(message, chain_id, signer),
        "MessagingKey" => hashes::<MessagingKey>(message, chain_id, signer),
        "JoinRequest" => hashes::<JoinRequest>(message, chain_id, signer),
        "Invitation" => hashes::<Invitation>(message, chain_id, signer),
        "Follow" => hashes::<Follow>(message, chain_id, signer),
        "DataDeletion" => hashes::<DataDeletion>(message, chain_id, signer),
        _ => Err(ProtocolError::MessageType),
    }
}

/// Whether `(r, s)` is `public_key`'s Stark ECDSA signature over `hash` (every value a felt in hexadecimal).
#[uniffi::export]
pub fn verify(public_key: &str, hash: &str, r: &str, s: &str) -> Answer<bool> {
    let signature = Signature {
        r: felt(r)?,
        s: felt(s)?,
    };
    Ok(paved_protocol::verify(felt(public_key)?, felt(hash)?, &signature))
}

/// The public key (32 bytes) of a 32-byte secret key.
#[uniffi::export]
pub fn public_key(secret: &[u8]) -> Answer<Vec<u8>> {
    Ok(pair(secret, 1)?.public().bytes.to_vec())
}

/// The secret key of a labelled pair (`KeyPair::labelled`): for a fixture or a test only.
#[uniffi::export]
pub fn labelled_secret(label: &str, version: u64) -> Answer<Vec<u8>> {
    Ok(KeyPair::labelled(label, version)?.secret_bytes().to_vec())
}

/// Whether `me` is the first player of a private conversation's id (its keys and versions come in that order).
#[uniffi::export]
pub fn mine_first(conversation: &str, me: &str) -> Answer<bool> {
    Ok(e2e::private_versions(conversation, player(me)?, 1, 2)? == [1, 2])
}

/// A private conversation's key (32 bytes), from my secret key and their public key, each with its version.
#[uniffi::export]
pub fn conversation_key(
    conversation: &str,
    me: &str,
    secret: &[u8],
    version: u64,
    theirs: &[u8],
    their_version: u64,
) -> Answer<Vec<u8>> {
    let theirs = PublicKey {
        version: their_version,
        bytes: array(theirs)?,
    };
    let key = e2e::conversation_key(conversation, player(me)?, &pair(secret, version)?, &theirs)?;
    Ok(key.as_bytes().to_vec())
}

/// Seals a text with 56 random bytes (the franking key, then the nonce).
#[uniffi::export]
pub fn seal(key: &[u8], header: Header, text: &str, random: &[u8]) -> Answer<SealedMessage> {
    array::<{ KEY_BYTES + NONCE_BYTES }>(random)?;
    let sealed = e2e::seal(&symmetric(key)?, &self::header(header)?, text, &mut stream(random))?;
    Ok(SealedMessage {
        nonce: sealed.nonce.to_vec(),
        commitment: sealed.commitment.to_vec(),
        ciphertext: sealed.ciphertext,
    })
}

/// Opens a sealed message; `Unreadable` when it does not open under this key and header.
#[uniffi::export]
pub fn open(key: &[u8], header: Header, sealed: SealedMessage) -> Answer<OpenedMessage> {
    let sealed = Sealed {
        nonce: array(&sealed.nonce)?,
        ciphertext: sealed.ciphertext,
        commitment: array(&sealed.commitment)?,
    };
    let opened = e2e::open(&symmetric(key)?, &self::header(header)?, &sealed)?;
    Ok(OpenedMessage {
        franking_key: opened.franking_key.as_bytes().to_vec(),
        text: opened.text.clone(),
    })
}

/// Whether a revealed text and franking key give a message's commitment (a moderator's check of a report).
#[uniffi::export]
pub fn check_commitment(
    text: &str,
    franking_key: &[u8],
    conversation: &str,
    sender: &str,
    at: u64,
    expected: &[u8],
) -> Answer<bool> {
    let opened = Opened {
        text: text.to_owned(),
        franking_key: FrankingKey::from_bytes(array(franking_key)?),
    };
    let expected = array(expected)?;
    Ok(franking::check_commitment(&opened, conversation, player(sender)?, at, &expected).is_ok())
}

/// The key a guild's messages are sealed with in an epoch, from the epoch's key.
#[uniffi::export]
pub fn guild_message_key(epoch_key: &[u8], conversation: &str, epoch: u64) -> Answer<Vec<u8>> {
    let key = epoch::message_key(&symmetric(epoch_key)?, guild(conversation)?, epoch)?;
    Ok(key.as_bytes().to_vec())
}

/// An epoch's key commitment (32 bytes).
#[uniffi::export]
pub fn epoch_key_commitment(epoch_key: &[u8], conversation: &str, epoch: u64) -> Answer<Vec<u8>> {
    Ok(epoch::key_commitment(&symmetric(epoch_key)?, guild(conversation)?, epoch)?.to_vec())
}

/// An epoch's key wrapped for a member's public key of `version`, with 32 random bytes.
#[uniffi::export]
pub fn wrap_key(
    epoch_key: &[u8],
    conversation: &str,
    epoch: u64,
    member: &str,
    recipient: &[u8],
    version: u64,
    random: &[u8],
) -> Answer<WrappedKey> {
    array::<KEY_BYTES>(random)?;
    let recipient = PublicKey {
        version,
        bytes: array(recipient)?,
    };
    let (key, guild, member) = (symmetric(epoch_key)?, guild(conversation)?, player(member)?);
    let wrap = epoch::wrap(&key, guild, epoch, member, &recipient, &mut stream(random))?;
    Ok(WrappedKey {
        enc: wrap.enc.to_vec(),
        ciphertext: wrap.ciphertext,
    })
}

/// An epoch's key as a member opens it with their key pair of the wrap's version, checked against the epoch's key
/// commitment; `Unreadable` or `Commitment` when it does not open.
#[uniffi::export]
pub fn open_epoch_key(
    wrapped: WrappedKey,
    conversation: &str,
    epoch: u64,
    member: &str,
    secret: &[u8],
    version: u64,
    commitment: &[u8],
) -> Answer<Vec<u8>> {
    let wrap = Wrap {
        member: player(member)?,
        version,
        enc: array(&wrapped.enc)?,
        ciphertext: wrapped.ciphertext,
    };
    let (mine, expected) = (pair(secret, version)?, array(commitment)?);
    let key = epoch::open(&wrap, guild(conversation)?, epoch, &mine, &expected)?;
    Ok(key.as_bytes().to_vec())
}

/// The safety code of two public keys (`e2e::safety_code`): 20 digits in 4 groups of 5.
#[uniffi::export]
pub fn safety_code(a: &[u8], b: &[u8]) -> Answer<String> {
    Ok(e2e::safety_code(&array(a)?, &array(b)?))
}
