// TEST ONLY: never deploy this contract. A host of `LayoutComponent` (#1189, B5; #1178: a component
// is built and tested in a test host that implements its ports locally) for the snforge tests of
// `tests::village`. Every port is local and names no other contract:
//   * `Access`: an owner in its own storage.
//   * `Estate`: the estate set by `set_estate_of` (level, slots, slots bought, one inventory page),
//     the same for every player.
//   * `Replay`: the engine's own `paved::engine::replay`, compiled in (no `Engine` class): the
//     scores are the engine's.

use paved::systems::village::Layout;

#[starknet::interface]
pub trait ILayoutHostMock<TContractState> {
    fn save_layout(ref self: TContractState, slot: u8, tiles: Span<felt252>) -> u32;
    fn activate_layout(ref self: TContractState, slot: u8);
    fn layout(self: @TContractState, player_id: felt252, slot: u8) -> Layout;
    fn active_layout(self: @TContractState, player_id: felt252) -> Layout;
    /// The tutorial's facts (#1191, `IFacts::facts`).
    fn facts(self: @TContractState, player_id: felt252) -> u32;
    // The local ports' knobs
    fn set_estate_of(ref self: TContractState, level: u8, slots: u8, bought: u8, page: felt252);
}

#[starknet::contract]
pub mod LayoutHostMock {
    use paved::components::layout::LayoutComponent;
    use paved::engine::{Board, ReplayMove, Replayed, replay};
    use paved::ports::access::AccessPort;
    use paved::ports::estate::{Estate, EstatePort};
    use paved::ports::replay::ReplayPort;
    use paved::systems::village::Layout;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_caller_address};
    use super::ILayoutHostMock;

    pub const NOT_OWNER: felt252 = 'Host: not owner';
    pub const NO_REPORTER: felt252 = 'Host: no reporters';

    component!(path: LayoutComponent, storage: layout, event: LayoutEvent);
    impl LayoutInternalImpl = LayoutComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        layout: LayoutComponent::Storage,
        owner: ContractAddress,
        /// The estate of every player: level [0, 8) · slots [8, 16) · bought [16, 24).
        estate_word: u32,
        estate_page: felt252,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        LayoutEvent: LayoutComponent::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.owner.write(owner);
        self.layout.initialize(owner);
    }

    #[abi(embed_v0)]
    impl LayoutHostMockImpl of ILayoutHostMock<ContractState> {
        fn save_layout(ref self: ContractState, slot: u8, tiles: Span<felt252>) -> u32 {
            self.layout.save(slot, tiles)
        }

        fn activate_layout(ref self: ContractState, slot: u8) {
            self.layout.activate(slot);
        }

        fn layout(self: @ContractState, player_id: felt252, slot: u8) -> Layout {
            self.layout.layout_of(player_id, slot)
        }

        fn active_layout(self: @ContractState, player_id: felt252) -> Layout {
            self.layout.active_of(player_id)
        }

        fn facts(self: @ContractState, player_id: felt252) -> u32 {
            self.layout.facts(player_id)
        }

        fn set_estate_of(ref self: ContractState, level: u8, slots: u8, bought: u8, page: felt252) {
            self.estate_word.write(level.into() + slots.into() * 0x100 + bought.into() * 0x10000);
            self.estate_page.write(page);
        }
    }

    impl AccessLocal of AccessPort<ContractState> {
        fn owner(self: @ContractState) -> ContractAddress {
            self.owner.read()
        }

        fn assert_owner(self: @ContractState) {
            assert(get_caller_address() == self.owner.read(), NOT_OWNER);
        }

        fn assert_reporter(self: @ContractState, caller: ContractAddress) {
            core::panic_with_felt252(NO_REPORTER)
        }
    }

    impl EstateLocal of EstatePort<ContractState> {
        fn estate(self: @ContractState, player_id: felt252) -> Estate {
            let word = self.estate_word.read();
            Estate {
                level: (word & 0xff).try_into().unwrap(),
                slots: ((word / 0x100) & 0xff).try_into().unwrap(),
                bought: ((word / 0x10000) & 0xff).try_into().unwrap(),
                inventory: array![self.estate_page.read()].span(),
            }
        }
    }

    impl ReplayLocal of ReplayPort<ContractState> {
        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            replay(board, moves)
        }
    }
}
