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

    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::challenge::ChallengeComponent;

    // The component's errors, draw kinds and internal trait, at the paths they had before #1211
    pub use paved::components::challenge::ChallengeComponent::InternalTrait;
    #[cfg(test)]
    pub use paved::components::challenge::DeadFieldsTrait;
    pub use paved::components::challenge::{MOVE_KIND, SPAWN_KIND, errors};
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
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::engine::EnginePort;
    use paved::ports::mint::MintPort;
    use paved::ports::missions::MissionsPort;
    use paved::ports::purchase::PurchasePort;
    use paved::store::StoreImpl;
    use paved::systems::collection::{ICollectionDispatcher, ICollectionDispatcherTrait};
    use paved::systems::economy::{IEconomyDispatcher, IEconomyDispatcherTrait};
    use paved::systems::missions::{
        IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait, IMissionsDispatcher,
        IMissionsDispatcherTrait,
    };
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::views::{
        BuilderView, DrawView, GameView, IChallengeView, IGameView, PriceView, TileView, ViewsImpl,
    };
    use quiver_achievement::component::AchievementComponent;
    use quiver_achievement::types::batch::TaskProgress as AchievementProgress;
    use quiver_quest::component::QuestComponent;
    use quiver_quest::types::batch::TaskProgress as QuestProgress;
    use starknet::storage::StoragePointerReadAccess;
    use starknet::{ClassHash, ContractAddress, get_block_timestamp, get_contract_address};

    // Local imports

    use super::{IChallenge, IChallengeDraw, IChallengeGuardian, IChallengeWiring, Wiring};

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
        /// The paid and free games' wiring, guardian and spawn counts (`ChallengeComponent`,
        /// flat).
        #[substorage(v0)]
        challenge: ChallengeComponent::Storage,
    }

    // Events. `ChallengeEvent` is flat: `MissionsSet`, `EconomySet`, `CollectionSet`,
    // `GuardianSet`, `SpawnPaused` and `SpawnUnpaused` keep their names and keys.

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
        self.challenge.initialize(token_address, missions_address);
        self.ownable.initialize(owner);
        self.payable.initialize(token_address);
        self.engine_host.set_class(engine_class);
    }

    // Implementations

    #[abi(embed_v0)]
    impl ChallengeImpl of IChallenge<ContractState> {
        fn spawn(
            ref self: ContractState, stake: u8, referrer: ContractAddress, min_out: u256,
        ) -> u32 {
            self.challenge.spawn(stake, referrer, min_out)
        }

        fn spawn_free(ref self: ContractState) -> u32 {
            self.challenge.spawn_free()
        }

        fn discard(ref self: ContractState, game_id: u32) {
            self.challenge.discard(game_id);
        }

        fn surrender(ref self: ContractState, game_id: u32) {
            self.challenge.surrender(game_id);
        }

        fn build(ref self: ContractState, game_id: u32, orientation: Orientation, x: u32, y: u32) {
            self.challenge.build(game_id, orientation, x, y);
        }
    }

    #[abi(embed_v0)]
    impl ChallengeWiringImpl of IChallengeWiring<ContractState> {
        fn set_missions(ref self: ContractState, missions: ContractAddress) {
            self.challenge.set_missions(missions);
        }

        fn missions(self: @ContractState) -> ContractAddress {
            self.challenge.missions.read()
        }

        fn set_economy(ref self: ContractState, economy: ContractAddress) {
            self.challenge.set_economy(economy);
        }

        fn set_collection(ref self: ContractState, collection: ContractAddress) {
            self.challenge.set_collection(collection);
        }

        fn wiring(self: @ContractState) -> Wiring {
            self.challenge.wiring()
        }
    }

    #[abi(embed_v0)]
    impl ChallengeDrawImpl of IChallengeDraw<ContractState> {
        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            // The owner; the component refuses zero
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
        }

        fn draw(self: @ContractState, game_id: u32) -> DrawView {
            let game = StoreImpl::new().game(game_id);
            let index = game.move_draw(game.player_id, get_block_timestamp());
            ViewsImpl::draw(game, index, MOVE_KIND)
        }

        fn spawn_salt(self: @ContractState, player: ContractAddress) -> felt252 {
            self.challenge.spawn_salt(player)
        }
    }

    #[abi(embed_v0)]
    impl ChallengeGuardianImpl of IChallengeGuardian<ContractState> {
        fn set_guardian(ref self: ContractState, guardian: ContractAddress) {
            self.challenge.set_guardian(guardian);
        }

        fn pause_spawn(ref self: ContractState) {
            self.challenge.pause_spawn();
        }

        fn unpause_spawn(ref self: ContractState) {
            self.challenge.unpause_spawn();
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

    // Ports

    /// The owner (`OwnableComponent`); `Challenge` has no reporters.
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

    /// The `Engine` class of `EngineHostComponent`: one library call per operation, the moves'
    /// randoms from `Challenge`'s draw kind.
    impl EngineLocal of EnginePort<ContractState> {
        #[inline(always)]
        fn assert_engine(self: @ContractState) {
            self.engine_host.engine();
        }

        #[inline(always)]
        fn start(ref self: ContractState, mode: Mode, random: felt252, free: bool) -> (u32, u256) {
            self.engine_host.engine().start(mode, random, free)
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

    /// The `Missions` of the wiring (`set_missions`): its report and its credits.
    impl MissionsRemote of MissionsPort<ContractState> {
        #[inline(always)]
        fn report(
            ref self: ContractState,
            missions: ContractAddress,
            player_id: felt252,
            quests: Span<QuestProgress>,
            achievements: Span<AchievementProgress>,
        ) {
            IMissionsDispatcher { contract_address: missions }
                .report(player_id, quests, achievements);
        }

        #[inline(always)]
        fn spend_credit(
            ref self: ContractState, missions: ContractAddress, player_id: felt252, game_id: u32,
        ) {
            IMissionsCobblesDispatcher { contract_address: missions }
                .spend_credit(player_id, game_id);
        }
    }

    /// The `Economy` of the wiring (`set_economy`), paid in the entry token (`PayableComponent`).
    impl PurchaseRemote of PurchasePort<ContractState> {
        #[inline(always)]
        fn purchase(
            ref self: ContractState,
            economy: ContractAddress,
            game_id: u32,
            player: ContractAddress,
            day: u64,
            stake: u8,
            price: u256,
            referrer: ContractAddress,
            min_out: u256,
        ) {
            let token = IERC20Dispatcher { contract_address: self.payable.token_address.read() };
            assert(token.transferFrom(player, economy, price), errors::PAY_FAILED);
            IEconomyDispatcher { contract_address: economy }
                .purchase(game_id, player, day, stake, price, referrer, min_out);
        }

        #[inline(always)]
        fn record(ref self: ContractState, economy: ContractAddress, game_id: u32, score: u32) {
            IEconomyDispatcher { contract_address: economy }.record(game_id, score);
        }
    }

    /// The `Collection` of the wiring (`set_collection`).
    impl MintRemote of MintPort<ContractState> {
        #[inline(always)]
        fn mint(
            ref self: ContractState,
            collection: ContractAddress,
            to: ContractAddress,
            token_id: u256,
        ) {
            ICollectionDispatcher { contract_address: collection }.mint(to, token_id);
        }
    }
}
