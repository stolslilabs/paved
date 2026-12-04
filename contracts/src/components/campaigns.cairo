//! Campaigns component: the storage and rules of Story mode (`systems/story.cairo`,
//! `docs/architecture/story-mode.md`), moved out of the system file with the engine (#1211, A7):
//! the campaigns and levels the owner sets (their checks and packing), a run (the unlock, one
//! `replay` of the engine, the best score, the stars and their spoils), the wiring of `Account`.
//! It names no other contract: the engine is the `Replay` port, the spoils of the stars gained
//! (their XP and a level's chest, #1192, B8) the `Spoils` port, one grant per run that gains a
//! star, the owner the `Access` port (`paved::ports`). Storage, flat: `account`, `campaigns`,
//! `levels`, `level_plans`, `level_placed`, `progress`, `best_scores`. Events: `Story`'s, flat.

use core::num::traits::Bounded;
use paved::chests::rules::story_rank;
use paved::engine::{Board, BoardTile, ReplayMove};
use paved::level::curve::{STAR_XP, XP_STORY};
use paved::ports::spoils::Spoils;
use paved::systems::story::{PAGE_PLANS, StoryLevel, StoryMove, StoryTile, TWO_STARS_PERCENT};
use paved::types::plan::Plan;

pub mod errors {
    pub const ZERO_ACCOUNT_ADDRESS: felt252 = 'Story: account is zero';
    pub const INVALID_CAMPAIGN: felt252 = 'Story: invalid campaign';
    pub const INVALID_LEVEL_COUNT: felt252 = 'Story: invalid level count';
    pub const INVALID_UNLOCK: felt252 = 'Story: invalid unlock';
    pub const INVALID_LEVEL: felt252 = 'Story: invalid level';
    pub const INVALID_PLANS: felt252 = 'Story: invalid plans';
    pub const INVALID_PLAN: felt252 = 'Story: invalid plan';
    pub const INVALID_TILE: felt252 = 'Story: invalid tile';
    pub const TOO_MANY_PLACED: felt252 = 'Story: too many placed';
    pub const INVALID_TARGET: felt252 = 'Story: invalid target';
    pub const NO_LEVEL: felt252 = 'Story: no level';
    pub const LEVEL_LOCKED: felt252 = 'Story: level locked';
    pub const CAMPAIGN_LOCKED: felt252 = 'Story: campaign locked';
    pub const INVALID_MOVES: felt252 = 'Story: invalid moves';
    pub const INVALID_POSITION: felt252 = 'Story: invalid position';
    pub const INVALID_ORIENTATION: felt252 = 'Story: invalid orientation';
    pub const NO_REPORTER: felt252 = 'Story: no reporters';
}

// Packing

pub const TWO_POW_8: u128 = 0x100;
pub const TWO_POW_16: u128 = 0x10000;
const TWO_POW_48: u128 = 0x1000000000000;
pub const TWO_POW_128: felt252 = 0x100000000000000000000000000000000;
pub const MASK_8: u128 = 0xff;
pub const MASK_16: u128 = 0xffff;
pub const MASK_32: u128 = 0xffffffff;

/// The stars of `score` against `target`: 1 (a finished run), 2 from 70 % of the target rounded
/// up, 3 from the target.
pub fn stars_of(score: u32, target: u32) -> u8 {
    if score >= target {
        3
    } else if score.into() * 100_u64 >= target.into() * TWO_STARS_PERCENT {
        2
    } else {
        1
    }
}

/// The spoils of a run of level `level_id` (from 1) of a campaign of `levels` levels that scored
/// `stars` on a level whose best was `held` (#1192, B8; game-core's `storyXp` and
/// `storyChestRank`): 5 XP per star gained (`STAR_XP`), and the level's chest when the run is its
/// first 3 stars (`story_rank`: basic in the first half of the campaign, then rare, epic for the
/// last level). No Cobbles. Nothing (`xp` 0, `chest` 0) when no star is gained: no grant is made.
pub fn run_spoils(level_id: u8, levels: u8, held: u8, stars: u8) -> Spoils {
    if stars <= held {
        return Default::default();
    }
    Spoils {
        xp: (stars - held).into() * STAR_XP,
        chest: story_rank(level_id, levels, held, stars),
        source: XP_STORY,
        league: 0,
        cobbles: 0,
    }
}

/// The unit of level `level_id`'s two bits in a progress word: `4^(level_id - 1)`.
pub fn star_unit(level_id: u8) -> u128 {
    let mut unit: u128 = 1;
    let mut i: u8 = 1;
    while i < level_id {
        unit *= 4;
        i += 1;
    }
    unit
}

/// The stars of `level_id` in a progress word.
pub fn stars_at(stars: u128, level_id: u8) -> u8 {
    ((stars / star_unit(level_id)) % 4).try_into().unwrap()
}

/// The stars held over levels 1 to `level_count` of a progress word (the levels a campaign has
/// now).
pub fn stars_over(stars: u128, level_count: u8) -> u32 {
    let mut word = stars;
    let mut sum: u32 = 0;
    let mut level: u8 = 0;
    while level < level_count && word != 0 {
        sum += (word % 4).try_into().unwrap();
        word /= 4;
        level += 1;
    }
    sum
}

/// A plan code a deck can hold: 1 to 19.
pub fn assert_plan(plan: u8) {
    let value: Plan = plan.into();
    let code: u8 = value.into();
    assert(plan != 0 && code == plan, errors::INVALID_PLAN);
}

/// A tile a level writes: a plan, an orientation (1 to 4) and a position whose 8 neighbours are in
/// `u32`.
pub fn assert_tile(tile: StoryTile) {
    assert_plan(tile.plan);
    assert(tile.orientation >= 1 && tile.orientation <= 4, errors::INVALID_TILE);
    assert_position(tile.x, tile.y);
}

/// As `Challenge.build`: the position has its 8 neighbours in `u32`.
fn assert_position(x: u32, y: u32) {
    assert(
        x != 0 && y != 0 && x != Bounded::<u32>::MAX && y != Bounded::<u32>::MAX,
        errors::INVALID_POSITION,
    );
}

/// A tile in 80 bits: plan [0, 8) · orientation [8, 16) · x [16, 48) · y [48, 80).
pub fn tile_word(tile: StoryTile) -> felt252 {
    let word: u128 = tile.plan.into()
        + tile.orientation.into() * TWO_POW_8
        + tile.x.into() * TWO_POW_16
        + tile.y.into() * TWO_POW_48;
    word.into()
}

pub fn tile_of(word: u128) -> StoryTile {
    StoryTile {
        plan: (word & MASK_8).try_into().unwrap(),
        orientation: ((word / TWO_POW_8) & MASK_8).try_into().unwrap(),
        x: ((word / TWO_POW_16) & MASK_32).try_into().unwrap(),
        y: ((word / TWO_POW_48) & MASK_32).try_into().unwrap(),
    }
}

fn board_tile(tile: StoryTile) -> BoardTile {
    BoardTile { plan: tile.plan, orientation: tile.orientation, x: tile.x, y: tile.y }
}

/// A run of `level` by `player_id` as one replay of the engine: a new board (the starter, tile 1,
/// and the placed tiles from `PLACED_ID`, not kept), each plan of the deck in order built or
/// discarded by its move, every built move checked and fitted. A built move's orientation and
/// position are checked here first, with Story's errors (the engine checks them again, with its
/// own); the free cell and the fit are the engine's (`'Tile: already exists'`, `'Tile: cannot
/// place'`). The caller has checked one move per plan.
pub fn board(
    player_id: felt252, level: @StoryLevel, moves: Span<StoryMove>,
) -> (Board, Span<ReplayMove>) {
    let mut placed: Array<BoardTile> = array![];
    for tile in level.placed.span() {
        placed.append(board_tile(*tile));
    }
    let mut replayed: Array<ReplayMove> = array![];
    let mut plans = level.plans.span();
    for move in moves {
        let move = *move;
        let plan = *plans.pop_front().unwrap();
        if !move.discard {
            assert(move.orientation >= 1 && move.orientation <= 4, errors::INVALID_ORIENTATION);
            assert_position(move.x, move.y);
        }
        replayed
            .append(
                ReplayMove {
                    plan,
                    discard: move.discard,
                    orientation: move.orientation,
                    x: move.x,
                    y: move.y,
                },
            );
    }
    let board = Board {
        game_id: 0,
        player_id,
        tile_limit: (level.plans.len() + 1).try_into().unwrap(),
        starter: board_tile(*level.starter),
        placed: placed.span(),
        checked: true,
        fits: true,
        kept: false,
    };
    (board, replayed.span())
}

#[starknet::component]
pub mod CampaignsComponent {
    use core::num::traits::Zero;
    use paved::ports::access::AccessPort;
    use paved::ports::replay::ReplayPort;
    use paved::ports::spoils::SpoilsPort;
    use paved::systems::story::Story::{AccountSet, CampaignSet, LevelSet, RunSubmitted};
    use paved::systems::story::{
        MAX_LEVELS, MAX_PLACED, MAX_STARS, MAX_TILES, StoryCampaign, StoryLevel, StoryMove,
        StoryProgress, StoryTile,
    };
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address};
    use super::{
        MASK_16, MASK_32, MASK_8, PAGE_PLANS, TWO_POW_128, TWO_POW_16, TWO_POW_8, assert_plan,
        assert_tile, board, errors, run_spoils, star_unit, stars_at, stars_of, stars_over,
        tile_word,
    };

    #[storage]
    pub struct Storage {
        /// The `Account` the spoils of the stars are granted by; written by the constructor and
        /// `set_account`.
        pub account: ContractAddress,
        /// A campaign (key `campaign_id`): `level_count` [0, 8) · `unlock_average` [8, 16).
        pub campaigns: Map<u8, felt252>,
        /// A level's header (key `(campaign_id, level_id)`): the number of plans [0, 8), of placed
        /// tiles [8, 16), the target [16, 48); the starter in the high half (`tile_word`). 0: no
        /// level.
        pub levels: Map<(u8, u8), felt252>,
        /// A level's plans, `PAGE_PLANS` per page, a byte each, the first in the lowest byte (key
        /// `(campaign_id, level_id, page)`).
        pub level_plans: Map<(u8, u8, u8), felt252>,
        /// A level's placed tiles (key `(campaign_id, level_id, index)`, `tile_word`).
        pub level_placed: Map<(u8, u8, u8), felt252>,
        /// A player's stars in a campaign (key `(player_id, campaign_id)`): 2 bits per level in the
        /// low half (`StoryProgress.stars`), their sum in the high half.
        pub progress: Map<(felt252, u8), felt252>,
        /// A player's best score on a level (key `(player_id, campaign_id, level_id)`).
        pub best_scores: Map<(felt252, u8, u8), u32>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        AccountSet: AccountSet,
        CampaignSet: CampaignSet,
        LevelSet: LevelSet,
        RunSubmitted: RunSubmitted,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Replay: ReplayPort<TContractState>,
        impl Spoils: SpoilsPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The constructor's: the `Account` that grants the stars' spoils, never zero.
        fn initialize(ref self: ComponentState<TContractState>, account: ContractAddress) {
            assert(account.is_non_zero(), errors::ZERO_ACCOUNT_ADDRESS);
            self.account.write(account);
        }

        /// Sets the `Account` that grants the stars' spoils: the owner only, never zero.
        fn set_account(ref self: ComponentState<TContractState>, account: ContractAddress) {
            Access::assert_owner(self.get_contract());
            assert(account.is_non_zero(), errors::ZERO_ACCOUNT_ADDRESS);
            self.account.write(account);
            self.emit(AccountSet { account });
        }

        /// Sets a campaign: the owner only; the campaigns are numbered from 1 with no gap.
        fn set_campaign(
            ref self: ComponentState<TContractState>,
            campaign_id: u8,
            level_count: u8,
            unlock_average: u8,
        ) {
            // [Check] The owner; the campaigns are numbered from 1 with no gap
            Access::assert_owner(self.get_contract());
            assert(campaign_id != 0, errors::INVALID_CAMPAIGN);
            if campaign_id > 1 {
                assert(
                    self.campaign_of(campaign_id - 1).level_count != 0, errors::INVALID_CAMPAIGN,
                );
            }
            assert(level_count != 0 && level_count <= MAX_LEVELS, errors::INVALID_LEVEL_COUNT);
            assert(unlock_average <= MAX_STARS, errors::INVALID_UNLOCK);
            // [Effect] Set
            let word: u128 = level_count.into() + unlock_average.into() * TWO_POW_8;
            self.campaigns.write(campaign_id, word.into());
            self.emit(CampaignSet { campaign_id, level_count, unlock_average });
        }

        /// Sets or corrects a level of a campaign that exists: the owner only.
        fn set_level(
            ref self: ComponentState<TContractState>,
            campaign_id: u8,
            level_id: u8,
            plans: Span<u8>,
            starter: StoryTile,
            placed: Span<StoryTile>,
            target: u32,
        ) {
            // [Check] The owner, a level of a campaign that exists
            Access::assert_owner(self.get_contract());
            let campaign = self.campaign_of(campaign_id);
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
            self.levels.write(key, low.into() + tile_word(starter) * TWO_POW_128);
            let mut page: u8 = 0;
            let mut word: u256 = 0;
            let mut unit: u256 = 1;
            let mut index: u32 = 0;
            for plan in plans {
                word += (*plan).into() * unit;
                unit *= 0x100;
                index += 1;
                if index % PAGE_PLANS == 0 || index == plans.len() {
                    self.level_plans.write((campaign_id, level_id, page), word.try_into().unwrap());
                    page += 1;
                    word = 0;
                    unit = 1;
                }
            }
            let mut index: u8 = 0;
            for tile in placed {
                self.level_placed.write((campaign_id, level_id, index), tile_word(*tile));
                index += 1;
            }
            self.emit(LevelSet { campaign_id, level_id, tiles, placed: count, target });
        }

        /// A run of level `level_id` of `campaign_id` by the caller: one move per drawn tile,
        /// replayed by the engine (`Replay` port); the best score and the best stars kept; the
        /// spoils of the stars gained (`run_spoils`: their XP, the level's chest on its first 3
        /// stars) granted in one call (`Spoils` port), none when no star is gained. Returns the
        /// run's stars.
        fn submit_run(
            ref self: ComponentState<TContractState>,
            campaign_id: u8,
            level_id: u8,
            moves: Span<StoryMove>,
        ) -> u8 {
            let player_id: felt252 = get_caller_address().into();
            // [Check] The level exists and is in its campaign
            let campaign = self.campaign_of(campaign_id);
            assert(campaign.level_count != 0, errors::INVALID_CAMPAIGN);
            assert(level_id != 0 && level_id <= campaign.level_count, errors::INVALID_LEVEL);
            let level = self.level_of(campaign_id, level_id);
            assert(level.target != 0, errors::NO_LEVEL);
            // [Check] The level is unlocked: the one before it finished; for the first one, the
            // campaign's average over the levels the campaigns before it have now (the stars of a
            // level the owner removed do not count). A first level the player has finished stays
            // open: the campaign was open then, and its later levels stay open too
            let progress = self.progress_of(player_id, campaign_id);
            if level_id > 1 {
                assert(stars_at(progress.stars, level_id - 1) != 0, errors::LEVEL_LOCKED);
            } else if campaign_id > 1 && stars_at(progress.stars, 1) == 0 {
                let mut levels: u32 = 0;
                let mut stars: u32 = 0;
                let mut id: u8 = 1;
                while id < campaign_id {
                    let count = self.campaign_of(id).level_count;
                    levels += count.into();
                    stars += stars_over(self.progress_of(player_id, id).stars, count);
                    id += 1;
                }
                assert(stars >= levels * campaign.unlock_average.into(), errors::CAMPAIGN_LOCKED);
            }
            // [Check] One move per drawn tile; [Effect] the run, replayed
            assert(moves.len() == level.plans.len(), errors::INVALID_MOVES);
            let (board, moves) = board(player_id, @level, moves);
            let mut contract = self.get_contract_mut();
            let replayed = Replay::replay(ref contract, board, moves);
            let (game_id, score) = (replayed.game_id, replayed.score);
            // [Effect] The best score and the best stars
            let stars = stars_of(score, level.target);
            let key = (player_id, campaign_id, level_id);
            if score > self.best_scores.read(key) {
                self.best_scores.write(key, score);
            }
            let held = stars_at(progress.stars, level_id);
            let (best_stars, gained) = if stars > held {
                let unit = star_unit(level_id);
                let raised = StoryProgress {
                    stars: progress.stars + (stars - held).into() * unit,
                    total: progress.total + (stars - held).into(),
                };
                self.write_progress(player_id, campaign_id, raised);
                (stars, stars - held)
            } else {
                (held, 0)
            };
            // [Interaction] The spoils of the stars gained: one grant, none without a new star
            let spoils = run_spoils(level_id, campaign.level_count, held, stars);
            if gained != 0 {
                Spoils::grant(ref contract, player_id, spoils);
            }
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
                        xp: spoils.xp,
                        chest: spoils.chest,
                    },
                );
            stars
        }

        /// The stars of `level_id` held by `player_id` (0 for a level out of range).
        fn stars_of_level(
            self: @ComponentState<TContractState>,
            player_id: felt252,
            campaign_id: u8,
            level_id: u8,
        ) -> u8 {
            if level_id == 0 || level_id > MAX_LEVELS {
                return 0;
            }
            stars_at(self.progress_of(player_id, campaign_id).stars, level_id)
        }

        /// The `Account` the spoils are granted by (the host's `Spoils` port reads it once).
        fn account_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let account = self.account.read();
            assert(account.is_non_zero(), errors::ZERO_ACCOUNT_ADDRESS);
            account
        }

        fn campaign_of(self: @ComponentState<TContractState>, campaign_id: u8) -> StoryCampaign {
            let word: u256 = self.campaigns.read(campaign_id).into();
            StoryCampaign {
                level_count: (word.low & MASK_8).try_into().unwrap(),
                unlock_average: ((word.low / TWO_POW_8) & MASK_8).try_into().unwrap(),
            }
        }

        /// The level as set; a level never set has no plans and target 0.
        fn level_of(
            self: @ComponentState<TContractState>, campaign_id: u8, level_id: u8,
        ) -> StoryLevel {
            let header: u256 = self.levels.read((campaign_id, level_id)).into();
            let tiles: u32 = (header.low & MASK_8).try_into().unwrap();
            let count: u8 = ((header.low / TWO_POW_8) & MASK_8).try_into().unwrap();
            let mut plans: Array<u8> = array![];
            let mut page: u8 = 0;
            while plans.len() < tiles {
                let mut word: u256 = self.level_plans.read((campaign_id, level_id, page)).into();
                let mut i = 0;
                while i < PAGE_PLANS && plans.len() < tiles {
                    plans.append((word.low & MASK_8).try_into().unwrap());
                    word /= 0x100;
                    i += 1;
                }
                page += 1;
            }
            let mut placed: Array<StoryTile> = array![];
            let mut index: u8 = 0;
            while index < count {
                let word: u256 = self.level_placed.read((campaign_id, level_id, index)).into();
                placed.append(super::tile_of(word.low));
                index += 1;
            }
            StoryLevel {
                plans,
                starter: super::tile_of(header.high),
                placed,
                target: ((header.low / TWO_POW_16) & MASK_32).try_into().unwrap(),
            }
        }

        fn progress_of(
            self: @ComponentState<TContractState>, player_id: felt252, campaign_id: u8,
        ) -> StoryProgress {
            let word: u256 = self.progress.read((player_id, campaign_id)).into();
            StoryProgress { stars: word.low, total: (word.high & MASK_16).try_into().unwrap() }
        }

        fn write_progress(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            campaign_id: u8,
            progress: StoryProgress,
        ) {
            let word: felt252 = progress.stars.into() + progress.total.into() * TWO_POW_128;
            self.progress.write((player_id, campaign_id), word);
        }
    }
}
