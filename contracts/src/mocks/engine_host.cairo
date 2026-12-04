//! A host of the engine for the tests (#1180, A2): `EngineHostComponent` and the owner's
//! `set_engine_class`, and each entry point of `Engine` passed through by one library call, as a
//! contract that plays makes it. Its games, VRF provider and events are its own.

use paved::engine::{Board, MoveRandom, ReplayMove, Replayed};
use paved::types::orientation::Orientation;

#[starknet::interface]
pub trait IEngineHostMock<TContractState> {
    fn start(ref self: TContractState, random: felt252, free: bool) -> u32;
    /// A seeded game (#1193): `start` with a deck seed, a context and an end.
    fn start_seeded(
        ref self: TContractState, random: felt252, seeding: paved::engine::Seeding,
    ) -> u32;
    fn build(
        ref self: TContractState,
        game_id: u32,
        orientation: Orientation,
        x: u32,
        y: u32,
        random: MoveRandom,
    ) -> u128;
    fn discard(ref self: TContractState, game_id: u32, random: MoveRandom) -> u128;
    fn finish(ref self: TContractState, game_id: u32) -> u128;
    fn replay(ref self: TContractState, board: Board, moves: Span<ReplayMove>) -> Replayed;
    fn set_vrf_provider(ref self: TContractState, provider: starknet::ContractAddress);
}

#[starknet::contract]
pub mod EngineHostMock {
    use paved::components::drawable::DrawableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::engine::{
        Board, IEngineDispatcherTrait, IEngineHost, MoveRandom, ReplayMove, Replayed,
    };
    use paved::events::Event as PavedEvent;
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use starknet::storage::StoragePointerReadAccess;
    use starknet::{ClassHash, ContractAddress};
    use super::IEngineHostMock;

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;
    component!(path: DrawableComponent, storage: drawable, event: DrawableEvent);
    impl DrawableInternalImpl = DrawableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        PavedEvent: PavedEvent,
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress, engine_class: ClassHash) {
        self.ownable.initialize(owner);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl EngineHostImpl of IEngineHost<ContractState> {
        fn set_engine_class(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.engine_host.set_class(class_hash);
        }

        fn engine_class(self: @ContractState) -> ClassHash {
            self.engine_host.engine_class.read()
        }
    }

    #[abi(embed_v0)]
    impl EngineHostMockImpl of IEngineHostMock<ContractState> {
        fn start(ref self: ContractState, random: felt252, free: bool) -> u32 {
            let (game_id, _) = self
                .engine_host
                .engine()
                .start(Mode::Challenge, random, free, Default::default());
            game_id
        }

        fn start_seeded(
            ref self: ContractState, random: felt252, seeding: paved::engine::Seeding,
        ) -> u32 {
            let (game_id, _) = self.engine_host.engine().start(Mode::Trial, random, false, seeding);
            game_id
        }

        fn build(
            ref self: ContractState,
            game_id: u32,
            orientation: Orientation,
            x: u32,
            y: u32,
            random: MoveRandom,
        ) -> u128 {
            self.engine_host.engine().build(game_id, orientation, x, y, random)
        }

        fn discard(ref self: ContractState, game_id: u32, random: MoveRandom) -> u128 {
            self.engine_host.engine().discard(game_id, random)
        }

        fn finish(ref self: ContractState, game_id: u32) -> u128 {
            self.engine_host.engine().finish(game_id)
        }

        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            self.engine_host.engine().replay(board, moves)
        }

        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
        }
    }
}
