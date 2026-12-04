//! `Story`, the system of Story mode on chain (#546, #548; `docs/architecture/story-mode.md`).
//!
//! The owner defines the campaigns and their levels in storage (`set_campaign`, `set_level`), keyed
//! by campaign id and level id, and may correct them or add more later. A player submits a whole
//! run of a level at its end, in one transaction (`submit_run`): the moves are replayed on the
//! level's fixed deck by `Engine`, in one library call for the whole run (`IEngine::replay`, #1211:
//! the same structure state, placement and assessment as a move of `Challenge`), in a game of this
//! contract's own storage. The class of `Engine` is the owner's (`set_engine_class`); the rules of
//! the campaigns and the stars are `CampaignsComponent`'s.
//! The score gives the stars (1 finished, 2 at 70 % of the target rounded up, 3 at the target);
//! the best stars of a level are kept, 2 bits per level and player, and the stars newly gained give
//! their spoils in one call to `Account` (`ISpoils::grant`, #1192, B8): 5 XP per star, once per
//! star, level and account, and the level's chest on its first 3 stars (basic in the first half of
//! its campaign, then rare, epic for the last level); no Cobbles (game-core's rules). Nothing is
//! paid in or permissioned: any account submits its own run.

/// The most levels of a campaign: the stars of a campaign are 2 bits per level in a `u128`.
pub const MAX_LEVELS: u8 = 64;
/// The most tiles a level draws after its starter: the whole base deck (72 cards, the starter's
/// card withdrawn, 71), with a margin. The drawn tiles take the ids 2 to 73.
pub const MAX_TILES: u32 = 72;
/// The most tiles a level places before the first draw (level 10 of the Tutorial places 5).
pub const MAX_PLACED: u32 = 16;
/// The id of the first placed tile, clear of the drawn ones (`PREPLACED_ID` of the client engine).
pub const PLACED_ID: u32 = 200;
/// The stars of a level: 1 finished, 2 at least 70 % of the target (rounded up), 3 the target.
pub const MAX_STARS: u8 = 3;
pub const TWO_STARS_PERCENT: u64 = 70;
/// The plans of a level's deck held by one storage page, a byte each.
pub const PAGE_PLANS: u32 = 31;

/// A campaign: its number of levels (1 to `MAX_LEVELS`) and its unlock rule: the average stars per
/// level the player must hold over every level of the campaigns before it (the owner's rule is 2;
/// the first campaign is always open). `level_count` 0: no such campaign.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct StoryCampaign {
    pub level_count: u8,
    pub unlock_average: u8,
}

/// A tile a level writes before the first draw (its starter, and the tiles it places): a plan
/// code (1 to 19, `types/plan.cairo`), an orientation code (1 North to 4 West) and a position, in
/// the game's coordinates (the usual starter is at `CENTER`, `CENTER`).
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct StoryTile {
    pub plan: u8,
    pub orientation: u8,
    pub x: u32,
    pub y: u32,
}

/// A level as the owner set it: the plans drawn after the starter, in draw order, the starter, the
/// tiles placed before the first draw, and the target score (3 stars: the optimum, or the best
/// score known for a long deck).
#[derive(Drop, Serde, Debug, PartialEq)]
pub struct StoryLevel {
    pub plans: Array<u8>,
    pub starter: StoryTile,
    pub placed: Array<StoryTile>,
    pub target: u32,
}

/// One move of a run, for the tile drawn at that step, as the client records it (#546, PVD-38's
/// `StoryMoveInput`): a discard (`discard` true; `orientation`, `x` and `y` are then ignored, 0 by
/// convention), or the tile built with `orientation` (1 North to 4 West) at `(x, y)`, the game's
/// coordinates, as `Challenge.build` takes them.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct StoryMove {
    pub discard: bool,
    pub orientation: u8,
    pub x: u32,
    pub y: u32,
}

/// A player's progress in a campaign: the best stars of level `l` in bits `2(l - 1)` and
/// `2(l - 1) + 1` of `stars`, and their sum.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct StoryProgress {
    pub stars: u128,
    pub total: u16,
}

#[starknet::interface]
pub trait IStory<TContractState> {
    /// Sets a campaign, owner only: `campaign_id` 1, or the one after a campaign that exists;
    /// `level_count` 1 to 64; `unlock_average` 0 to 3. Correctable: a lower `level_count` makes the
    /// levels above it unplayable, their stars kept. Emits `CampaignSet`.
    fn set_campaign(ref self: TContractState, campaign_id: u8, level_count: u8, unlock_average: u8);
    /// Sets a level of a campaign that exists, owner only: `level_id` 1 to its `level_count`;
    /// `plans` 1 to 72 plan codes, the deck after the starter in draw order; `placed` at most 16
    /// tiles, on distinct positions, none on the starter's; `target` non-zero. Correctable: a
    /// player's stars and best score are kept (stars already paid stay paid). Emits `LevelSet`.
    fn set_level(
        ref self: TContractState,
        campaign_id: u8,
        level_id: u8,
        plans: Span<u8>,
        starter: StoryTile,
        placed: Span<StoryTile>,
        target: u32,
    );
    /// The caller's whole run of level `level_index` (its `level_id`, from 1) of a campaign, one
    /// move per drawn tile: replayed on the level's deck (`'Tile: cannot place'`, `'Tile: no
    /// neighbors'`, `'Tile: already exists'` on an illegal move), scored, and its stars kept if
    /// better; the spoils of the stars newly gained (their XP, the level's chest on its first 3
    /// stars) are granted by `Account`, in one call. A level is locked until
    /// the one before it is finished (1 star); the first level of a campaign, until the caller has
    /// finished it, until the caller holds `unlock_average` stars per level over the levels the
    /// campaigns before it have now. Emits `RunSubmitted`; returns the run's stars.
    fn submit_run(
        ref self: TContractState, campaign_id: u8, level_index: u8, moves: Span<StoryMove>,
    ) -> u8;
    fn campaign(self: @TContractState, campaign_id: u8) -> StoryCampaign;
    fn level(self: @TContractState, campaign_id: u8, level_id: u8) -> StoryLevel;
    fn progress(self: @TContractState, player_id: felt252, campaign_id: u8) -> StoryProgress;
    /// The best stars (0 to 3) of a player on a level.
    fn stars(self: @TContractState, player_id: felt252, campaign_id: u8, level_id: u8) -> u8;
    fn best_score(self: @TContractState, player_id: felt252, campaign_id: u8, level_id: u8) -> u32;
}

/// The `Account` that grants the stars' spoils, set by the owner (#1192); `Story` is one of its
/// reporters.
#[starknet::interface]
pub trait IStoryAccount<TContractState> {
    /// Sets the `Account` that grants from now on: the owner only, never zero. Emits `AccountSet`.
    fn set_account(ref self: TContractState, account: starknet::ContractAddress);
    fn account(self: @TContractState) -> starknet::ContractAddress;
}

// The pure rules of a run (the stars, their spoils), in the component since #1211 (A7)
pub use paved::components::campaigns::{run_spoils, star_unit, stars_at, stars_of, stars_over};

#[starknet::contract]
pub mod Story {
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::campaigns::CampaignsComponent;
    pub use paved::components::campaigns::errors;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::engine::{Board, IEngineDispatcherTrait, IEngineHost, ReplayMove, Replayed};
    use paved::events::Event as PavedEvent;
    use paved::ports::access::AccessPort;
    use paved::ports::replay::ReplayPort;
    use paved::ports::spoils::{
        ISpoilsDispatcher, ISpoilsDispatcherTrait, Spoils, SpoilsPort, SpoilsTrait,
    };
    use starknet::storage::{StorageMapReadAccess, StoragePointerReadAccess};
    use starknet::{ClassHash, ContractAddress};
    use super::{
        IStory, IStoryAccount, StoryCampaign, StoryLevel, StoryMove, StoryProgress, StoryTile,
    };

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: CampaignsComponent, storage: story, event: CampaignsEvent);
    impl CampaignsInternalImpl = CampaignsComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;

    // Storage. The games the runs are replayed in live in `PavedStorage` (`paved::store`), under
    // the node `selector!("paved")`: no member here is named `paved`. Every member is flat: the
    // campaigns' at the names they had before #1211 (`CampaignsComponent`), the engine's class
    // (`engine_class`) new.

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        story: CampaignsComponent::Storage,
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
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        CampaignsEvent: CampaignsComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
    }

    // `Story`'s events, emitted by `CampaignsComponent` (`CampaignsEvent`, flat: the same names
    // and keys as before #1211)

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AccountSet {
        pub account: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CampaignSet {
        #[key]
        pub campaign_id: u8,
        pub level_count: u8,
        pub unlock_average: u8,
    }

    /// A level set or corrected: its number of drawn tiles and of placed tiles, and its target.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct LevelSet {
        #[key]
        pub campaign_id: u8,
        #[key]
        pub level_id: u8,
        pub tiles: u8,
        pub placed: u8,
        pub target: u32,
    }

    /// A run replayed: its game (in this contract), score and stars; the player's best stars on
    /// the level after it, the stars it gained, and their spoils granted by `Account`: the XP
    /// (`XpGained` there carries what was kept under the cap) and the chest's rank (0 none, 1
    /// basic, 2 rare, 3 epic; `ChestGranted` there).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct RunSubmitted {
        #[key]
        pub player_id: felt252,
        #[key]
        pub campaign_id: u8,
        #[key]
        pub level_id: u8,
        pub game_id: u32,
        pub score: u32,
        pub stars: u8,
        pub best_stars: u8,
        pub gained: u8,
        pub xp: u32,
        pub chest: u8,
    }

    /// `engine_class`: the class of `Engine` the runs are replayed by (`set_engine_class`).
    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        account_address: ContractAddress,
        engine_class: ClassHash,
    ) {
        self.story.initialize(account_address);
        self.ownable.initialize(owner);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl StoryImpl of IStory<ContractState> {
        fn set_campaign(
            ref self: ContractState, campaign_id: u8, level_count: u8, unlock_average: u8,
        ) {
            self.story.set_campaign(campaign_id, level_count, unlock_average);
        }

        fn set_level(
            ref self: ContractState,
            campaign_id: u8,
            level_id: u8,
            plans: Span<u8>,
            starter: StoryTile,
            placed: Span<StoryTile>,
            target: u32,
        ) {
            self.story.set_level(campaign_id, level_id, plans, starter, placed, target);
        }

        fn submit_run(
            ref self: ContractState, campaign_id: u8, level_index: u8, moves: Span<StoryMove>,
        ) -> u8 {
            self.story.submit_run(campaign_id, level_index, moves)
        }

        fn campaign(self: @ContractState, campaign_id: u8) -> StoryCampaign {
            self.story.campaign_of(campaign_id)
        }

        fn level(self: @ContractState, campaign_id: u8, level_id: u8) -> StoryLevel {
            self.story.level_of(campaign_id, level_id)
        }

        fn progress(self: @ContractState, player_id: felt252, campaign_id: u8) -> StoryProgress {
            self.story.progress_of(player_id, campaign_id)
        }

        fn stars(self: @ContractState, player_id: felt252, campaign_id: u8, level_id: u8) -> u8 {
            self.story.stars_of_level(player_id, campaign_id, level_id)
        }

        fn best_score(
            self: @ContractState, player_id: felt252, campaign_id: u8, level_id: u8,
        ) -> u32 {
            self.story.best_scores.read((player_id, campaign_id, level_id))
        }
    }

    #[abi(embed_v0)]
    impl StoryAccountImpl of IStoryAccount<ContractState> {
        fn set_account(ref self: ContractState, account: ContractAddress) {
            self.story.set_account(account);
        }

        fn account(self: @ContractState) -> ContractAddress {
            self.story.account.read()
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
        /// The class of `Engine` the runs are replayed by: the owner only, never zero, only a
        /// class that answers `ENGINE_VERSION` (`EngineHostComponent`). Emits `EngineClassSet`.
        fn set_engine_class(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.engine_host.set_class(class_hash);
        }

        fn engine_class(self: @ContractState) -> ClassHash {
            self.engine_host.engine_class.read()
        }
    }

    // Ports

    /// The owner (`OwnableComponent`); `Story` has no reporters.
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

    /// The `Engine` class of `EngineHostComponent`: one library call per run.
    impl ReplayLocal of ReplayPort<ContractState> {
        #[inline(always)]
        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            self.engine_host.engine().replay(board, moves)
        }
    }

    /// The `Account` of the wiring (`set_account`), read once: one grant per run that gains a star.
    impl SpoilsRemote of SpoilsPort<ContractState> {
        #[inline(always)]
        fn grant(ref self: ContractState, player_id: felt252, spoils: Spoils) -> u64 {
            ISpoilsDispatcher { contract_address: self.story.account_address() }
                .grant(player_id, spoils.pack())
        }
    }
}
