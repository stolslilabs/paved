// TEST ONLY: never deploy this contract.

//! A stand-in for `Account`'s side of the `Purse` port (#1194): a credit is one read and one write
//! of the player's balance, with no caller check. The Tournament's gas tests credit it, so their
//! figures are the Tournament's own and one call; `Account`'s credit has gas tests of its own.

#[starknet::contract]
pub mod PurseMock {
    use paved::ports::purse::IPurse;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    struct Storage {
        cobbles: Map<felt252, u64>,
    }

    #[abi(embed_v0)]
    impl PurseImpl of IPurse<ContractState> {
        fn credit(ref self: ContractState, player_id: felt252, cobbles: u32) -> u64 {
            let after = self.cobbles.read(player_id) + cobbles.into();
            self.cobbles.write(player_id, after);
            after
        }

        fn spend_cobbles(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            core::panic_with_felt252('PurseMock: no spend')
        }
    }
}
