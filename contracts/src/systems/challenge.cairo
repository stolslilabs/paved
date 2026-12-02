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
    use paved::components::drawable::DrawableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::hostable::HostableComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::payable::{IERC20Dispatcher, IERC20DispatcherTrait, PayableComponent};
    use paved::components::playable::PlayableComponent;

    // Internal imports

    use paved::engine::{IEngineDispatcherTrait, IEngineHost, MoveRandom};
    use paved::events::Event as PavedEvent;
    use paved::models::game::GameImpl;
    use paved::quests::{achievement_entries, decode, is_free, quest_entries};
    use paved::store::StoreImpl;
    use paved::systems::collection::{ICollectionDispatcher, ICollectionDispatcherTrait};
    use paved::systems::economy::{DAY, IEconomyDispatcher, IEconomyDispatcherTrait};
    use paved::systems::missions::{
        IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait, IMissionsDispatcher,
        IMissionsDispatcherTrait,
    };
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::views::{
        BuilderView, DrawView, GameView, IChallengeView, IGameView, PriceView, TileView, ViewsImpl,
    };
    use paved::vrf::draw_salt;
    use quiver_achievement::component::AchievementComponent;
    use quiver_quest::component::QuestComponent;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    #[cfg(test)]
    use starknet::storage::{StorageAsPath, StorageAsPointer, StoragePathEntry};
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

    // Errors

    pub mod errors {
        pub const ZERO_TOKEN_ADDRESS: felt252 = 'Challenge: token is zero';
        pub const ZERO_MISSIONS_ADDRESS: felt252 = 'Challenge: missions is zero';
        pub const NO_ECONOMY: felt252 = 'Challenge: economy not set';
        pub const NO_COLLECTION: felt252 = 'Challenge: collection not set';
        pub const ECONOMY_SET: felt252 = 'Challenge: economy already set';
        pub const ZERO_ECONOMY: felt252 = 'Challenge: economy is zero';
        pub const COLLECTION_SET: felt252 = 'Challenge: collection is set';
        pub const ZERO_COLLECTION: felt252 = 'Challenge: collection is zero';
        pub const PAY_FAILED: felt252 = 'ERC20: pay failed';
        pub const SPAWN_PAUSED: felt252 = 'Challenge: spawn paused';
        pub const NOT_GUARDIAN: felt252 = 'Challenge: not guardian';
        pub const INVALID_POSITION: felt252 = 'Challenge: invalid position';
    }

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

    // Storage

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
        /// or read again.
        #[substorage(v0)]
        quest: QuestComponent::Storage,
        /// Dead since D-24 (P-42): the achievements' `Achievement_*` members, flat, as `quest`.
        #[substorage(v0)]
        achievement: AchievementComponent::Storage,
        /// Dead since D-24 (P-42): the `Lobby` class once run by library call. Kept declared so
        /// that its address is never given to another field; never written or read again.
        lobby_class: ClassHash,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        /// The `Missions` a game over reports to; written by the constructor and `set_missions`.
        missions: ContractAddress,
        /// The address that may pause `spawn` (G4, P-42: appended); zero, no guardian. Written by
        /// `set_guardian` only: zero on a fresh deployment and after an in-place upgrade.
        guardian: ContractAddress,
        /// Whether `spawn` is paused (G4, P-42: appended); written by `pause_spawn` and
        /// `unpause_spawn` only: false on a fresh deployment and after an in-place upgrade.
        spawn_paused: bool,
        /// The VRF provider and the transaction of the last draw (#645, P-42: appended, flat, so
        /// at their own names `vrf_provider` and `vrf_last_draw_tx`). Zero after an in-place
        /// upgrade until the owner's `set_vrf_provider`: no spawn or drawing move until then.
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        /// The spawns each player drew (#645, P-42: appended): the index of the player's next
        /// spawn draw, in its salt.
        vrf_spawn_counts: Map<ContractAddress, u32>,
        /// The `Economy` of the paid games (#1182, from `Setup`'s wiring); written once by
        /// `set_economy`.
        economy: ContractAddress,
        /// The `Collection` of the game NFTs (#1182, from `Setup`'s wiring); written once by
        /// `set_collection`.
        collection: ContractAddress,
        /// The class of `Engine` (#1211, flat: `engine_class`, a new name), written by the
        /// constructor and `set_engine_class`. Zero after an in-place upgrade until the owner sets
        /// it: every spawn and move reverts until then (`'Engine: class not set'`).
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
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
        self.missions.write(missions_address);
        self.engine_host.set_class(engine_class);
    }

    // Implementations

    #[abi(embed_v0)]
    impl ChallengeImpl of IChallenge<ContractState> {
        fn spawn(
            ref self: ContractState, stake: u8, referrer: ContractAddress, min_out: u256,
        ) -> u32 {
            self.spawn_paid(stake, referrer, min_out)
        }

        fn spawn_free(ref self: ContractState) -> u32 {
            // [Check] Spawn is not paused (G4): the pause stops free games too
            assert(!self.spawn_paused.read(), errors::SPAWN_PAUSED);
            // [Check] The wiring: the collection only, no economy
            let missions = self.missions_dispatcher();
            let collection = self.collection.read();
            assert(collection.is_non_zero(), errors::NO_COLLECTION);
            // [Effect] Spawn a free game, marked free, `GameSpawned.price` 0, its seed drawn
            let engine = self.engine_host.engine();
            let random = self.spawn_random();
            let (game_id, _) = engine.start(Mode::Challenge, random, true);
            // [Interaction] One credit of the caller spent for it (reverts without one)
            IMissionsCobblesDispatcher { contract_address: missions.contract_address }
                .spend_credit(get_caller_address().into(), game_id);
            // [Interaction] The game is minted to its player
            self.mint(collection, game_id);
            game_id
        }

        fn discard(ref self: ContractState, game_id: u32) {
            // [Effect] Discard tile, the queue's draw by the engine after its one read of the game
            let over = self.engine_host.engine().discard(game_id, MoveRandom::Drawn(MOVE_KIND));
            self.finish(game_id, over);
        }

        fn surrender(ref self: ContractState, game_id: u32) {
            // [Effect] Surrender game
            let over = self.engine_host.engine().finish(game_id);
            self.finish(game_id, over);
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
            self.finish(game_id, over);
        }
    }

    #[abi(embed_v0)]
    impl ChallengeWiringImpl of IChallengeWiring<ContractState> {
        fn set_missions(ref self: ContractState, missions: ContractAddress) {
            // [Check] The owner, a real address
            self.ownable.assert_only_owner();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            // [Effect] Report to it from the next game over on
            self.missions.write(missions);
            self.emit(MissionsSet { missions });
        }

        fn missions(self: @ContractState) -> ContractAddress {
            self.missions.read()
        }

        fn set_economy(ref self: ContractState, economy: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.economy.read().is_zero(), errors::ECONOMY_SET);
            assert(economy.is_non_zero(), errors::ZERO_ECONOMY);
            // [Effect] Set it for good
            self.economy.write(economy);
            self.emit(EconomySet { economy });
        }

        fn set_collection(ref self: ContractState, collection: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.collection.read().is_zero(), errors::COLLECTION_SET);
            assert(collection.is_non_zero(), errors::ZERO_COLLECTION);
            // [Effect] Set it for good
            self.collection.write(collection);
            self.emit(CollectionSet { collection });
        }

        fn wiring(self: @ContractState) -> Wiring {
            Wiring { economy: self.economy.read(), collection: self.collection.read() }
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
            draw_salt(SPAWN_KIND, player.into(), self.vrf_spawn_counts.read(player))
        }
    }

    #[abi(embed_v0)]
    impl ChallengeGuardianImpl of IChallengeGuardian<ContractState> {
        fn set_guardian(ref self: ContractState, guardian: ContractAddress) {
            // [Check] The owner
            self.ownable.assert_only_owner();
            // [Effect] The new guardian, or none
            self.guardian.write(guardian);
            self.emit(GuardianSet { guardian });
        }

        fn pause_spawn(ref self: ContractState) {
            // [Check] The guardian (never zero) or the owner. The owner arm needs no zero check:
            // the owner is never zero (`OwnableComponent::set_owner`, and there is no renounce);
            // if a renounce is ever added, keep a non-zero check on this side too.
            let caller = get_caller_address();
            let guardian = self.guardian.read();
            assert(
                (guardian.is_non_zero() && caller == guardian)
                    || caller == self.ownable.owner.read(),
                errors::NOT_GUARDIAN,
            );
            // [Effect] Pause, once
            if !self.spawn_paused.read() {
                self.spawn_paused.write(true);
                self.emit(SpawnPaused { by: caller });
            }
        }

        fn unpause_spawn(ref self: ContractState) {
            // [Check] The owner
            self.ownable.assert_only_owner();
            // [Effect] Unpause, once
            if self.spawn_paused.read() {
                self.spawn_paused.write(false);
                self.emit(SpawnUnpaused {});
            }
        }

        fn guardian(self: @ContractState) -> ContractAddress {
            self.guardian.read()
        }

        fn spawn_paused(self: @ContractState) -> bool {
            self.spawn_paused.read()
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

    /// Test only: the addresses of the fields dead since D-24, resolved through their names in
    /// this contract's storage, for the pin of the dead fields
    /// (`tests::e2e::cold_paths_audit::test_daily_pins_the_dead_fields_by_name`, a name kept from
    /// before D-23 on purpose: the docs cite it): `lobby_class`,
    /// then every member of the quests and of the achievements, at the keys given.
    #[cfg(test)]
    #[generate_trait]
    pub impl DeadFieldsImpl of DeadFieldsTrait {
        fn dead_addresses(
            self: @ContractState, id: u32, player_id: felt252, reporter: ContractAddress,
        ) -> Array<felt252> {
            array![
                address_of(self.lobby_class.as_path()),
                address_of(self.quest.Quest_definitions.entry(id)),
                address_of(self.quest.Quest_tasks.entry(id)),
                address_of(self.quest.Quest_conditions.entry(id)),
                address_of(self.quest.Quest_progress.entry((player_id, id, 0))),
                address_of(self.quest.Quest_records.entry((player_id, id))),
                address_of(self.quest.Quest_held.entry((player_id, 0))),
                address_of(self.quest.Quest_reporters.entry(reporter)),
                address_of(self.achievement.Achievement_definitions.entry(id)),
                address_of(self.achievement.Achievement_extra_tasks.entry(id)),
                address_of(self.achievement.Achievement_reporters.entry(reporter)),
            ]
        }
    }

    #[cfg(test)]
    fn address_of<T, +Drop<T>, +starknet::storage::StorageAsPointer<T>>(path: T) -> felt252 {
        starknet::storage_access::storage_address_from_base(
            path.as_ptr().__storage_pointer_address__,
        )
            .into()
    }

    #[generate_trait]
    pub impl InternalImpl of InternalTrait {
        /// A paid game, its seed and first three tiles from the spawn's VRF draw (#645).
        fn spawn_paid(
            ref self: ContractState, stake: u8, referrer: ContractAddress, min_out: u256,
        ) -> u32 {
            // [Check] Spawn is not paused (G4), before any call or transfer
            assert(!self.spawn_paused.read(), errors::SPAWN_PAUSED);
            // [Check] The wiring, both addresses set (`'Challenge: economy not set'`, `'Challenge:
            // collection not set'` until the owner sets them)
            let economy = self.economy_address();
            let collection = self.collection.read();
            assert(collection.is_non_zero(), errors::NO_COLLECTION);
            // [Interaction] The spawn's draw
            let engine = self.engine_host.engine();
            let random = self.spawn_random();
            // [Effect] Spawn a game
            let (game_id, unit) = engine.start(Mode::Challenge, random, false);
            // [Interaction] The game is purchased
            self.purchase(economy, game_id, unit, stake, referrer, min_out);
            // [Interaction] The game is minted to its player, under its own id and no other
            self.mint(collection, game_id);
            // [Return] Game ID
            game_id
        }

        /// The random of the caller's spawn (#645): salted with the caller's address and spawn
        /// count, which the draw increments. The salt is known before the transaction and no other
        /// player's spawn moves it; a reverted spawn counts nothing, so its retry draws the same.
        fn spawn_random(ref self: ContractState) -> felt252 {
            let player = get_caller_address();
            let index = self.vrf_spawn_counts.read(player);
            self.vrf_spawn_counts.write(player, index + 1);
            self.drawable.draw_random(SPAWN_KIND, player.into(), index)
        }

        /// The `Missions` of the reports and the credits. With none (a zero slot: an in-place
        /// upgrade before `set_missions`) the call reverts (`'Challenge: missions is zero'`): a
        /// free spawn spawns nothing, and a move that ends a game reverts and leaves the game live
        /// until the owner sets it.
        fn missions_dispatcher(self: @ContractState) -> IMissionsDispatcher {
            let missions = self.missions.read();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            IMissionsDispatcher { contract_address: missions }
        }

        /// The `Economy` of the wiring, read once per spawn or game over (`'Challenge: economy not
        /// set'` until the owner sets it).
        fn economy_address(self: @ContractState) -> ContractAddress {
            let economy = self.economy.read();
            assert(economy.is_non_zero(), errors::NO_ECONOMY);
            economy
        }

        /// A game is a token (economy.md section 9): its id, minted to the caller, who is the
        /// player. `Collection` accepts it from `Challenge` only, a plain mint with no receiver
        /// callback. The id is never an input: it is the id the spawn just drew, so no entry
        /// point lets a caller mint another one.
        fn mint(ref self: ContractState, collection: ContractAddress, game_id: u32) {
            ICollectionDispatcher { contract_address: collection }
                .mint(get_caller_address(), game_id.into());
        }

        /// The purchase of a Challenge game (economy.md section 1, P-31): `stake x unit` USDC go
        /// from the player straight to `Economy`, then `Economy.purchase` splits them, in the same
        /// call, for this game's own id. `Economy` checks the stake (1 to 10) and the price. A
        /// referrer counts only if it is a non-zero address other than the payer (D-25: no
        /// registration) and other than the two protocol addresses `Challenge` knows, `Economy` and
        /// `Challenge` itself; any of those is ignored (no referral). Paid to `Economy`, the
        /// referral would be swept back into the margin and `Purchased` would count it twice; paid
        /// to `Challenge`, it would be stranded (nothing here transfers USDC out).
        fn purchase(
            ref self: ContractState,
            economy: ContractAddress,
            game_id: u32,
            unit: u256,
            stake: u8,
            referrer: ContractAddress,
            min_out: u256,
        ) {
            let player = get_caller_address();
            let economy = IEconomyDispatcher { contract_address: economy };
            let referred = referrer.is_non_zero()
                && referrer != player
                && referrer != economy.contract_address
                && referrer != get_contract_address();
            let referrer = if referred {
                referrer
            } else {
                Zero::zero()
            };
            let price = stake.into() * unit;
            let token = IERC20Dispatcher { contract_address: self.payable.token_address.read() };
            assert(token.transferFrom(player, economy.contract_address, price), errors::PAY_FAILED);
            economy
                .purchase(
                    game_id, player, get_block_timestamp() / DAY, stake, price, referrer, min_out,
                );
        }

        /// A game over (`over`, the tally of `paved::quests::encode`; 0 for a move that does not
        /// end the game, which reports nothing) makes one call to `Missions`, after the `GameOver`
        /// is emitted: the progress of the caller of the move, who is the game's player (the
        /// move reverted otherwise, `PlayableComponent`). Entries come from constants
        /// (`paved::quests`), so the report cannot revert for its content. Its score is then
        /// recorded by `Economy` (P-34), whose address is `Challenge`'s own wiring (#1182). With no
        /// `Missions` or no `Economy` (a zero slot) the move reverts.
        ///
        /// A free game's game over (cobbles v1, 4.2) reports its achievement entries only, so no
        /// quest progress and no day or week of the ledger, and is not recorded by `Economy`,
        /// which never sold it.
        fn finish(ref self: ContractState, game_id: u32, over: u128) {
            if over != 0 {
                let player_id: felt252 = get_caller_address().into();
                let tally = decode(over, player_id);
                let missions = self.missions_dispatcher();
                if is_free(over) {
                    missions.report(player_id, array![].span(), achievement_entries(tally).span());
                    return;
                }
                let economy = self.economy_address();
                missions
                    .report(
                        player_id, quest_entries(tally).span(), achievement_entries(tally).span(),
                    );
                IEconomyDispatcher { contract_address: economy }.record(game_id, tally.score);
            }
        }
    }
}
