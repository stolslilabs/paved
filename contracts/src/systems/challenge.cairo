// Starknet imports

use paved::types::orientation::Orientation;

#[starknet::interface]
pub trait IChallenge<TContractState> {
    /// A paid game: approve `Challenge` on USDC for `stake x entry_price().amount` first (stake 1
    /// to 10). Any account may play: the player is the caller's address (D-25). `referrer`: an
    /// address, or zero (no referral). P-58 ignores a referrer, with no revert, when it is zero,
    /// the payer, the Vault, the router, `Economy` or the game (`Challenge`) itself. `min_out`: the
    /// least PAVED the whole swap must buy, the burn's quote plus the Vault's part
    /// (`docs/architecture/economy.md`, section 5), not the burn alone.
    fn spawn(
        ref self: TContractState, stake: u8, referrer: starknet::ContractAddress, min_out: u256,
    ) -> u32;
    /// A free game (cobbles v1, 4.1), on one of the caller's credits: no payment, no stake, no
    /// `Economy` call. `'Setup: no credit'` without a credit (`Missions`); paused with `spawn`. Its
    /// `GameSpawned.price` is 0, and its game over reports achievement progress only.
    fn spawn_free(ref self: TContractState) -> u32;
    fn discard(ref self: TContractState, game_id: u32);
    fn surrender(ref self: TContractState, game_id: u32);
    fn build(ref self: TContractState, game_id: u32, orientation: Orientation, x: u32, y: u32);
}

/// The VRF draws of `Challenge` (#645, D-30, `docs/architecture/challenge-vrf.md`): every random of
/// a game is drawn from Cartridge's provider (the devnet mock on devnet), one draw per transaction.
/// A call that draws puts the provider's `request_random(Challenge, Source::Salt(salt))` first in
/// its multicall: `spawn` and `spawn_free` always, with `spawn_salt(player)`; `build` and `discard`
/// when `draw(game_id).draws`, with its `salt`; `surrender` never.
#[starknet::interface]
pub trait IChallengeDraw<TContractState> {
    /// Sets the VRF provider: the owner only, never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: starknet::ContractAddress);
    /// The queue of a game and what its next build or discard draws.
    fn draw(self: @TContractState, game_id: u32) -> paved::views::DrawView;
    /// The salt that the next spawn of `player` draws with.
    fn spawn_salt(self: @TContractState, player: starknet::ContractAddress) -> felt252;
}

/// The addresses `Challenge` pays into, mints to and reports to (#1182: its own wiring, read in
/// its own storage, where `Setup.wiring()` was one call per spawn and game over).
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct Wiring {
    pub economy: starknet::ContractAddress,
    pub collection: starknet::ContractAddress,
}

/// The wiring of `Challenge`, set by the owner: the `Missions` it reports its game overs to (D-24)
/// and spends a free game's credit on, the `Economy` of the paid games and the `Collection` of the
/// game NFTs (D-25 E; `Setup`'s until #1182).
#[starknet::interface]
pub trait IChallengeWiring<TContractState> {
    /// Sets the `Missions` reported to from now on: the owner only, never zero. Emits
    /// `MissionsSet`.
    fn set_missions(ref self: TContractState, missions: starknet::ContractAddress);
    fn missions(self: @TContractState) -> starknet::ContractAddress;
    /// Sets the `Economy` the paid games pay into and record in, once: the owner only, never zero.
    /// Emits `EconomySet`.
    fn set_economy(ref self: TContractState, economy: starknet::ContractAddress);
    /// Sets the `Collection` the games are minted to, once: the owner only, never zero. Emits
    /// `CollectionSet`.
    fn set_collection(ref self: TContractState, collection: starknet::ContractAddress);
    /// The economy and the collection (each zero until set).
    fn wiring(self: @TContractState) -> Wiring;
}

/// Emitted by `Challenge` when its owner sets the `Missions`.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct MissionsSet {
    pub missions: starknet::ContractAddress,
}

/// Emitted by `Challenge` when its owner sets the `Economy`.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct EconomySet {
    pub economy: starknet::ContractAddress,
}

/// Emitted by `Challenge` when its owner sets the `Collection`.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct CollectionSet {
    pub collection: starknet::ContractAddress,
}

/// The emergency stop of `Challenge` (G4, `docs/architecture/upgrade-owner.md`, section 3): a
/// guardian, set by the owner, may pause `spawn` only, the entry point that takes money; unpausing
/// is the owner's. A paused `Challenge` still lets every game already bought end and be recorded:
/// `build`, `discard`, `surrender` and the game-over report are never paused.
#[starknet::interface]
pub trait IChallengeGuardian<TContractState> {
    /// Sets the guardian: the owner only; zero means no guardian. Emits `GuardianSet`.
    fn set_guardian(ref self: TContractState, guardian: starknet::ContractAddress);
    /// Pauses `spawn`: the guardian or the owner. Emits `SpawnPaused` once; a pause while paused
    /// does nothing.
    fn pause_spawn(ref self: TContractState);
    /// Unpauses `spawn`: the owner only. Emits `SpawnUnpaused` once; an unpause while unpaused
    /// does nothing.
    fn unpause_spawn(ref self: TContractState);
    fn guardian(self: @TContractState) -> starknet::ContractAddress;
    fn spawn_paused(self: @TContractState) -> bool;
}

/// Emitted by `Challenge` when its owner sets the guardian (zero: no guardian).
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct GuardianSet {
    pub guardian: starknet::ContractAddress,
}

/// Emitted by `Challenge` when `spawn` is paused, `by` the guardian or the owner.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct SpawnPaused {
    pub by: starknet::ContractAddress,
}

/// Emitted by `Challenge` when its owner unpauses `spawn`.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct SpawnUnpaused {}

#[starknet::contract]
pub mod Challenge {
    // Component imports

    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::challenge::ChallengeComponent;

    // Errors and the component's internal trait, at the paths they had before #1211
    pub use paved::components::challenge::ChallengeComponent::InternalTrait;
    #[cfg(test)]
    pub use paved::components::challenge::DeadFieldsTrait;
    pub use paved::components::challenge::errors;
    use paved::components::drawable::DrawableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::hostable::HostableComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::payable::PayableComponent;
    use paved::components::playable::PlayableComponent;

    // Internal imports

    use paved::engine::{IEngineDispatcherTrait, IEngineHost, MoveRandom};
    use paved::events::Event as PavedEvent;
    use paved::models::game::GameImpl;
    use paved::store::StoreImpl;
    use paved::systems::missions::{IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait};
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::views::{
        BuilderView, DrawView, GameView, IChallengeView, IGameView, PriceView, TileView, ViewsImpl,
    };
    use paved::vrf::draw_salt;
    use quiver_achievement::component::AchievementComponent;
    use quiver_quest::component::QuestComponent;
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{
        ClassHash, ContractAddress, get_block_timestamp, get_caller_address, get_contract_address,
    };

    // Local imports

    use super::{
        CollectionSet, EconomySet, GuardianSet, IChallenge, IChallengeDraw, IChallengeGuardian,
        IChallengeWiring, MissionsSet, SpawnPaused, SpawnUnpaused, Wiring,
    };

    /// The kinds of `Challenge`'s draws (`paved::vrf::draw_salt`): a spawn, salted with the
    /// player's address and spawn count, and a move, salted with the game id and the id of the
    /// tile it queues.
    pub const SPAWN_KIND: felt252 = 'CHALLENGE_SPAWN';
    pub const MOVE_KIND: felt252 = 'CHALLENGE';

    // Components

    // `hostable` and `playable`: their storage and events only, the engine's code runs them
    // (`Engine`, by library call, #1211)
    component!(path: HostableComponent, storage: hostable, event: HostableEvent);
    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: PayableComponent, storage: payable, event: PayableEvent);
    impl PayableInternalImpl = PayableComponent::InternalImpl<ContractState>;
    component!(path: PlayableComponent, storage: playable, event: PlayableEvent);
    component!(path: DrawableComponent, storage: drawable, event: DrawableEvent);
    #[abi(embed_v0)]
    impl DrawableImpl = DrawableComponent::DrawableImpl<ContractState>;
    impl DrawableInternalImpl = DrawableComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;
    component!(path: ChallengeComponent, storage: challenge, event: ChallengeEvent);
    impl ChallengeInternalImpl = ChallengeComponent::InternalImpl<ContractState>;

    // Storage. Every member is flat: `challenge` (`ChallengeComponent`, #1211) holds `missions`,
    // `guardian`, `spawn_paused`, `vrf_spawn_counts`, `economy` and `collection` at the names they
    // had as members of this contract, so no address moved.

    #[storage]
    struct Storage {
        #[substorage(v0)]
        hostable: HostableComponent::Storage,
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        payable: PayableComponent::Storage,
        #[substorage(v0)]
        playable: PlayableComponent::Storage,
        /// Dead since D-24 (P-42): the quests' `Quest_*` members, flat. The quests are `Setup`'s;
        /// kept declared so that their addresses are never given to another field, never written
        /// or read again (`pub` for the test-only pin, `components/challenge.cairo`).
        #[substorage(v0)]
        pub quest: QuestComponent::Storage,
        /// Dead since D-24 (P-42): the achievements' `Achievement_*` members, flat, as `quest`.
        #[substorage(v0)]
        pub achievement: AchievementComponent::Storage,
        /// Dead since D-24 (P-42): the `Lobby` class once run by library call. Kept declared so
        /// that its address is never given to another field; never written or read again.
        pub lobby_class: ClassHash,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        /// The VRF provider and the transaction of the last draw (#645, P-42: appended, flat, so
        /// at their own names `vrf_provider` and `vrf_last_draw_tx`). Zero after an in-place
        /// upgrade until the owner's `set_vrf_provider`: no spawn or drawing move until then.
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        /// The class of `Engine` (#1211, flat: `engine_class`, a new name), written by the
        /// constructor and `set_engine_class`. Zero after an in-place upgrade until the owner sets
        /// it: every spawn and move reverts until then (`'Engine: class not set'`).
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
        /// The paid game's wiring, guardian and spawn counts (`ChallengeComponent`, flat).
        #[substorage(v0)]
        challenge: ChallengeComponent::Storage,
    }

    // Events

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        PavedEvent: PavedEvent,
        #[flat]
        HostableEvent: HostableComponent::Event,
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        PayableEvent: PayableComponent::Event,
        #[flat]
        PlayableEvent: PlayableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
        #[flat]
        ChallengeEvent: ChallengeComponent::Event,
        MissionsSet: MissionsSet,
        EconomySet: EconomySet,
        CollectionSet: CollectionSet,
        GuardianSet: GuardianSet,
        SpawnPaused: SpawnPaused,
        SpawnUnpaused: SpawnUnpaused,
    }

    // Constructor

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        token_address: ContractAddress,
        missions_address: ContractAddress,
        engine_class: ClassHash,
    ) {
        // [Check] Addresses are set
        assert(token_address.is_non_zero(), errors::ZERO_TOKEN_ADDRESS);
        assert(missions_address.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
        // [Effect] Initialize components
        self.ownable.initialize(owner);
        self.payable.initialize(token_address);
        self.challenge.missions.write(missions_address);
        self.engine_host.set_class(engine_class);
    }

    // Implementations

    #[abi(embed_v0)]
    impl ChallengeImpl of IChallenge<ContractState> {
        fn spawn(
            ref self: ContractState, stake: u8, referrer: ContractAddress, min_out: u256,
        ) -> u32 {
            // [Check] Spawn is not paused (G4), before any call or transfer
            self.challenge.assert_spawn_open();
            // [Check] The wiring, both addresses set (`'Challenge: economy not set'`, `'Challenge:
            // collection not set'` until the owner sets them)
            let economy = self.challenge.economy_address();
            let collection = self.challenge.collection_address();
            // [Interaction] The spawn's draw (#645), salted with the caller and its spawn count
            let engine = self.engine_host.engine();
            let player = get_caller_address();
            let index = self.challenge.next_spawn(player);
            let random = self.drawable.draw_random(SPAWN_KIND, player.into(), index);
            // [Effect] Spawn a game, its seed and first three tiles from the draw
            let (game_id, unit) = engine.start(Mode::Challenge, random, false);
            // [Interaction] The game is purchased
            self.payable.purchase(economy, game_id, unit, stake, referrer, min_out);
            // [Interaction] The game is minted to its player, under its own id and no other
            self.challenge.mint(collection, game_id);
            game_id
        }

        fn spawn_free(ref self: ContractState) -> u32 {
            // [Check] Spawn is not paused (G4): the pause stops free games too
            self.challenge.assert_spawn_open();
            // [Check] The wiring: the collection only, no economy
            let missions = self.challenge.missions_dispatcher();
            let collection = self.challenge.collection_address();
            // [Effect] Spawn a free game, marked free, `GameSpawned.price` 0, its seed drawn
            let engine = self.engine_host.engine();
            let player = get_caller_address();
            let index = self.challenge.next_spawn(player);
            let random = self.drawable.draw_random(SPAWN_KIND, player.into(), index);
            let (game_id, _) = engine.start(Mode::Challenge, random, true);
            // [Interaction] One credit of the caller spent for it (reverts without one)
            IMissionsCobblesDispatcher { contract_address: missions.contract_address }
                .spend_credit(player.into(), game_id);
            // [Interaction] The game is minted to its player
            self.challenge.mint(collection, game_id);
            game_id
        }

        fn discard(ref self: ContractState, game_id: u32) {
            // [Effect] Discard tile, the queue's draw by the engine after its one read of the game
            let over = self.engine_host.engine().discard(game_id, MoveRandom::Drawn(MOVE_KIND));
            self.challenge.report(game_id, over);
        }

        fn surrender(ref self: ContractState, game_id: u32) {
            // [Effect] Surrender game
            let over = self.engine_host.engine().finish(game_id);
            self.challenge.report(game_id, over);
        }

        fn build(ref self: ContractState, game_id: u32, orientation: Orientation, x: u32, y: u32) {
            // [Check] The position has its 8 neighbours in `u32` (0 and `u32::MAX` never have),
            // before any read or write
            assert(
                x != 0
                    && y != 0
                    && x != core::num::traits::Bounded::<u32>::MAX
                    && y != core::num::traits::Bounded::<u32>::MAX,
                errors::INVALID_POSITION,
            );
            // [Effect] Build a tile, the queue's draw by the engine after its one read of the game
            let over = self
                .engine_host
                .engine()
                .build(game_id, orientation, x, y, MoveRandom::Drawn(MOVE_KIND));
            self.challenge.report(game_id, over);
        }
    }

    #[abi(embed_v0)]
    impl ChallengeWiringImpl of IChallengeWiring<ContractState> {
        fn set_missions(ref self: ContractState, missions: ContractAddress) {
            // [Check] The owner, a real address
            self.ownable.assert_only_owner();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            // [Effect] Report to it from the next game over on
            self.challenge.missions.write(missions);
            self.emit(MissionsSet { missions });
        }

        fn missions(self: @ContractState) -> ContractAddress {
            self.challenge.missions.read()
        }

        fn set_economy(ref self: ContractState, economy: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.challenge.economy.read().is_zero(), errors::ECONOMY_SET);
            assert(economy.is_non_zero(), errors::ZERO_ECONOMY);
            // [Effect] Set it for good
            self.challenge.economy.write(economy);
            self.emit(EconomySet { economy });
        }

        fn set_collection(ref self: ContractState, collection: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.challenge.collection.read().is_zero(), errors::COLLECTION_SET);
            assert(collection.is_non_zero(), errors::ZERO_COLLECTION);
            // [Effect] Set it for good
            self.challenge.collection.write(collection);
            self.emit(CollectionSet { collection });
        }

        fn wiring(self: @ContractState) -> Wiring {
            Wiring {
                economy: self.challenge.economy.read(),
                collection: self.challenge.collection.read(),
            }
        }
    }

    #[abi(embed_v0)]
    impl ChallengeDrawImpl of IChallengeDraw<ContractState> {
        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            // [Check] The owner
            self.ownable.assert_only_owner();
            // [Effect] Draw from it from now on (the component refuses zero)
            self.drawable.set_provider(provider);
        }

        fn draw(self: @ContractState, game_id: u32) -> DrawView {
            let game = StoreImpl::new().game(game_id);
            let index = game.move_draw(game.player_id, get_block_timestamp());
            ViewsImpl::draw(game, index, MOVE_KIND)
        }

        fn spawn_salt(self: @ContractState, player: ContractAddress) -> felt252 {
            draw_salt(SPAWN_KIND, player.into(), self.challenge.vrf_spawn_counts.read(player))
        }
    }

    #[abi(embed_v0)]
    impl ChallengeGuardianImpl of IChallengeGuardian<ContractState> {
        fn set_guardian(ref self: ContractState, guardian: ContractAddress) {
            // [Check] The owner
            self.ownable.assert_only_owner();
            // [Effect] The new guardian, or none
            self.challenge.guardian.write(guardian);
            self.emit(GuardianSet { guardian });
        }

        fn pause_spawn(ref self: ContractState) {
            // [Check] The guardian (never zero) or the owner. The owner arm needs no zero check:
            // the owner is never zero (`OwnableComponent::set_owner`, and there is no renounce);
            // if a renounce is ever added, keep a non-zero check on this side too.
            let caller = get_caller_address();
            let guardian = self.challenge.guardian.read();
            assert(
                (guardian.is_non_zero() && caller == guardian)
                    || caller == self.ownable.owner.read(),
                errors::NOT_GUARDIAN,
            );
            // [Effect] Pause, once
            if !self.challenge.spawn_paused.read() {
                self.challenge.spawn_paused.write(true);
                self.emit(SpawnPaused { by: caller });
            }
        }

        fn unpause_spawn(ref self: ContractState) {
            // [Check] The owner
            self.ownable.assert_only_owner();
            // [Effect] Unpause, once
            if self.challenge.spawn_paused.read() {
                self.challenge.spawn_paused.write(false);
                self.emit(SpawnUnpaused {});
            }
        }

        fn guardian(self: @ContractState) -> ContractAddress {
            self.challenge.guardian.read()
        }

        fn spawn_paused(self: @ContractState) -> bool {
            self.challenge.spawn_paused.read()
        }
    }

    #[abi(embed_v0)]
    impl EngineHostImpl of IEngineHost<ContractState> {
        /// The class of `Engine` every spawn and move runs: the owner only, never zero, only a
        /// class that answers `ENGINE_VERSION` (`EngineHostComponent`). Emits `EngineClassSet`.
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
        /// Replaces the class, keeping the storage (OpenZeppelin's `Upgraded`). The owner only.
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
            ViewsImpl::initial_seed(StoreImpl::new(), get_contract_address(), game_id)
        }
    }

    #[abi(embed_v0)]
    impl ChallengeViewImpl of IChallengeView<ContractState> {
        fn current_day(self: @ContractState) -> u64 {
            ViewsImpl::current_day(get_block_timestamp())
        }

        fn entry_price(self: @ContractState) -> PriceView {
            ViewsImpl::entry_price(self.payable.token_address.read())
        }
    }
}
