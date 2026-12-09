//! The protocol crate for the web client (#1221): what the chat seals and opens, as `packages/protocol` calls it through
//! wasm-bindgen. Bytes, strings and whole numbers in and out; the typed wrapper (#1221 part 2) gives them
//! game-core's `e2e.ts` shapes. Nothing here draws a random byte: the caller passes exactly the bytes `e2e.ts` would draw, in its order.
//!
//! A refusal throws a JavaScript `Error` whose message is the crate's `E2eError` (`Unreadable`, `Size`, ...), or `Number`,
//! `Player` or `Guild` for an argument this layer cannot read.

// The bindings take `e2e.ts`'s arguments one for one, a header's fields included.
#![allow(clippy::too_many_arguments)]

use paved_protocol::Felt;
use paved_protocol::e2e::SymmetricKey;
use paved_protocol::e2e::{self, E2eError, Header, KEY_BYTES, KeyPair, NONCE_BYTES, Opened, PublicKey, Scope, Sealed};
use paved_protocol::epoch::{self, Wrap};
use paved_protocol::franking::{self, FrankingKey};
use wasm_bindgen::prelude::*;

type Answer<T> = Result<T, JsError>;

fn refused(e: E2eError) -> JsError {
    JsError::new(&format!("{e:?}"))
}

/// A JavaScript number that is a whole number from 0 to 2^53 - 1.
fn whole(n: f64) -> Answer<u64> {
    let whole = n.fract() == 0.0 && (0.0..=9_007_199_254_740_991.0).contains(&n);
    whole.then_some(n as u64).ok_or_else(|| JsError::new("Number"))
}

/// A player's address in hexadecimal (`0x...`).
fn player(address: &str) -> Answer<Felt> {
    Felt::from_hex(address).map_err(|_| JsError::new("Player"))
}

/// A guild's id from its conversation, written as `epoch::guild_conversation` writes it (`guild:<id>`).
fn guild(conversation: &str) -> Answer<u128> {
    let id = conversation.strip_prefix("guild:").and_then(|id| id.parse().ok());
    id.filter(|id| epoch::guild_conversation(*id) == conversation)
        .ok_or_else(|| JsError::new("Guild"))
}

/// Exactly `N` bytes, or `Size`.
fn array<const N: usize>(bytes: &[u8]) -> Answer<[u8; N]> {
    bytes.try_into().map_err(|_| refused(E2eError::Size))
}

fn symmetric(key: &[u8]) -> Answer<SymmetricKey> {
    Ok(SymmetricKey::from_bytes(array(key)?))
}

fn pair(secret: &[u8], version: f64) -> Answer<KeyPair> {
    KeyPair::from_secret(array(secret)?, whole(version)?).map_err(refused)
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

/// A header from its numbers: its time and counter, then a private conversation's two versions or a guild's epoch.
fn header(conversation: &str, sender: &str, numbers: &[f64], reply_to: Option<String>) -> Answer<Header> {
    let numbers: Vec<u64> = numbers.iter().map(|n| whole(*n)).collect::<Answer<_>>()?;
    let (at, counter, scope) = match numbers[..] {
        [at, counter, epoch] => (at, counter, Scope::Guild { epoch }),
        [at, counter, a, b] => (at, counter, Scope::Private { versions: [a, b] }),
        _ => return Err(JsError::new("Number")),
    };
    let (conversation, sender) = (conversation.to_owned(), player(sender)?);
    Ok(Header {
        conversation,
        sender,
        scope,
        at,
        counter,
        reply_to,
    })
}

/// The public key (32 bytes) of a 32-byte secret key.
#[wasm_bindgen(js_name = publicKey)]
pub fn public_key(secret: &[u8]) -> Answer<Vec<u8>> {
    Ok(pair(secret, 1.0)?.public().bytes.to_vec())
}

/// The secret key of a labelled pair (`KeyPair::labelled`): for a fixture or the mock's players only.
#[wasm_bindgen(js_name = labelledSecret)]
pub fn labelled_secret(label: &str, version: f64) -> Answer<Vec<u8>> {
    let pair = KeyPair::labelled(label, whole(version)?).map_err(refused)?;
    Ok(pair.secret_bytes().to_vec())
}

/// Whether `me` is the first player of a private conversation's id (its keys and versions come in that order).
#[wasm_bindgen(js_name = mineFirst)]
pub fn mine_first(conversation: &str, me: &str) -> Answer<bool> {
    Ok(e2e::private_versions(conversation, player(me)?, 1, 2).map_err(refused)? == [1, 2])
}

/// A private conversation's key (32 bytes), from my secret key and their public key, each with its version.
#[wasm_bindgen(js_name = conversationKey)]
pub fn conversation_key(
    conversation: &str,
    me: &str,
    secret: &[u8],
    version: f64,
    theirs: &[u8],
    their_version: f64,
) -> Answer<Vec<u8>> {
    let theirs = PublicKey {
        version: whole(their_version)?,
        bytes: array(theirs)?,
    };
    let key = e2e::conversation_key(conversation, player(me)?, &pair(secret, version)?, &theirs).map_err(refused)?;
    Ok(key.as_bytes().to_vec())
}

/// Seals a text with 56 random bytes (the franking key, then the nonce): the nonce (24 bytes), the commitment (32), then
/// the ciphertext.
#[wasm_bindgen]
pub fn seal(
    key: &[u8],
    conversation: &str,
    sender: &str,
    numbers: &[f64],
    reply_to: Option<String>,
    text: &str,
    random: &[u8],
) -> Answer<Vec<u8>> {
    array::<{ KEY_BYTES + NONCE_BYTES }>(random)?;
    let header = header(conversation, sender, numbers, reply_to)?;
    let sealed = e2e::seal(&symmetric(key)?, &header, text, &mut stream(random)).map_err(refused)?;
    Ok([&sealed.nonce[..], &sealed.commitment, &sealed.ciphertext].concat())
}

/// Opens a sealed message: its franking key (32 bytes), then its text in UTF-8; `Unreadable` when it does not open.
#[wasm_bindgen]
pub fn open(
    key: &[u8],
    conversation: &str,
    sender: &str,
    numbers: &[f64],
    reply_to: Option<String>,
    nonce: &[u8],
    ciphertext: &[u8],
    commitment: &[u8],
) -> Answer<Vec<u8>> {
    let header = header(conversation, sender, numbers, reply_to)?;
    let sealed = Sealed {
        nonce: array(nonce)?,
        ciphertext: ciphertext.to_vec(),
        commitment: array(commitment)?,
    };
    let opened = e2e::open(&symmetric(key)?, &header, &sealed).map_err(refused)?;
    Ok([&opened.franking_key.as_bytes()[..], opened.text.as_bytes()].concat())
}

/// Whether a revealed text and franking key give a message's commitment (a moderator's check of a report).
#[wasm_bindgen(js_name = checkCommitment)]
pub fn check_commitment(
    text: &str,
    franking_key: &[u8],
    conversation: &str,
    sender: &str,
    at: f64,
    expected: &[u8],
) -> Answer<bool> {
    let opened = Opened {
        text: text.to_owned(),
        franking_key: FrankingKey::from_bytes(array(franking_key)?),
    };
    let expected = array(expected)?;
    Ok(franking::check_commitment(&opened, conversation, player(sender)?, whole(at)?, &expected).is_ok())
}

/// The key a guild's messages are sealed with in an epoch, from the epoch's key.
#[wasm_bindgen(js_name = guildMessageKey)]
pub fn guild_message_key(epoch_key: &[u8], conversation: &str, epoch: f64) -> Answer<Vec<u8>> {
    let key = epoch::message_key(&symmetric(epoch_key)?, guild(conversation)?, whole(epoch)?).map_err(refused)?;
    Ok(key.as_bytes().to_vec())
}

/// An epoch's key commitment (32 bytes).
#[wasm_bindgen(js_name = epochKeyCommitment)]
pub fn epoch_key_commitment(epoch_key: &[u8], conversation: &str, epoch: f64) -> Answer<Vec<u8>> {
    let commitment = epoch::key_commitment(&symmetric(epoch_key)?, guild(conversation)?, whole(epoch)?);
    Ok(commitment.map_err(refused)?.to_vec())
}

/// An epoch's key wrapped for a member's public key with 32 random bytes: HPKE's `enc` (32 bytes), then the ciphertext.
#[wasm_bindgen(js_name = wrapKey)]
pub fn wrap_key(
    epoch_key: &[u8],
    conversation: &str,
    epoch: f64,
    member: &str,
    recipient: &[u8],
    version: f64,
    random: &[u8],
) -> Answer<Vec<u8>> {
    array::<KEY_BYTES>(random)?;
    let recipient = PublicKey {
        version: whole(version)?,
        bytes: array(recipient)?,
    };
    let (key, guild, epoch, member) = (
        symmetric(epoch_key)?,
        guild(conversation)?,
        whole(epoch)?,
        player(member)?,
    );
    let wrap = epoch::wrap(&key, guild, epoch, member, &recipient, &mut stream(random)).map_err(refused)?;
    Ok([&wrap.enc[..], &wrap.ciphertext].concat())
}

/// An epoch's key as a member opens it with their key pair of the wrap's version, checked against the epoch's key
/// commitment; `Unreadable` or `Commitment` when it does not open.
#[wasm_bindgen(js_name = openEpochKey)]
pub fn open_epoch_key(
    enc: &[u8],
    ciphertext: &[u8],
    conversation: &str,
    epoch: f64,
    member: &str,
    secret: &[u8],
    version: f64,
    commitment: &[u8],
) -> Answer<Vec<u8>> {
    let wrap = Wrap {
        member: player(member)?,
        version: whole(version)?,
        enc: array(enc)?,
        ciphertext: ciphertext.to_vec(),
    };
    let (mine, expected) = (pair(secret, version)?, array(commitment)?);
    let key = epoch::open(&wrap, guild(conversation)?, whole(epoch)?, &mine, &expected).map_err(refused)?;
    Ok(key.as_bytes().to_vec())
}

/// The safety code of two public keys (`e2e::safety_code`): 20 digits in 4 groups of 5.
#[wasm_bindgen(js_name = safetyCode)]
pub fn safety_code(a: &[u8], b: &[u8]) -> Answer<String> {
    Ok(e2e::safety_code(&array(a)?, &array(b)?))
}
