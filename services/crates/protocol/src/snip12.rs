//! SNIP-12 revision 1 (Poseidon), for Paved's fixed types: what starknet-rs lacks for them (the type hash, the encoding
//! of a `string`, a `u256` and a domain, the message hash), written on `starknet-types-core`'s Poseidon. Checked against starknet.js
//! by `services/fixtures/typed-data.json`.

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use sha3::{Digest, Keccak256};
use starknet_types_core::felt::Felt;
use starknet_types_core::hash::{Poseidon, StarkHash};
use std::fmt::Display;
use std::str::FromStr;

/// Poseidon over a list (`poseidon_hash_many`).
pub(crate) fn poseidon_hash_many(elements: &[Felt]) -> Felt {
    Poseidon::hash_array(elements)
}

/// The domains of Paved's signed messages.
pub const PAVED_SOCIAL: &str = "Paved Social";
pub const PAVED_MESSAGING_KEY: &str = "Paved Messaging Key";
pub const PAVED_GUILD: &str = "Paved Guild";

const DOMAIN_TYPE: &str = r#""StarknetDomain"("name":"shortstring","version":"shortstring","chainId":"shortstring","revision":"shortstring")"#;
/// The preset `u256` of revision 1, appended to the encoded type of every type that holds one.
pub(crate) const U256_TYPE: &str = r#""u256"("low":"u128","high":"u128")"#;

/// A text longer than 31 bytes, or not ASCII, is not a short string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NotShortString;

/// A Cairo short string: at most 31 ASCII characters, big-endian in one felt.
pub fn short_string(text: &str) -> Result<Felt, NotShortString> {
    if text.len() > 31 || !text.is_ascii() {
        return Err(NotShortString);
    }
    Ok(Felt::from_bytes_be_slice(text.as_bytes()))
}

/// `starknet_keccak`: Keccak-256 of the bytes, its 250 low bits.
pub fn starknet_keccak(bytes: &[u8]) -> Felt {
    let mut hash: [u8; 32] = Keccak256::digest(bytes).into();
    hash[0] &= 0x03;
    Felt::from_bytes_be(&hash)
}

/// A `string` of revision 1: the UTF-8 bytes as a Cairo `ByteArray` (the count of full 31-byte words, the words, the
/// pending word and its length), hashed with Poseidon. starknet.js signs ASCII only; the World message's `text_hash` is
/// this hash of the text as written, whatever its characters.
pub fn string_hash(text: &str) -> Felt {
    let chunks: Vec<&[u8]> = text.as_bytes().chunks(31).collect();
    let (full, pending): (&[&[u8]], &[u8]) = match chunks.last() {
        Some(last) if last.len() < 31 => (&chunks[..chunks.len() - 1], last),
        _ => (&chunks[..], &[]),
    };
    let mut elements = Vec::with_capacity(full.len() + 3);
    elements.push(Felt::from(full.len()));
    elements.extend(full.iter().map(|word| Felt::from_bytes_be_slice(word)));
    elements.push(Felt::from_bytes_be_slice(pending));
    elements.push(Felt::from(pending.len()));
    poseidon_hash_many(&elements)
}

/// The preset `u256`: two `u128` halves; its JSON is starknet.js's, `{"low": "0x..", "high": "0x.."}`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct U256 {
    #[serde(with = "hex128")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub low: u128,
    #[serde(with = "hex128")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub high: u128,
}

impl U256 {
    /// The value of 32 big-endian bytes (a SHA-256 hash, an X25519 public key).
    pub fn from_be_bytes(bytes: &[u8; 32]) -> Self {
        let mut high = [0; 16];
        let mut low = [0; 16];
        high.copy_from_slice(&bytes[..16]);
        low.copy_from_slice(&bytes[16..]);
        Self {
            low: u128::from_be_bytes(low),
            high: u128::from_be_bytes(high),
        }
    }

    /// Its 32 big-endian bytes.
    pub fn to_be_bytes(&self) -> [u8; 32] {
        let mut out = [0; 32];
        out[..16].copy_from_slice(&self.high.to_be_bytes());
        out[16..].copy_from_slice(&self.low.to_be_bytes());
        out
    }

    pub(crate) fn struct_hash(&self) -> Felt {
        poseidon_hash_many(&[starknet_keccak(U256_TYPE.as_bytes()), self.low.into(), self.high.into()])
    }
}

/// A SNIP-12 domain of revision 1: a name, the version `'1'` and the chain's id. The version and the revision are the felt
/// 1, as starknet.js encodes the short string `"1"` (a numeric text is read as a number); a Cairo verifier writes `1`,
/// not the literal `'1'` (0x31).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Domain {
    pub name: &'static str,
    pub chain_id: Felt,
}

impl Domain {
    pub fn hash(&self) -> Felt {
        // A domain name is one of the constants above, each a short string.
        let name = short_string(self.name).unwrap_or_default();
        poseidon_hash_many(&[
            starknet_keccak(DOMAIN_TYPE.as_bytes()),
            name,
            Felt::ONE,
            self.chain_id,
            Felt::ONE,
        ])
    }
}

/// A message type of Paved: its domain, its encoded type and its fields' encoded values, in the type's order.
pub trait TypedMessage {
    const DOMAIN: &'static str;
    /// The encoded type, `"Name"("field":"type",...)`, followed by `u256`'s when the type holds one.
    const ENCODED_TYPE: &'static str;

    fn encoded_fields(&self) -> Vec<Felt>;

    fn type_hash() -> Felt {
        starknet_keccak(Self::ENCODED_TYPE.as_bytes())
    }

    fn struct_hash(&self) -> Felt {
        let mut elements = vec![Self::type_hash()];
        elements.extend(self.encoded_fields());
        poseidon_hash_many(&elements)
    }

    /// The hash the signer's key signs: `'StarkNet Message'`, the domain on `chain_id`, the signer's address, the struct.
    fn message_hash(&self, chain_id: Felt, signer: Felt) -> Felt {
        let prefix = Felt::from_bytes_be_slice(b"StarkNet Message");
        let domain = Domain {
            name: Self::DOMAIN,
            chain_id,
        };
        poseidon_hash_many(&[prefix, domain.hash(), signer, self.struct_hash()])
    }
}

/// An integer as a decimal string, starknet.js's form of a `u128` or a `timestamp` (a JSON number loses precision past
/// 2^53).
pub(crate) mod decimal {
    use super::*;

    pub fn serialize<T: Display, S: Serializer>(value: &T, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(value)
    }

    pub fn deserialize<'de, T: FromStr, D: Deserializer<'de>>(deserializer: D) -> Result<T, D::Error> {
        let text = String::deserialize(deserializer)?;
        if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
            return Err(serde::de::Error::custom("expected a decimal string"));
        }
        text.parse().map_err(|_| serde::de::Error::custom("out of range"))
    }
}

/// A `u128` half of a `u256` as a `0x` hexadecimal string.
mod hex128 {
    use super::*;

    pub fn serialize<S: Serializer>(value: &u128, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(&format_args!("{value:#x}"))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u128, D::Error> {
        let text = String::deserialize(deserializer)?;
        text.strip_prefix("0x")
            .filter(|hex| !hex.is_empty() && !hex.starts_with('+'))
            .and_then(|hex| u128::from_str_radix(hex, 16).ok())
            .ok_or_else(|| serde::de::Error::custom("expected a 0x hexadecimal u128"))
    }
}
