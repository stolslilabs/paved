// TEST ONLY: never deploy this contract.

//! An account that accepts the Stark signatures of one key and, inside `is_valid_signature`, calls
//! back into the Guild (#1195, review): it joins `target` and creates a guild, or leaves its guild
//! when `target` is 0, ignoring a refusal.
//! The Guild checks a signature only after its writes, so the callback reads the new state.

#[starknet::interface]
pub trait IReentrantSigner<TContractState> {
    fn is_valid_signature(
        self: @TContractState, hash: felt252, signature: Array<felt252>,
    ) -> felt252;
}

#[starknet::contract]
pub mod ReentrantSignerMock {
    use core::ecdsa::check_ecdsa_signature;
    use paved::components::guild::{IGuildSafeDispatcher, IGuildSafeDispatcherTrait};
    use starknet::ContractAddress;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};

    #[storage]
    struct Storage {
        public_key: felt252,
        guild: ContractAddress,
        target: u32,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState, public_key: felt252, guild: ContractAddress, target: u32,
    ) {
        self.public_key.write(public_key);
        self.guild.write(guild);
        self.target.write(target);
    }

    #[abi(embed_v0)]
    #[feature("safe_dispatcher")]
    impl ReentrantSignerImpl of super::IReentrantSigner<ContractState> {
        fn is_valid_signature(
            self: @ContractState, hash: felt252, signature: Array<felt252>,
        ) -> felt252 {
            let guild = IGuildSafeDispatcher { contract_address: self.guild.read() };
            let target = self.target.read();
            if target == 0 {
                let _ = guild.leave();
            } else {
                let _ = guild.join(target);
                let _ = guild.create('Ghost One', 0, 1, 0, 0);
            }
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
