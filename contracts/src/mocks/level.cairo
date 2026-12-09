// TEST ONLY: never deploy this contract.

//! A stand-in for `Account`'s `player_level` view (#1195), the remote side of the `PurseLevel`
//! port:
//! the Guild's tests set each player's level, 1 when unset.

#[starknet::interface]
pub trait ILevelMock<TContractState> {
    fn set_level(ref self: TContractState, player_id: felt252, level: u16);
}

#[starknet::contract]
pub mod LevelMock {
    use paved::systems::account::{IAccountLevel, PlayerLevel};
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use super::ILevelMock;

    #[storage]
    struct Storage {
        levels: Map<felt252, u16>,
    }

    #[abi(embed_v0)]
    impl LevelImpl of IAccountLevel<ContractState> {
        fn player_level(self: @ContractState, player_id: felt252) -> PlayerLevel {
            let level = self.levels.read(player_id);
            PlayerLevel { xp: 0, level: if level == 0 {
                1
            } else {
                level
            }, floor: 0, next: 0 }
        }
    }

    #[abi(embed_v0)]
    impl LevelMockImpl of ILevelMock<ContractState> {
        fn set_level(ref self: ContractState, player_id: felt252, level: u16) {
            self.levels.write(player_id, level);
        }
    }
}
