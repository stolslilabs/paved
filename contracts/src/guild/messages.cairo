//! The guilds' signed messages (#1195, C3; `docs/architecture/social.md`, section 6.3): a join
//! request, signed by the player and redeemed by a Veteran or above (`accept_request`), and an
//! invitation, signed by a Member or above and redeemed by the invitee (`accept_invitation`). Both
//! are SNIP-12 (revision 1) under the domain `'Paved Guild'`, version `'1'`; their types are the
//! `protocol` crate's (`services/fixtures/typed-data.json`, whose vectors the tests check). `guild`
//! is the `Guild` contract's address, so a signature does not carry over to another deployment;
//! the contract fills it, the caller never sends it.

use core::hash::HashStateTrait;
use core::poseidon::PoseidonTrait;
use starknet::ContractAddress;

/// The domain's name.
pub const DOMAIN: felt252 = 'Paved Guild';

/// `selector!("\"JoinRequest\"(\"guild\":\"ContractAddress\",\"guild_id\":\"u128\",\"player\":
/// \"ContractAddress\",\"nonce\":\"u128\",\"expiry\":\"timestamp\")")`.
pub const JOIN_REQUEST_TYPE_HASH: felt252 =
    0x2af1f1cb1dfc944997e94f332ebfa9b08ec13a0b80c397b81037bd433f5f0e3;

/// `selector!("\"Invitation\"(\"guild\":\"ContractAddress\",\"guild_id\":\"u128\",\"inviter\":
/// \"ContractAddress\",\"invitee\":\"ContractAddress\",\"nonce\":\"u128\",\"expiry\":
/// \"timestamp\")")`.
pub const INVITATION_TYPE_HASH: felt252 =
    0x1c792de7edaaea4efa6db93a5dedd032b5d4405c6524adfc20afc101148ebe5;

/// A player's request to join `guild_id`, at their `nonce`, open until `expiry` (seconds).
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct JoinRequest {
    pub guild_id: u32,
    pub player: ContractAddress,
    pub nonce: u32,
    pub expiry: u64,
}

/// `inviter`'s invitation of `invitee` into `guild_id`, at the invitee's `nonce`, open until
/// `expiry`.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Invitation {
    pub guild_id: u32,
    pub inviter: ContractAddress,
    pub invitee: ContractAddress,
    pub nonce: u32,
    pub expiry: u64,
}

/// The struct hash of a request to the `Guild` at `guild`.
pub fn request_hash(guild: ContractAddress, request: @JoinRequest) -> felt252 {
    PoseidonTrait::new()
        .update(JOIN_REQUEST_TYPE_HASH)
        .update(guild.into())
        .update((*request.guild_id).into())
        .update((*request.player).into())
        .update((*request.nonce).into())
        .update((*request.expiry).into())
        .finalize()
}

/// The struct hash of an invitation to the `Guild` at `guild`.
pub fn invitation_hash(guild: ContractAddress, invitation: @Invitation) -> felt252 {
    PoseidonTrait::new()
        .update(INVITATION_TYPE_HASH)
        .update(guild.into())
        .update((*invitation.guild_id).into())
        .update((*invitation.inviter).into())
        .update((*invitation.invitee).into())
        .update((*invitation.nonce).into())
        .update((*invitation.expiry).into())
        .finalize()
}
