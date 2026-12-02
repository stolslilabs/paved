//! Campaigns component: the storage and rules of Story mode (`systems/story.cairo`,
//! `docs/architecture/story-mode.md`), moved out of the system file with the engine (#1211, A7):
//! the campaigns and levels as the owner set them, a player's stars and best scores, and the run
//! turned into one `replay` of the engine (`board`). The system keeps the entry points, its events
//! and the one library call. Storage, flat, at the names `Story` held them under (no address
//! moves): `missions`, `campaigns`, `levels`, `level_plans`, `level_placed`, `progress`,
//! `best_scores`.

use core::num::traits::Bounded;
use paved::engine::{Board, BoardTile, ReplayMove};
use paved::systems::story::{PAGE_PLANS, StoryLevel, StoryMove, StoryTile, TWO_STARS_PERCENT};
use paved::types::plan::Plan;

pub mod errors {
    pub const ZERO_MISSIONS_ADDRESS: felt252 = 'Story: missions is zero';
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
    use paved::systems::story::{StoryCampaign, StoryLevel, StoryProgress, StoryTile};
    use starknet::ContractAddress;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
    };
    use super::{MASK_16, MASK_32, MASK_8, PAGE_PLANS, TWO_POW_128, TWO_POW_16, TWO_POW_8, errors};

    #[storage]
    pub struct Storage {
        /// The `Missions` that pays the stars; written by the constructor and `set_missions`.
        pub missions: ContractAddress,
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
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        fn missions_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let missions = self.missions.read();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            missions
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
