// TEST ONLY: never deploy this contract. Its random is whatever its deployer set.

//! A VRF provider whose every random is one word set at its deployment (#1194): the Tournament's
//! parity tests draw a week with the fixture's word, so the contract's shuffles are the ones
//! game-core computes from it (`packages/game-core/scripts/tournament-fixture.ts`).

#[starknet::contract]
pub mod FixedVrfProvider {
    use paved::vrf::{IVrfProvider, Source};
    use starknet::ContractAddress;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};

    #[storage]
    struct Storage {
        word: felt252,
    }

    #[constructor]
    fn constructor(ref self: ContractState, word: felt252) {
        self.word.write(word);
    }

    #[abi(embed_v0)]
    impl VrfImpl of IVrfProvider<ContractState> {
        fn request_random(self: @ContractState, caller: ContractAddress, source: Source) {}

        fn consume_random(ref self: ContractState, source: Source) -> felt252 {
            self.word.read()
        }

        fn assert_consumed(ref self: ContractState, seed: felt252) {}

        fn get_consume_count(self: @ContractState) -> u32 {
            0
        }
    }
}
