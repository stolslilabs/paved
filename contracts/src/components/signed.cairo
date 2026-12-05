//! Signed component (#1195, C3; `docs/architecture/social.md`, section 6.3): redeems a message a
//! player signed off chain (SNIP-12, revision 1, Poseidon), so a feature stores nothing while the
//! message waits. Its checks, in their order: the expiry (`now < expiry`, and no later than `ttl`
//! from now), the signer's nonce at the value the message was signed at, and the signature, which
//! the signer's account answers (`is_valid_signature`, SRC-6). The nonce is the host feature's to
//! keep, in a slot it writes anyway (`Guild`'s member felt), and to raise once the message is
//! redeemed: this component compares it, so it holds no storage and any feature may embed it.
//!
//! The message's hash is SNIP-12's: `Poseidon('StarkNet Message', domain, signer, struct)`, the
//! domain `StarknetDomain { name, version: 1, chain_id, revision: 1 }` with the chain's id from
//! the transaction; the host gives its domain's name and its message's struct hash.

pub mod errors {
    pub const EXPIRED: felt252 = 'Signed: expired';
    pub const TOO_FAR: felt252 = 'Signed: expiry too far';
    pub const BAD_NONCE: felt252 = 'Signed: bad nonce';
    pub const BAD_SIGNATURE: felt252 = 'Signed: bad signature';
}
use core::hash::HashStateTrait;
use core::poseidon::PoseidonTrait;
use openzeppelin_utils::cryptography::snip12::{StarknetDomain, StructHash};

/// The version of every Paved domain: the felt 1, as starknet.js encodes the short string `"1"`
/// (a numeric text is read as a number) and the `protocol` crate with it, not the literal `'1'`.
pub const VERSION: felt252 = 1;

/// Whether a message of `expiry` is still open at `now` (`invitationOpen`: it lapses at its
/// expiry).
#[inline(always)]
pub fn is_open(expiry: u64, now: u64) -> bool {
    now < expiry
}

/// The SNIP-12 hash of a message of the domain named `domain` on `chain_id`, signed by `signer`.
pub fn message_hash(
    domain: felt252, chain_id: felt252, signer: starknet::ContractAddress, struct_hash: felt252,
) -> felt252 {
    let domain = StarknetDomain { name: domain, version: VERSION, chain_id, revision: 1 };
    let signer: felt252 = signer.into();
    PoseidonTrait::new()
        .update('StarkNet Message')
        .update(domain.hash_struct())
        .update(signer)
        .update(struct_hash)
        .finalize()
}

#[starknet::component]
pub mod SignedComponent {
    use openzeppelin_interfaces::accounts::{ISRC6Dispatcher, ISRC6DispatcherTrait};
    use starknet::{ContractAddress, get_block_timestamp, get_tx_info};
    use super::{errors, is_open};

    #[storage]
    pub struct Storage {}

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>, +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The message's terms: open at `now` and expiring no later than `ttl` from it, signed at
        /// the signer's `current` nonce.
        fn check_terms(
            self: @ComponentState<TContractState>, nonce: u32, current: u32, expiry: u64, ttl: u64,
        ) {
            let now = get_block_timestamp();
            assert(is_open(expiry, now), errors::EXPIRED);
            assert(expiry <= now + ttl, errors::TOO_FAR);
            assert(nonce == current, errors::BAD_NONCE);
        }

        /// The SNIP-12 hash of a message of `domain` (its name) signed by `signer`.
        fn message_hash(
            self: @ComponentState<TContractState>,
            domain: felt252,
            signer: ContractAddress,
            struct_hash: felt252,
        ) -> felt252 {
            super::message_hash(domain, get_tx_info().unbox().chain_id, signer, struct_hash)
        }

        /// Reverts unless `signer`'s account accepts `signature` for the message: one call.
        fn check_signature(
            self: @ComponentState<TContractState>,
            domain: felt252,
            signer: ContractAddress,
            struct_hash: felt252,
            signature: Span<felt252>,
        ) {
            let hash = self.message_hash(domain, signer, struct_hash);
            let answer = ISRC6Dispatcher { contract_address: signer }
                .is_valid_signature(hash, signature.into());
            assert(answer == starknet::VALIDATED || answer == 1, errors::BAD_SIGNATURE);
        }
    }
}
