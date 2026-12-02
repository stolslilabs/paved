// TEST ONLY: never deploy this contract. It embeds `StockComponent` alone, for the snforge tests of
// the `Stock` port's add and comparison (#1186), which `Account`'s chests (#1187) and shop (#1188)
// will call; no entry point of `Account` reaches them yet.

#[starknet::interface]
pub trait IStockProbe<TContractState> {
    fn add(ref self: TContractState, player_id: felt252, plan: u8, n: u16) -> u16;
    fn add_plans(ref self: TContractState, player_id: felt252, plans: u64, count: u8);
    fn has_all(self: @TContractState, player_id: felt252, counts: Span<felt252>) -> bool;
    fn inventory(self: @TContractState, player_id: felt252) -> Span<felt252>;
}

#[starknet::contract]
pub mod StockHost {
    use paved::components::stock::StockComponent;
    use super::IStockProbe;

    component!(path: StockComponent, storage: stock, event: StockEvent);
    impl StockInternalImpl = StockComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        stock: StockComponent::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        StockEvent: StockComponent::Event,
    }

    #[abi(embed_v0)]
    impl StockProbeImpl of IStockProbe<ContractState> {
        fn add(ref self: ContractState, player_id: felt252, plan: u8, n: u16) -> u16 {
            self.stock.add(player_id, plan, n)
        }

        fn add_plans(ref self: ContractState, player_id: felt252, plans: u64, count: u8) {
            self.stock.add_plans(player_id, plans, count);
        }

        fn has_all(self: @ContractState, player_id: felt252, counts: Span<felt252>) -> bool {
            self.stock.has_all(player_id, counts)
        }

        fn inventory(self: @ContractState, player_id: felt252) -> Span<felt252> {
            self.stock.inventory(player_id)
        }
    }
}
