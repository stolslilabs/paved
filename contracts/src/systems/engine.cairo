//! `Engine`, the game engine as one declared class (#1180, A2; `paved::engine`). Declared, never
//! deployed: the contracts that play reach it by library call, so each entry point runs on the
//! caller's storage, as the caller. It holds no rule of its own: each entry point is one call to
//! the engine's code (`HostableComponent`, `PlayableComponent`, `paved::engine::replay`).

#[starknet::contract]
pub mod Engine {
    use paved::components::drawable::DrawableComponent;
    use paved::components::hostable::HostableComponent;
    use paved::components::playable::PlayableComponent;
    use paved::engine::{
        Board, ENGINE_VERSION, IEngine, MoveRandom, ReplayMove, Replayed, Seeding, replay,
    };
    use paved::events::Event as PavedEvent;
    use paved::seed::VrfSeed;
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;

    component!(path: HostableComponent, storage: hostable, event: HostableEvent);
    impl HostableInternalImpl = HostableComponent::InternalImpl<ContractState>;
    component!(path: PlayableComponent, storage: playable, event: PlayableEvent);
    impl PlayableInternalImpl = PlayableComponent::InternalImpl<ContractState>;
    component!(path: DrawableComponent, storage: drawable, event: DrawableEvent);

    // Storage: the games are under `selector!("paved")` (`paved::store`), the caller's

    #[storage]
    struct Storage {
        #[substorage(v0)]
        hostable: HostableComponent::Storage,
        #[substorage(v0)]
        playable: PlayableComponent::Storage,
        /// The host's `vrf_provider` and `vrf_last_draw_tx` (flat, as in each host that draws)
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
    }

    // Events: emitted by the caller, whose event enum carries the same `PavedEvent`

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        PavedEvent: PavedEvent,
        #[flat]
        HostableEvent: HostableComponent::Event,
        #[flat]
        PlayableEvent: PlayableComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
    }

    #[abi(embed_v0)]
    impl EngineImpl of IEngine<ContractState> {
        fn version(self: @ContractState) -> felt252 {
            ENGINE_VERSION
        }

        fn start(
            ref self: ContractState, mode: Mode, random: felt252, free: bool, seeding: Seeding,
        ) -> (u32, u256) {
            self.hostable.spawn_with(mode, @VrfSeed { random }, free, seeding)
        }

        fn build(
            ref self: ContractState,
            game_id: u32,
            orientation: Orientation,
            x: u32,
            y: u32,
            random: MoveRandom,
        ) -> u128 {
            self.playable.build(game_id, orientation, x, y, random)
        }

        fn discard(ref self: ContractState, game_id: u32, random: MoveRandom) -> u128 {
            self.playable.discard(game_id, random)
        }

        fn finish(ref self: ContractState, game_id: u32) -> u128 {
            self.playable.surrender(game_id)
        }

        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            replay(board, moves)
        }
    }
}
