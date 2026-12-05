// TEST ONLY: never deploy this contract.

//! An account that accepts the Stark signatures of one key (SRC-6's `is_valid_signature`, its only
//! entry point), for the Guild's signed requests and invitations (#1195): each test player is one.

#[starknet::interface]
pub trait ISignerMock<TContractState> {
    fn is_valid_signature(
        self: @TContractState, hash: felt252, signature: Array<felt252>,
    ) -> felt252;
}

#[starknet::contract]
pub mod SignerMock {
    use core::ecdsa::check_ecdsa_signature;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};

    #[storage]
    struct Storage {
        public_key: felt252,
    }

    #[constructor]
    fn constructor(ref self: ContractState, public_key: felt252) {
        self.public_key.write(public_key);
    }

    #[abi(embed_v0)]
    impl SignerImpl of super::ISignerMock<ContractState> {
        fn is_valid_signature(
            self: @ContractState, hash: felt252, signature: Array<felt252>,
        ) -> felt252 {
            if signature.len() == 2
                && check_ecdsa_signature(
                    hash, self.public_key.read(), *signature.at(0), *signature.at(1),
                ) {
                starknet::VALIDATED
            } else {
                0
            }
        }
    }
}
