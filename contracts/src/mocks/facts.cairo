// TEST ONLY: never deploy this contract. A holder of the tutorial's facts (#1191, the `Facts`
// port's remote side, `IFacts::facts`) whose facts a test sets: `Village`'s in the tests of
// `tests::milestones` (`Village`'s own `facts` is tested on `LayoutHostMock`, `tests::village`).

#[starknet::interface]
pub trait IFactsMock<TContractState> {
    fn set_facts(ref self: TContractState, player_id: felt252, facts: u32);
}

#[starknet::contract]
pub mod FactsMock {
    use paved::ports::facts::IFacts;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    struct Storage {
        facts: Map<felt252, u32>,
    }

    #[abi(embed_v0)]
    impl FactsMockImpl of super::IFactsMock<ContractState> {
        fn set_facts(ref self: ContractState, player_id: felt252, facts: u32) {
            self.facts.write(player_id, facts);
        }
    }

    #[abi(embed_v0)]
    impl FactsImpl of IFacts<ContractState> {
        fn facts(self: @ContractState, player_id: felt252) -> u32 {
            self.facts.read(player_id)
        }
    }
}
