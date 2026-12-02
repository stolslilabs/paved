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
//! the best stars of a level are kept, 2 bits per level and player, and the stars newly gained are
//! paid in cobbles through `Missions` (`IMissionsStory::credit_story`, 5, 10 and 15 per star), once
//! per star, level and account. Nothing is paid in or permissioned: any account submits its own
//! run.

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
    /// better; the stars newly gained are paid in cobbles by `Missions`. A level is locked until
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

/// The `Missions` that pays the stars, set by the owner (as `IChallengeWiring`).
#[starknet::interface]
pub trait IStoryMissions<TContractState> {
    /// Sets the `Missions` paid from from now on: the owner only, never zero. Emits `MissionsSet`.
    fn set_missions(ref self: TContractState, missions: starknet::ContractAddress);
    fn missions(self: @TContractState) -> starknet::ContractAddress;
}

// The pure rules of a run (the stars), in the component since #1211 (A7)
pub use paved::components::campaigns::{star_unit, stars_at, stars_of, stars_over};

#[starknet::contract]
pub mod Story {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;

    pub use paved::components::campaigns::errors;
    use paved::components::campaigns::{
        CampaignsComponent, TWO_POW_128, TWO_POW_16, TWO_POW_8, assert_plan, assert_tile, board,
        tile_word,
    };
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::engine::{IEngineDispatcherTrait, IEngineHost};
    use paved::events::Event as PavedEvent;
    use paved::systems::missions::{IMissionsStoryDispatcher, IMissionsStoryDispatcherTrait};
    use starknet::storage::{
        StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ClassHash, ContractAddress, get_caller_address};
    use super::{
        IStory, IStoryMissions, MAX_LEVELS, MAX_PLACED, MAX_STARS, MAX_TILES, PAGE_PLANS,
        StoryCampaign, StoryLevel, StoryMove, StoryProgress, StoryTile, star_unit, stars_at,
        stars_of, stars_over,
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
        MissionsSet: MissionsSet,
        CampaignSet: CampaignSet,
        LevelSet: LevelSet,
        RunSubmitted: RunSubmitted,
    }
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MissionsSet {
        pub missions: ContractAddress,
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
    /// the level after it, the stars it gained (paid now) and the cobbles `Missions` credited for
    /// them (its `CobblesClaimed`, one per star, carry the balance).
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
        pub cobbles: u32,
    }

    /// `engine_class`: the class of `Engine` the runs are replayed by (`set_engine_class`).
    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        missions_address: ContractAddress,
        engine_class: ClassHash,
    ) {
        assert(missions_address.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
        self.ownable.initialize(owner);
        self.story.missions.write(missions_address);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl StoryImpl of IStory<ContractState> {
        fn set_campaign(
            ref self: ContractState, campaign_id: u8, level_count: u8, unlock_average: u8,
        ) {
            // [Check] The owner; the campaigns are numbered from 1 with no gap
            self.ownable.assert_only_owner();
            assert(campaign_id != 0, errors::INVALID_CAMPAIGN);
            if campaign_id > 1 {
                assert(
                    self.story.campaign_of(campaign_id - 1).level_count != 0,
                    errors::INVALID_CAMPAIGN,
                );
            }
            assert(level_count != 0 && level_count <= MAX_LEVELS, errors::INVALID_LEVEL_COUNT);
            assert(unlock_average <= MAX_STARS, errors::INVALID_UNLOCK);
            // [Effect] Set
            let word: u128 = level_count.into() + unlock_average.into() * TWO_POW_8;
            self.story.campaigns.write(campaign_id, word.into());
            self.emit(CampaignSet { campaign_id, level_count, unlock_average });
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
            // [Check] The owner, a level of a campaign that exists
            self.ownable.assert_only_owner();
            let campaign = self.story.campaign_of(campaign_id);
            assert(campaign.level_count != 0, errors::INVALID_CAMPAIGN);
            assert(level_id != 0 && level_id <= campaign.level_count, errors::INVALID_LEVEL);
            // [Check] The deck, the tiles written before the first draw, the target
            assert(plans.len() != 0 && plans.len() <= MAX_TILES, errors::INVALID_PLANS);
            for plan in plans {
                assert_plan(*plan);
            }
            assert_tile(starter);
            assert(placed.len() <= MAX_PLACED, errors::TOO_MANY_PLACED);
            let mut i = 0;
            while i < placed.len() {
                let tile = *placed.at(i);
                assert_tile(tile);
                assert(tile.x != starter.x || tile.y != starter.y, errors::INVALID_TILE);
                let mut j = i + 1;
                while j < placed.len() {
                    let other = *placed.at(j);
                    assert(tile.x != other.x || tile.y != other.y, errors::INVALID_TILE);
                    j += 1;
                }
                i += 1;
            }
            assert(target != 0, errors::INVALID_TARGET);
            // [Effect] The header, the plans by page, the placed tiles
            let key = (campaign_id, level_id);
            let tiles: u8 = plans.len().try_into().unwrap();
            let count: u8 = placed.len().try_into().unwrap();
            let low: u128 = tiles.into() + count.into() * TWO_POW_8 + target.into() * TWO_POW_16;
            self.story.levels.write(key, low.into() + tile_word(starter) * TWO_POW_128);
            let mut page: u8 = 0;
            let mut word: u256 = 0;
            let mut unit: u256 = 1;
            let mut index: u32 = 0;
            for plan in plans {
                word += (*plan).into() * unit;
                unit *= 0x100;
                index += 1;
                if index % PAGE_PLANS == 0 || index == plans.len() {
                    self
                        .story
                        .level_plans
                        .write((campaign_id, level_id, page), word.try_into().unwrap());
                    page += 1;
                    word = 0;
                    unit = 1;
                }
            }
            let mut index: u8 = 0;
            for tile in placed {
                self.story.level_placed.write((campaign_id, level_id, index), tile_word(*tile));
                index += 1;
            }
            self.emit(LevelSet { campaign_id, level_id, tiles, placed: count, target });
        }

        fn submit_run(
            ref self: ContractState, campaign_id: u8, level_index: u8, moves: Span<StoryMove>,
        ) -> u8 {
            let level_id = level_index;
            let player_id: felt252 = get_caller_address().into();
            // [Check] The level exists and is in its campaign
            let campaign = self.story.campaign_of(campaign_id);
            assert(campaign.level_count != 0, errors::INVALID_CAMPAIGN);
            assert(level_id != 0 && level_id <= campaign.level_count, errors::INVALID_LEVEL);
            let level = self.story.level_of(campaign_id, level_id);
            assert(level.target != 0, errors::NO_LEVEL);
            // [Check] The level is unlocked: the one before it finished; for the first one, the
            // campaign's average over the levels the campaigns before it have now (the stars of a
            // level the owner removed do not count). A first level the player has finished stays
            // open: the campaign was open then, and its later levels stay open too
            let progress = self.story.progress_of(player_id, campaign_id);
            if level_id > 1 {
                assert(stars_at(progress.stars, level_id - 1) != 0, errors::LEVEL_LOCKED);
            } else if campaign_id > 1 && stars_at(progress.stars, 1) == 0 {
                let mut levels: u32 = 0;
                let mut stars: u32 = 0;
                let mut id: u8 = 1;
                while id < campaign_id {
                    let count = self.story.campaign_of(id).level_count;
                    levels += count.into();
                    stars += stars_over(self.story.progress_of(player_id, id).stars, count);
                    id += 1;
                }
                assert(stars >= levels * campaign.unlock_average.into(), errors::CAMPAIGN_LOCKED);
            }
            // [Check] One move per drawn tile; [Effect] the run, replayed
            assert(moves.len() == level.plans.len(), errors::INVALID_MOVES);
            let (board, moves) = board(player_id, @level, moves);
            let replayed = self.engine_host.engine().replay(board, moves);
            let (game_id, score) = (replayed.game_id, replayed.score);
            // [Effect] The best score and the best stars; the stars gained are paid
            let stars = stars_of(score, level.target);
            let key = (player_id, campaign_id, level_id);
            if score > self.story.best_scores.read(key) {
                self.story.best_scores.write(key, score);
            }
            let held = stars_at(progress.stars, level_id);
            let (best_stars, gained) = if stars > held {
                let unit = star_unit(level_id);
                let raised = StoryProgress {
                    stars: progress.stars + (stars - held).into() * unit,
                    total: progress.total + (stars - held).into(),
                };
                self.story.write_progress(player_id, campaign_id, raised);
                (stars, stars - held)
            } else {
                (held, 0)
            };
            // [Interaction] The cobbles of the stars gained, through `Missions` (the purse's)
            let cobbles = if gained != 0 {
                IMissionsStoryDispatcher { contract_address: self.story.missions_address() }
                    .credit_story(player_id, campaign_id, level_id, held, stars)
            } else {
                0
            };
            self
                .emit(
                    RunSubmitted {
                        player_id,
                        campaign_id,
                        level_id,
                        game_id,
                        score,
                        stars,
                        best_stars,
                        gained,
                        cobbles,
                    },
                );
            stars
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
            if level_id == 0 || level_id > MAX_LEVELS {
                return 0;
            }
            stars_at(self.story.progress_of(player_id, campaign_id).stars, level_id)
        }

        fn best_score(
            self: @ContractState, player_id: felt252, campaign_id: u8, level_id: u8,
        ) -> u32 {
            self.story.best_scores.read((player_id, campaign_id, level_id))
        }
    }

    #[abi(embed_v0)]
    impl StoryMissionsImpl of IStoryMissions<ContractState> {
        fn set_missions(ref self: ContractState, missions: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            self.story.missions.write(missions);
            self.emit(MissionsSet { missions });
        }

        fn missions(self: @ContractState) -> ContractAddress {
            self.story.missions.read()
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
}
