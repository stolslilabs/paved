//! `Village`, the village v2 (#1189, B5; `docs/architecture/village-v2.md`): a player's layouts
//! round the Town Hall, in three slots, each saved, checked and scored, one active (the one
//! attackers face). The rules are `LayoutComponent`'s (`paved::village`); the estate it checks a
//! layout against (the inventory, the Town Hall's slots, the slots bought) is `Account`'s, read
//! once per save (`Estate`, remote); the engine that lays and scores a layout is the `Engine`
//! class, one library call per save (`Replay`, local). A village is founded in `Account`
//! (`IAccountEstate::found`); its first layout is saved here, the client sending both calls in one
//! multicall. A village enters `Matchmaker`'s pool at its first activated layout (#1330): the
//! activation calls `Matchmaker.join` once in the village's life (`Village` is an operator of
//! `Matchmaker`, set by the wiring); before it, there is nothing to attack.

use starknet::ContractAddress;

/// A saved layout as the views give it: its slot, its tiles (the Town Hall left out), the Town
/// Hall's slots when it was saved, its score, and its tiles packed (`paved::village::packing`,
/// nine a felt, in the canonical order). `slots` 0: no layout saved.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Layout {
    pub slot: u8,
    pub tiles: u8,
    pub slots: u8,
    pub score: u32,
    pub packed: Span<felt252>,
}

#[starknet::interface]
pub trait IVillage<TContractState> {
    /// Saves the caller's layout into `slot` (0 to 2) and returns its score. `tiles`: the layout's
    /// tiles packed (`paved::village::packing`), the Town Hall left out, in the canonical order
    /// (a breadth-first walk from the Town Hall, neighbours north, east, south, west). Refused:
    /// `'Village: not a slot'`, `'Village: bad packing'`, `'Village: not founded'`, `'Village: slot
    /// locked'`, then game-core's refusals in their order (`'Village: too many tiles'`, `'invalid
    /// plan'`, `'invalid orientation'`, `'town hall cell'`, `'duplicate cell'`, `'not held'`, `'not
    /// connected'`, `'Tile: cannot place'`) and `'Village: out of order'`. Saving the active slot
    /// changes what attackers face at once. One call (`Account.estate`), one library call (the
    /// engine). Emits `LayoutSaved`.
    fn save_layout(ref self: TContractState, slot: u8, tiles: Span<felt252>) -> u32;
    /// Makes the caller's `slot` the active one: a slot with a layout saved (`'Village: not a
    /// slot'`, `'Village: slot empty'`). The village's first activation joins it to `Matchmaker`'s
    /// pool (one call, `Matchmaker.join`; `'Village: no matchmaker'` while none is set); later
    /// ones make no call. Emits `LayoutActivated`.
    fn activate_layout(ref self: TContractState, slot: u8);
    /// The layout of `player_id` in `slot`.
    fn layout(self: @TContractState, player_id: felt252, slot: u8) -> Layout;
    /// The active layout of `player_id`, what an attack faces: its score, tiles, slots and tiles
    /// packed in one view (`Arena`, `Matchmaker`).
    fn active_layout(self: @TContractState, player_id: felt252) -> Layout;
}

/// The wiring of `Village`, set by the owner.
#[starknet::interface]
pub trait IVillageAdmin<TContractState> {
    /// Sets the `Account` whose estate a layout is checked against: the owner only, never zero.
    /// Emits `EstateSet`.
    fn set_estate(ref self: TContractState, estate: ContractAddress);
    fn estate(self: @TContractState) -> ContractAddress;
    /// Sets the `Matchmaker` a village joins at its first activated layout (where `Village` is an
    /// operator): the owner only, never zero. Emits `MatchmakerSet`.
    fn set_matchmaker(ref self: TContractState, matchmaker: ContractAddress);
    fn matchmaker(self: @TContractState) -> ContractAddress;
    /// Whether `player_id` has joined `Matchmaker`'s pool through `Village` (its first
    /// activation).
    fn joined(self: @TContractState, player_id: felt252) -> bool;
}

#[starknet::contract]
pub mod Village {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::layout::LayoutComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::engine::{Board, IEngineDispatcherTrait, IEngineHost, ReplayMove, Replayed};
    use paved::events::Event as PavedEvent;
    use paved::ports::access::AccessPort;
    use paved::ports::estate::{Estate, EstatePort, IEstateDispatcher, IEstateDispatcherTrait};
    use paved::ports::facts::IFacts;
    use paved::ports::replay::ReplayPort;
    use paved::systems::matchmaker::{IMatchmakerDispatcher, IMatchmakerDispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ClassHash, ContractAddress, get_caller_address};
    use super::{IVillage, IVillageAdmin, Layout};

    pub const NO_REPORTER: felt252 = 'Village: no reporters';
    pub const NO_MATCHMAKER: felt252 = 'Village: no matchmaker';
    pub const ZERO_MATCHMAKER: felt252 = 'Village: zero matchmaker';

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: LayoutComponent, storage: layout, event: LayoutEvent);
    impl LayoutInternalImpl = LayoutComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;

    // Storage, flat (a new contract). The games a layout is laid in live in `PavedStorage`
    // (`paved::store`), under the node `selector!("paved")`: no member here is named `paved`.

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        layout: LayoutComponent::Storage,
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
        /// The `Matchmaker` a village joins at its first activated layout (`set_matchmaker`).
        matchmaker: ContractAddress,
        /// Whether a player has joined `Matchmaker`'s pool (key `player_id`): written by its
        /// first activation, never cleared.
        joined: Map<felt252, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        PavedEvent: PavedEvent,
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        LayoutEvent: LayoutComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
        MatchmakerSet: MatchmakerSet,
    }

    /// The `Matchmaker` a village joins at its first activated layout, set.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MatchmakerSet {
        pub matchmaker: ContractAddress,
    }

    /// `estate`: the `Account` a layout is checked against; `engine_class`: the class of `Engine`
    /// a layout is laid by.
    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        estate: ContractAddress,
        engine_class: ClassHash,
    ) {
        self.ownable.initialize(owner);
        self.layout.initialize(estate);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl VillageImpl of IVillage<ContractState> {
        fn save_layout(ref self: ContractState, slot: u8, tiles: Span<felt252>) -> u32 {
            self.layout.save(slot, tiles)
        }

        fn activate_layout(ref self: ContractState, slot: u8) {
            self.layout.activate(slot);
            // [Interaction] The first activation joins the village to the pool (#1330): one call,
            // once in its life (`Matchmaker.join` refuses a second)
            let player = get_caller_address();
            let player_id: felt252 = player.into();
            if !self.joined.read(player_id) {
                let matchmaker = self.matchmaker.read();
                assert(matchmaker.is_non_zero(), NO_MATCHMAKER);
                self.joined.write(player_id, true);
                IMatchmakerDispatcher { contract_address: matchmaker }.join(player);
            }
        }

        fn layout(self: @ContractState, player_id: felt252, slot: u8) -> Layout {
            self.layout.layout_of(player_id, slot)
        }

        fn active_layout(self: @ContractState, player_id: felt252) -> Layout {
            self.layout.active_of(player_id)
        }
    }

    /// The `Facts` port's remote side (#1191): a layout saved, for the tutorial's step 1.
    #[abi(embed_v0)]
    impl FactsImpl of IFacts<ContractState> {
        fn facts(self: @ContractState, player_id: felt252) -> u32 {
            self.layout.facts(player_id)
        }
    }

    #[abi(embed_v0)]
    impl VillageAdminImpl of IVillageAdmin<ContractState> {
        fn set_estate(ref self: ContractState, estate: ContractAddress) {
            self.layout.set_estate(estate);
        }

        fn estate(self: @ContractState) -> ContractAddress {
            self.layout.estate.read()
        }

        fn set_matchmaker(ref self: ContractState, matchmaker: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(matchmaker.is_non_zero(), ZERO_MATCHMAKER);
            self.matchmaker.write(matchmaker);
            self.emit(MatchmakerSet { matchmaker });
        }

        fn matchmaker(self: @ContractState) -> ContractAddress {
            self.matchmaker.read()
        }

        fn joined(self: @ContractState, player_id: felt252) -> bool {
            self.joined.read(player_id)
        }
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        /// Replaces the class, keeping the storage (OpenZeppelin's `Upgraded`). The owner only.
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    #[abi(embed_v0)]
    impl EngineHostImpl of IEngineHost<ContractState> {
        /// The class of `Engine` a layout is laid by: the owner only, never zero, only a class
        /// that answers `ENGINE_VERSION` (`EngineHostComponent`). Emits `EngineClassSet`.
        fn set_engine_class(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.engine_host.set_class(class_hash);
        }

        fn engine_class(self: @ContractState) -> ClassHash {
            self.engine_host.engine_class.read()
        }
    }

    // Ports

    /// The owner (`OwnableComponent`); `Village` has no reporters.
    impl AccessLocal of AccessPort<ContractState> {
        #[inline(always)]
        fn owner(self: @ContractState) -> ContractAddress {
            self.ownable.owner.read()
        }

        #[inline(always)]
        fn assert_owner(self: @ContractState) {
            self.ownable.assert_only_owner();
        }

        #[inline(always)]
        fn assert_reporter(self: @ContractState, caller: ContractAddress) {
            core::panic_with_felt252(NO_REPORTER)
        }
    }

    /// `Account`'s estate (`IEstate`), at the address of the wiring: one call per save.
    impl EstateRemote of EstatePort<ContractState> {
        #[inline(always)]
        fn estate(self: @ContractState, player_id: felt252) -> Estate {
            IEstateDispatcher { contract_address: self.layout.estate.read() }.estate(player_id)
        }
    }

    /// The `Engine` class of `EngineHostComponent`: one library call per save.
    impl ReplayLocal of ReplayPort<ContractState> {
        #[inline(always)]
        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            self.engine_host.engine().replay(board, moves)
        }
    }
}
