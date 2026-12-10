//! What a client must do itself (docs/architecture/services.md, section 6): SNIP-12 typed data and signatures, the
//! end-to-end encryption (F4, #1220), the wire types and the refusal codes. Pure: no I/O, no clock, no randomness of its
//! own, no global state. Built for the services, for the web (WASM) and for Swift.
//!
//! Signing a message: `message.message_hash(chain_id, signer)`, signed by the account's key; checking it:
//! `verify(public_key, hash, &signature)`. The vectors are `services/fixtures/typed-data.json` (starknet.js's hashes).
//!
//! A private message: `e2e::conversation_key`, then `e2e::seal` and `e2e::open`; the service's checks with no key are
//! `franking::check_envelope` and `franking::verify_report`. The vectors are `services/fixtures/e2e.json` (game-core's
//! `e2e.ts`).
//!
//! A guild's epoch: `epoch::new_key`, `epoch::wrap` for each member (HPKE's base mode, `hpke::seal_base` and
//! `hpke::open_base`, RFC 9180 for the suite of `messaging-encryption.md` 2.3) and `epoch::key_commitment`; a member's
//! `epoch::open`, then `epoch::message_key` to seal and open its messages. The service's check with no key is
//! `epoch::check_record`.

mod account;
pub mod e2e;
pub mod epoch;
pub mod franking;
pub mod hpke;
mod messages;
mod snip12;
pub mod text;
mod text_tables;
pub mod wire;

pub use account::{OZ_ACCOUNT_CLASS_HASH, Signature, account_address, contract_address, verify};
pub use messages::{DataDeletion, Epoch, Follow, Invitation, JoinRequest, Login, Message, MessagingKey, WorldMessage};
pub use snip12::{
    Domain, NotShortString, PAVED_GUILD, PAVED_MESSAGING_KEY, PAVED_SOCIAL, TypedMessage, U256, short_string,
    starknet_keccak, string_hash,
};
pub use starknet_types_core::felt::Felt;
