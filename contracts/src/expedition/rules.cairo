//! The Expedition's pure rules (#1197, C5): game-core's `expedition.ts` (the ration's figures, the
//! map's bounds, the objectives' bits, the score, the tiers). The storage and the moves are
//! `ExpeditionComponent`'s.

use paved::constants::CENTER;
use paved::engine::BoardTile;
use paved::ration::rules::Ration;
use super::maps::{ExpeditionMap, OBJECTIVES, objective};

/// The ration: 6 cards a day, a hand of 12, 7 days (a bag of 42).
pub const RATION: Ration = Ration { daily: 6, cap: 12, days: 7 };
/// The level the claim asks (no farming accounts).
pub const CLAIM_LEVEL: u16 = 3;
/// The points a discard takes, at most the total (bonuses included).
pub const DISCARD_POINTS: u32 = 50;

/// The map: 11 by 12 cells, the camp at `(CENTER, CENTER)`; a cell outside takes no tile.
pub const MIN_X: u32 = CENTER - 5;
pub const MAX_X: u32 = CENTER + 5;
pub const MIN_Y: u32 = CENTER - 4;
pub const MAX_Y: u32 = CENTER + 7;

pub mod errors {
    pub const NO_BOARD: felt252 = 'Expedition: no board';
    pub const WRONG_PERIOD: felt252 = 'Expedition: not this week';
    pub const CLOSED: felt252 = 'Expedition: closed';
    pub const DRAWN: felt252 = 'Expedition: day drawn';
    pub const DRAW_FIRST: felt252 = 'Expedition: draw first';
    pub const OFF_MAP: felt252 = 'Expedition: off the map';
    pub const OFF_TRAIL: felt252 = 'Expedition: not on the trail';
    pub const NOT_OVER: felt252 = 'Expedition: week not over';
    pub const CLAIMED: felt252 = 'Expedition: already claimed';
    pub const NO_TIER: felt252 = 'Expedition: no tier reached';
}

/// The highest tier a total score reaches, and its Cobbles: 0 under the first. Scout 4,000 (20),
/// Pathfinder 6,000 (40), Explorer 8,000 (70), Cartographer 10,000 (100).
pub fn tier_of(score: u32) -> (u8, u32) {
    if score >= 10_000 {
        (4, 100)
    } else if score >= 8_000 {
        (3, 70)
    } else if score >= 6_000 {
        (2, 40)
    } else if score >= 4_000 {
        (1, 20)
    } else {
        (0, 0)
    }
}

/// Whether a cell is on the map.
#[inline(always)]
pub fn on_map(x: u32, y: u32) -> bool {
    x >= MIN_X && x <= MAX_X && y >= MIN_Y && y <= MAX_Y
}

/// The bit of cell `(x, y)` in the ring of the 8 cells around `centre`, 0 when not in it: rows
/// from the south, west to east, the centre skipped.
pub fn ring_bit(centre: BoardTile, x: u32, y: u32) -> u16 {
    if x + 1 < centre.x || x > centre.x + 1 || y + 1 < centre.y || y > centre.y + 1 {
        return 0;
    }
    let column = x + 1 - centre.x;
    let row = y + 1 - centre.y;
    let index = row * 3 + column;
    if index == 4 {
        return 0;
    }
    let index = if index > 4 {
        index - 1
    } else {
        index
    };
    let mut bit: u16 = 1;
    let mut shift = index;
    while shift != 0 {
        bit *= 2;
        shift -= 1;
    }
    bit
}

/// The written tile at `(x, y)`: its index, or `None`.
pub fn written_at(tiles: Span<BoardTile>, x: u32, y: u32) -> Option<u8> {
    let mut index: u8 = 0;
    for tile in tiles {
        if *tile.x == x && *tile.y == y {
            return Option::Some(index);
        }
        index += 1;
    }
    Option::None
}

/// The surround slot of objective `index` (its 8 bits in the board): the ruin's 0, the summer's
/// landmark 1.
#[inline(always)]
pub fn surround_shift(index: u8) -> u32 {
    if index == 3 {
        0x100
    } else {
        1
    }
}

/// The bonuses of the objectives done (`done`, bit `i` for objective `i`).
pub fn bonus_of(map: @ExpeditionMap, done: u8) -> u32 {
    let mut bonus: u32 = 0;
    let mut index: u8 = 0;
    let mut bit: u8 = 1;
    while index != OBJECTIVES {
        if done & bit != 0 {
            bonus += objective(map, index).bonus;
        }
        index += 1;
        bit *= 2;
    }
    bonus
}

/// The surround bits of a new board: the written tiles already in the rings.
pub fn initial_surround(map: @ExpeditionMap) -> u16 {
    let mut bits: u32 = 0;
    let mut index: u8 = 0;
    while index != OBJECTIVES {
        let goal = objective(map, index);
        if goal.kind == super::maps::SURROUND {
            let centre = *map.tiles[goal.first.into()];
            for tile in *map.tiles {
                bits = bits | ring_bit(centre, *tile.x, *tile.y).into() * surround_shift(index);
            }
        }
        index += 1;
    }
    bits.try_into().unwrap()
}
