//! `Trial` (#1193, C1; `docs/architecture/contracts-v2.md`, section 17): the games of 38 cards that
//! every player of a context shares (`SeededComponent`), on the `Engine` class, and the Puzzle
//! (`PuzzleComponent`), the organiser of its kind. No payment, no token, no mint.
//!
//! Ports: `Access`, `Engine`, `Draw` local; `Organiser` by the context's kind, local for the Puzzle
//! (no call), remote for the others (one call to the kind's organiser of the wiring); `Purse`
//! remote (`Account`, which must allow `Trial` as a reporter: the Puzzle's prizes).

use paved::types::orientation::Orientation;
use starknet::ContractAddress;

#[starknet::interface]
pub trait ITrial<TContractState> {
    /// A game of `context` (`paved::trial::context`: the kind, the period, the round): the
    /// provider's `request_random(Trial, Source::Salt(spawn_salt(player)))` first in the multicall.
    /// The Puzzle's: today's day, no game of today open (`'Puzzle: a game is open'`).
    fn start(ref self: TContractState, context: u64) -> u32;
    /// A move of a game, as `Challenge`'s, refused at or after its context's end
    /// (`'Game: expired'`); `build` and `discard` draw when `draw(game_id).draws`.
    fn build(ref self: TContractState, game_id: u32, orientation: Orientation, x: u32, y: u32);
    fn discard(ref self: TContractState, game_id: u32);
    /// Ends a game, at any time; it is recorded only before its context's end.
    fn surrender(ref self: TContractState, game_id: u32);
    /// The deck seed of `context`, 0 until its first start: the deck is public from then on.
    fn deck_seed(self: @TContractState, context: u64) -> felt252;
}

/// The VRF draws of `Trial` (as `IChallengeDraw`).
#[starknet::interface]
pub trait ITrialDraw<TContractState> {
    /// Sets the VRF provider: the owner only, never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
    /// The queue of a game and what its next build or discard draws.
    fn draw(self: @TContractState, game_id: u32) -> paved::views::DrawView;
    /// The salt that the next start of `player` draws with.
    fn spawn_salt(self: @TContractState, player: ContractAddress) -> felt252;
}

/// The wiring of `Trial`, set by the owner: the `Account` the Puzzle's prizes are credited on and
/// the organiser of each kind served by another contract.
#[starknet::interface]
pub trait ITrialWiring<TContractState> {
    /// Sets the `Account` of the prizes: the owner only, never zero. Emits `AccountSet`.
    fn set_account(ref self: TContractState, account: ContractAddress);
    fn account(self: @TContractState) -> ContractAddress;
    /// Sets the organiser of `kind` (not the Puzzle's, which is `Trial`'s own): the owner only.
    /// Emits `OrganiserSet`.
    fn set_organiser(ref self: TContractState, kind: u8, organiser: ContractAddress);
    fn organiser(self: @TContractState, kind: u8) -> ContractAddress;
}

/// The Puzzle (`docs/architecture/puzzle-mode.md`).
#[starknet::interface]
pub trait IPuzzle<TContractState> {
    /// Pays the caller 250 Cobbles for each of `days` (1 to 64) they won: each over
    /// (`'Puzzle: the day is not over'`), led by them at its end (`'Puzzle: not the day's
    /// winner'`), not claimed (`'Puzzle: already claimed'`). Returns the Cobbles.
    fn claim(ref self: TContractState, days: Span<u32>) -> u32;
    /// Today: `block_timestamp / 86400`.
    fn current_day(self: @TContractState) -> u32;
    /// The player's open game of today, 0 for none.
    fn open_game(self: @TContractState, player: ContractAddress) -> u32;
    /// The player's best of `day` (score, time, order), zeros for none; only the player's last day
    /// with a result.
    fn best(self: @TContractState, day: u32, player: ContractAddress) -> (u32, u64, u64);
    /// The day's first place (the player, zero for none; the score, its time and order; whether
    /// claimed). After the day's end, the winner.
    fn leader(self: @TContractState, day: u32) -> (ContractAddress, u32, u64, u64, bool);
}

/// Emitted by `Trial` when its owner sets the `Account` of the prizes.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct AccountSet {
    pub account: ContractAddress,
}

pub mod errors {
    pub const ZERO_ACCOUNT: felt252 = 'Trial: account is zero';
    pub const NO_ACCOUNT: felt252 = 'Trial: account not set';
    pub const NO_ORGANISER: felt252 = 'Trial: no organiser';
    pub const NO_REPORTER: felt252 = 'Trial: no reporters';
}

#[starknet::contract]
pub mod Trial {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::drawable::DrawableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::hostable::HostableComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::playable::PlayableComponent;
    use paved::components::puzzle::PuzzleComponent;
    use paved::components::seeded::{MOVE_KIND, SeededComponent};
    use paved::engine::{IEngineDispatcherTrait, IEngineHost, MoveRandom, Seeding};
    use paved::events::Event as PavedEvent;
    use paved::models::game::GameImpl;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::engine::EnginePort;
    use paved::ports::organiser::{
        IOrganiserDispatcher, IOrganiserDispatcherTrait, OrganiserPort, pack_entry, pack_result,
    };
    use paved::ports::purse::{IPurseDispatcher, IPurseDispatcherTrait, PursePort};
    use paved::store::StoreImpl;
    use paved::trial::context::{KIND_PUZZLE, unpack};
    use paved::trial::puzzle::day_of;
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::views::{BuilderView, DrawView, GameView, IGameView, TileView, ViewsImpl};
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ClassHash, ContractAddress, get_block_timestamp};
    use super::{AccountSet, IPuzzle, ITrial, ITrialDraw, ITrialWiring, errors};

    // `hostable` and `playable`: their storage and events only, the engine's code runs them
    component!(path: HostableComponent, storage: hostable, event: HostableEvent);
    component!(path: PlayableComponent, storage: playable, event: PlayableEvent);
    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: DrawableComponent, storage: drawable, event: DrawableEvent);
    #[abi(embed_v0)]
    impl DrawableImpl = DrawableComponent::DrawableImpl<ContractState>;
    impl DrawableInternalImpl = DrawableComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;
    component!(path: SeededComponent, storage: seeded, event: SeededEvent);
    impl SeededInternalImpl = SeededComponent::InternalImpl<ContractState>;
    component!(path: PuzzleComponent, storage: puzzle, event: PuzzleEvent);
    impl PuzzleInternalImpl = PuzzleComponent::InternalImpl<ContractState>;

    // Storage: the games under `selector!("paved")` (`paved::store`); every component flat

    #[storage]
    struct Storage {
        #[substorage(v0)]
        hostable: HostableComponent::Storage,
        #[substorage(v0)]
        playable: PlayableComponent::Storage,
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
        #[substorage(v0)]
        seeded: SeededComponent::Storage,
        #[substorage(v0)]
        puzzle: PuzzleComponent::Storage,
        /// The `Account` the Puzzle's prizes are credited on (`PurseRemote`).
        account: ContractAddress,
    }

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
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
        #[flat]
        SeededEvent: SeededComponent::Event,
        #[flat]
        PuzzleEvent: PuzzleComponent::Event,
        AccountSet: AccountSet,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress, engine_class: ClassHash) {
        self.ownable.initialize(owner);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl TrialImpl of ITrial<ContractState> {
        fn start(ref self: ContractState, context: u64) -> u32 {
            self.seeded.start(context)
        }

        fn build(ref self: ContractState, game_id: u32, orientation: Orientation, x: u32, y: u32) {
            self.seeded.build(game_id, orientation, x, y);
        }

        fn discard(ref self: ContractState, game_id: u32) {
            self.seeded.discard(game_id);
        }

        fn surrender(ref self: ContractState, game_id: u32) {
            self.seeded.surrender(game_id);
        }

        fn deck_seed(self: @ContractState, context: u64) -> felt252 {
            self.seeded.seeds.read(context)
        }
    }

    #[abi(embed_v0)]
    impl TrialDrawImpl of ITrialDraw<ContractState> {
        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
        }

        fn draw(self: @ContractState, game_id: u32) -> DrawView {
            let game = StoreImpl::new().game(game_id);
            let index = game.move_draw(game.player_id, get_block_timestamp());
            ViewsImpl::draw(game, index, MOVE_KIND)
        }

        fn spawn_salt(self: @ContractState, player: ContractAddress) -> felt252 {
            self.seeded.spawn_salt(player)
        }
    }

    #[abi(embed_v0)]
    impl TrialWiringImpl of ITrialWiring<ContractState> {
        fn set_account(ref self: ContractState, account: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(account.is_non_zero(), errors::ZERO_ACCOUNT);
            self.account.write(account);
            self.emit(AccountSet { account });
        }

        fn account(self: @ContractState) -> ContractAddress {
            self.account.read()
        }

        fn set_organiser(ref self: ContractState, kind: u8, organiser: ContractAddress) {
            self.seeded.set_organiser(kind, organiser);
        }

        fn organiser(self: @ContractState, kind: u8) -> ContractAddress {
            self.seeded.organisers.read(kind)
        }
    }

    #[abi(embed_v0)]
    impl PuzzleImpl of IPuzzle<ContractState> {
        fn claim(ref self: ContractState, days: Span<u32>) -> u32 {
            self.puzzle.claim(days)
        }

        fn current_day(self: @ContractState) -> u32 {
            day_of(get_block_timestamp())
        }

        fn open_game(self: @ContractState, player: ContractAddress) -> u32 {
            self.puzzle.open_game(player)
        }

        fn best(self: @ContractState, day: u32, player: ContractAddress) -> (u32, u64, u64) {
            self.puzzle.best(day, player)
        }

        fn leader(self: @ContractState, day: u32) -> (ContractAddress, u32, u64, u64, bool) {
            self.puzzle.leader(day)
        }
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
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    #[abi(embed_v0)]
    impl GameViewImpl of IGameView<ContractState> {
        fn game(self: @ContractState, game_id: u32) -> GameView {
            ViewsImpl::game(StoreImpl::new(), game_id)
        }

        fn tiles(self: @ContractState, game_id: u32, from: u32, count: u32) -> Array<TileView> {
            ViewsImpl::tiles(StoreImpl::new(), game_id, from, count)
        }

        fn builder(self: @ContractState, game_id: u32, player_id: felt252) -> BuilderView {
            ViewsImpl::builder(StoreImpl::new(), game_id, player_id)
        }

        fn initial_seed(self: @ContractState, game_id: u32) -> felt252 {
            ViewsImpl::initial_seed(StoreImpl::new(), starknet::get_contract_address(), game_id)
        }
    }

    // Ports

    /// The owner (`OwnableComponent`); `Trial` has no reporters.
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
            core::panic_with_felt252(errors::NO_REPORTER)
        }
    }

    /// The `Engine` class of `EngineHostComponent`: one library call per operation.
    impl EngineLocal of EnginePort<ContractState> {
        #[inline(always)]
        fn start(
            ref self: ContractState, mode: Mode, random: felt252, free: bool, seeding: Seeding,
        ) -> (u32, u256) {
            self.engine_host.engine().start(mode, random, free, seeding)
        }

        #[inline(always)]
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

        #[inline(always)]
        fn discard(ref self: ContractState, game_id: u32, random: MoveRandom) -> u128 {
            self.engine_host.engine().discard(game_id, random)
        }

        #[inline(always)]
        fn finish(ref self: ContractState, game_id: u32) -> u128 {
            self.engine_host.engine().finish(game_id)
        }
    }

    /// The VRF provider of `DrawableComponent`.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
        }
    }

    /// The Puzzle's organiser is `PuzzleComponent` (no call); any other kind's, the contract of
    /// the wiring (one call).
    impl OrganiserByKind of OrganiserPort<ContractState> {
        fn enter(
            ref self: ContractState, player: ContractAddress, context: u64, game_id: u32,
        ) -> u64 {
            let fields = unpack(context);
            if fields.kind == KIND_PUZZLE {
                return self.puzzle.enter(player, fields, game_id);
            }
            let organiser = self.seeded.organisers.read(fields.kind);
            assert(organiser.is_non_zero(), errors::NO_ORGANISER);
            IOrganiserDispatcher { contract_address: organiser }
                .enter(player, pack_entry(context, game_id))
        }

        fn record(
            ref self: ContractState,
            player: ContractAddress,
            context: u64,
            game_id: u32,
            score: u32,
            time: u64,
        ) {
            let fields = unpack(context);
            if fields.kind == KIND_PUZZLE {
                self.puzzle.record(player, fields, game_id, score, time);
                return;
            }
            let organiser = self.seeded.organisers.read(fields.kind);
            assert(organiser.is_non_zero(), errors::NO_ORGANISER);
            IOrganiserDispatcher { contract_address: organiser }
                .record(player, pack_result(context, game_id, score, time));
        }
    }

    /// The `Account` of the wiring (`set_account`): one call for a claim's batch.
    impl PurseRemote of PursePort<ContractState> {
        fn credit(ref self: ContractState, player_id: felt252, cobbles: u32) -> u64 {
            let account = self.account.read();
            assert(account.is_non_zero(), errors::NO_ACCOUNT);
            IPurseDispatcher { contract_address: account }.credit(player_id, cobbles)
        }

        fn spend(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            core::panic_with_felt252(errors::NO_ACCOUNT)
        }
    }
}
