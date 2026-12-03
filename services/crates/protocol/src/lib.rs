//! What a client must do itself (docs/architecture/services.md, section 6): SNIP-12 typed data and signatures, the
//! end-to-end encryption (F4, #1220), the wire types and the refusal codes. Pure: no I/O, no clock, no randomness of its
//! own, no global state. Built for the services, for the web (WASM) and for Swift.
//!
//! Signing a message: `message.message_hash(chain_id, signer)`, signed by the account's key; checking it:
//! `verify(public_key, hash, &signature)`. The vectors are `services/fixtures/typed-data.json` (starknet.js's hashes).

mod account;
mod messages;
mod snip12;
pub mod wire;

pub use account::{OZ_ACCOUNT_CLASS_HASH, Signature, account_address, contract_address, verify};
pub use messages::{Epoch, Invitation, JoinRequest, Login, Message, MessagingKey, WorldMessage};
pub use snip12::{
    Domain, NotShortString, PAVED_GUILD, PAVED_MESSAGING_KEY, PAVED_SOCIAL, TypedMessage, U256, short_string,
    starknet_keccak, string_hash,
};
pub use starknet_types_core::felt::Felt;
