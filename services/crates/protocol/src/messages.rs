//! Paved's signed messages (`social.md` 5.3, 5.4 and 6.3, `messaging-encryption.md` 3.2), one type each. Their JSON is
//! the `message` of starknet.js's typed data: felts and addresses as `0x` hexadecimal, `u128` and `timestamp` as decimal
//! strings, a `u256` as its two halves.

use crate::snip12::{PAVED_GUILD, PAVED_MESSAGING_KEY, PAVED_SOCIAL, TypedMessage, U256, decimal, string_hash};
use serde::{Deserialize, Serialize};
use starknet_types_core::felt::Felt;

/// The login's challenge (`social.md` 5.3): the service's origin, its random nonce, an expiry 5 minutes ahead.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct Login {
    pub origin: String,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub nonce: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub expiry: u64,
}

impl TypedMessage for Login {
    const DOMAIN: &'static str = PAVED_SOCIAL;
    const ENCODED_TYPE: &'static str = r#""Login"("origin":"string","nonce":"felt","expiry":"timestamp")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        vec![string_hash(&self.origin), self.nonce, self.expiry.into()]
    }
}

/// A follow (`social.md` 2 and 5.3, #1232): signed by the follower, kept with its signature by the service, so that it
/// can be checked and moved elsewhere later. `at` is the follow's time, within 5 minutes of the service's clock.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct Follow {
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub follower: Felt,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub followed: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub at: u64,
}

impl TypedMessage for Follow {
    const DOMAIN: &'static str = PAVED_SOCIAL;
    const ENCODED_TYPE: &'static str =
        r#""Follow"("follower":"ContractAddress","followed":"ContractAddress","at":"timestamp")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        vec![self.follower, self.followed, self.at.into()]
    }
}

/// A World message (`social.md` 5.4): `text_hash` is `string_hash` of the text as written, before the word filter;
/// `reply_to` the answered message's id, 0 for none; `counter` the sender's own.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct WorldMessage {
    pub conversation: String,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub sender: Felt,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub text_hash: Felt,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub reply_to: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub at: u64,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub counter: u128,
}

impl TypedMessage for WorldMessage {
    const DOMAIN: &'static str = PAVED_SOCIAL;
    const ENCODED_TYPE: &'static str = r#""WorldMessage"("conversation":"string","sender":"ContractAddress","text_hash":"felt","reply_to":"felt","at":"timestamp","counter":"u128")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        let Self {
            conversation,
            sender,
            text_hash,
            reply_to,
            at,
            counter,
        } = self;
        vec![
            string_hash(conversation),
            *sender,
            *text_hash,
            *reply_to,
            (*at).into(),
            (*counter).into(),
        ]
    }
}

/// An encrypted message's envelope (`messaging-encryption.md` 3.2): `epoch` 0 in a private conversation,
/// `reader_version` 0 in a guild; `sealed` the SHA-256 of the nonce and the ciphertext, `commitment` the franking one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct Message {
    pub conversation: String,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub sender: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub epoch: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub sender_version: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub reader_version: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub at: u64,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub counter: u128,
    pub sealed: U256,
    pub commitment: U256,
}

impl TypedMessage for Message {
    const DOMAIN: &'static str = PAVED_SOCIAL;
    const ENCODED_TYPE: &'static str = r#""Message"("conversation":"string","sender":"ContractAddress","epoch":"u128","sender_version":"u128","reader_version":"u128","at":"timestamp","counter":"u128","sealed":"u256","commitment":"u256")"u256"("low":"u128","high":"u128")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        let s = self;
        vec![
            string_hash(&s.conversation),
            s.sender,
            s.epoch.into(),
            s.sender_version.into(),
            s.reader_version.into(),
            s.at.into(),
            s.counter.into(),
            s.sealed.struct_hash(),
            s.commitment.struct_hash(),
        ]
    }
}

/// A guild's epoch (`messaging-encryption.md` 3.2 and 6): `members` the SHA-256 of the sorted addresses, `wraps` of the
/// wraps in the members' order, `key_commitment` section 6.4's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct Epoch {
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub guild: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub number: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub block: u128,
    pub members: U256,
    pub wraps: U256,
    pub key_commitment: U256,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub creator: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub at: u64,
}

impl TypedMessage for Epoch {
    const DOMAIN: &'static str = PAVED_SOCIAL;
    const ENCODED_TYPE: &'static str = r#""Epoch"("guild":"u128","number":"u128","block":"u128","members":"u256","wraps":"u256","key_commitment":"u256","creator":"ContractAddress","at":"timestamp")"u256"("low":"u128","high":"u128")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        let s = self;
        vec![
            s.guild.into(),
            s.number.into(),
            s.block.into(),
            s.members.struct_hash(),
            s.wraps.struct_hash(),
            s.key_commitment.struct_hash(),
            s.creator,
            s.at.into(),
        ]
    }
}

/// A messaging key bound to its account (`messaging-encryption.md` 3.1), with game-core's field names
/// (`keyBindingTypedData`): the X25519 public key, its version, the time.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct MessagingKey {
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub account: Felt,
    pub public_key: U256,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub key_version: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub time: u64,
}

impl TypedMessage for MessagingKey {
    const DOMAIN: &'static str = PAVED_MESSAGING_KEY;
    const ENCODED_TYPE: &'static str = r#""MessagingKey"("account":"ContractAddress","public_key":"u256","key_version":"u128","time":"timestamp")"u256"("low":"u128","high":"u128")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        vec![
            self.account,
            self.public_key.struct_hash(),
            self.key_version.into(),
            self.time.into(),
        ]
    }
}

/// A request to join a guild (`social.md` 6.3), signed by the player, redeemed by `Guild.accept_request`: `guild` the
/// contract's address, `nonce` the player's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct JoinRequest {
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub guild: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub guild_id: u128,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub player: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub nonce: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub expiry: u64,
}

impl TypedMessage for JoinRequest {
    const DOMAIN: &'static str = PAVED_GUILD;
    const ENCODED_TYPE: &'static str = r#""JoinRequest"("guild":"ContractAddress","guild_id":"u128","player":"ContractAddress","nonce":"u128","expiry":"timestamp")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        vec![
            self.guild,
            self.guild_id.into(),
            self.player,
            self.nonce.into(),
            self.expiry.into(),
        ]
    }
}

/// An invitation (`social.md` 6.3), signed by an Officer or the Leader, redeemed by `Guild.accept_invitation`: `nonce`
/// the invitee's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct Invitation {
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub guild: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub guild_id: u128,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub inviter: Felt,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub invitee: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub nonce: u128,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub expiry: u64,
}

impl TypedMessage for Invitation {
    const DOMAIN: &'static str = PAVED_GUILD;
    const ENCODED_TYPE: &'static str = r#""Invitation"("guild":"ContractAddress","guild_id":"u128","inviter":"ContractAddress","invitee":"ContractAddress","nonce":"u128","expiry":"timestamp")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        let s = self;
        vec![
            s.guild,
            s.guild_id.into(),
            s.inviter,
            s.invitee,
            s.nonce.into(),
            s.expiry.into(),
        ]
    }
}

/// A player's request that the social service delete their data (`social.md` 5.2, #1236): signed by `account`, `at` its
/// time. The host's operator runs it (`paved-services admin delete-account`) within 30 days of `at`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct DataDeletion {
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub account: Felt,
    #[serde(with = "decimal")]
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub at: u64,
}

impl TypedMessage for DataDeletion {
    const DOMAIN: &'static str = PAVED_SOCIAL;
    const ENCODED_TYPE: &'static str = r#""DataDeletion"("account":"ContractAddress","at":"timestamp")"#;

    fn encoded_fields(&self) -> Vec<Felt> {
        vec![self.account, self.at.into()]
    }
}
