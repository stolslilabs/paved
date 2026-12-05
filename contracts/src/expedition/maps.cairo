//! The Expedition's maps (#1197, C5): the four seasons' maps of game-core's `EXPEDITION_MAPS`
//! (`packages/game-core/src/expedition.ts`), owner data as Story's levels, constants of the class.
//! A week plays the map of its season, the four in turn (`schedule::clock::variant(week, 4)`:
//! winter, spring, summer, autumn).
//!
//! A map is its written tiles, in order (the ids `engine::PLACED_ID` and up), the cards its bag
//! always holds (`needs`) and its season's objective. Every map has the near sites first: the two
//! villages on the camp's road (tiles 0 and 1, sites 0 and 1), the ruin (tile 2, site 2) and the
//! old crossroads (tile 3, site 3); the season's landmark is site 4, its tiles from 4 on. A
//! position is relative to the camp at `(CENTER, CENTER)`.

use paved::constants::CENTER;
use paved::engine::BoardTile;

/// The seasons, in the order the weeks play them.
pub const WINTER: u8 = 0;
pub const SPRING: u8 = 1;
pub const SUMMER: u8 = 2;
pub const AUTUMN: u8 = 3;
pub const SEASONS: u32 = 4;

/// The kinds of objective: a site reached (a tile laid against one of its tiles), the 8 cells
/// around a tile laid, one closed structure of a category through every tile of a range.
pub const REACH: u8 = 1;
pub const SURROUND: u8 = 2;
pub const CLOSE: u8 = 3;

/// The categories an objective closes (`types::category`).
pub const FOREST: u8 = 1;
pub const ROAD: u8 = 2;
pub const CITY: u8 = 3;

/// The site of the season's landmark: written tiles from 4 on belong to it.
pub const LANDMARK_SITE: u8 = 4;
/// The objectives of a map: the crossroads, the ruin, the villages, the landmark.
pub const OBJECTIVES: u8 = 4;

/// An objective: its kind and bonus; `site`, the site to reach; `first` and `count`, the written
/// tiles it is about (the tile to surround is `first`); `category`, the structure to close.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Objective {
    pub kind: u8,
    pub bonus: u32,
    pub site: u8,
    pub first: u8,
    pub count: u8,
    pub category: u8,
}

/// A week's map: its written tiles, its bag's needs (plan codes) and its season's objective.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct ExpeditionMap {
    pub season: u8,
    pub tiles: Span<BoardTile>,
    pub needs: Span<u8>,
    pub landmark: Objective,
}

// Plan codes (`types::plan`) and orientations (1 North to 4 West)
const CCCCCCCCC: u8 = 1;
const CCCCCFFFC: u8 = 2;
const FFFFFFCFF: u8 = 8;
const RFFFRFCFR: u8 = 9;
const STRAIGHT: u8 = 10;
const RFRFFFFFR: u8 = 13;
const SFRFRFFFR: u8 = 16;
const SFRFRFRFR: u8 = 17;
const WFFFFFFFF: u8 = 18;
const NORTH: u8 = 1;
const EAST: u8 = 2;
const WEST: u8 = 4;

/// The bonus of the season's landmark.
pub const LANDMARK_BONUS: u32 = 1_500;

/// A written tile at `(dx, dy)` from the camp.
fn at(plan: u8, orientation: u8, dx: i32, dy: i32) -> BoardTile {
    let x: i64 = CENTER.into() + dx.into();
    let y: i64 = CENTER.into() + dy.into();
    BoardTile { plan, orientation, x: x.try_into().unwrap(), y: y.try_into().unwrap() }
}

/// Objective `index` of every map but the landmark's (3): reach the old crossroads (+300),
/// surround the ruin (+600), link the two villages by one closed road (+900).
pub fn near(index: u8) -> Objective {
    match index {
        0 => Objective { kind: REACH, bonus: 300, site: 3, first: 3, count: 1, category: 0 },
        1 => Objective { kind: SURROUND, bonus: 600, site: 2, first: 2, count: 1, category: 0 },
        _ => Objective { kind: CLOSE, bonus: 900, site: 0, first: 0, count: 2, category: ROAD },
    }
}

/// Objective `index` (0 to 3) of `map`.
#[inline(always)]
pub fn objective(map: @ExpeditionMap, index: u8) -> Objective {
    if index == 3 {
        *map.landmark
    } else {
        near(index)
    }
}

/// The site of written tile `index`: the near sites one tile each, the landmark's from 4 on.
#[inline(always)]
pub fn site_of(index: u8) -> u8 {
    if index < LANDMARK_SITE {
        index
    } else {
        LANDMARK_SITE
    }
}

/// The season a week plays.
#[inline(always)]
pub fn season_of(week: u32) -> u8 {
    paved::schedule::clock::variant(week, SEASONS).try_into().unwrap()
}

/// The map of `season`: the near sites (the villages three cells to each side of the camp on its
/// road, the ruin south-west, the crossroads south-east), then the season's landmark, the
/// farthest. Winter, the ruined citadel (an open city of two tiles); spring, the old road (two
/// waystones and two straight remnants in a line of nine); summer, the great wonder; autumn, the
/// sacred wood (the grove between its gate and one remnant of its ring road).
pub fn map_of(season: u8) -> ExpeditionMap {
    let mut tiles: Array<BoardTile> = array![
        at(SFRFRFFFR, NORTH, -3, 0), at(SFRFRFFFR, NORTH, 3, 0), at(WFFFFFFFF, NORTH, -2, -3),
        at(SFRFRFRFR, NORTH, 3, -3),
    ];
    // [Info] The four straight roads that link the villages through the camp
    let mut needs: Array<u8> = array![STRAIGHT, STRAIGHT, STRAIGHT, STRAIGHT];
    let landmark = if season == WINTER {
        tiles.append(at(CCCCCCCCC, NORTH, 0, 6));
        tiles.append(at(CCCCCFFFC, NORTH, 0, 5));
        let mut count: u8 = 0;
        while count != 5 {
            needs.append(FFFFFFCFF);
            count += 1;
        }
        Objective {
            kind: CLOSE, bonus: LANDMARK_BONUS, site: 4, first: 4, count: 2, category: CITY,
        }
    } else if season == SPRING {
        tiles.append(at(SFRFRFFFR, EAST, -4, 6));
        tiles.append(at(STRAIGHT, NORTH, -1, 6));
        tiles.append(at(STRAIGHT, NORTH, 2, 6));
        tiles.append(at(SFRFRFFFR, WEST, 4, 6));
        needs.append(STRAIGHT);
        needs.append(STRAIGHT);
        needs.append(STRAIGHT);
        needs.append(RFFFRFCFR);
        needs.append(RFFFRFCFR);
        Objective {
            kind: CLOSE, bonus: LANDMARK_BONUS, site: 4, first: 4, count: 4, category: ROAD,
        }
    } else if season == SUMMER {
        tiles.append(at(WFFFFFFFF, NORTH, 0, 6));
        Objective {
            kind: SURROUND, bonus: LANDMARK_BONUS, site: 4, first: 4, count: 1, category: 0,
        }
    } else {
        tiles.append(at(STRAIGHT, NORTH, 0, 7));
        tiles.append(at(WFFFFFFFF, NORTH, 0, 6));
        tiles.append(at(STRAIGHT, NORTH, 0, 5));
        needs.append(STRAIGHT);
        needs.append(STRAIGHT);
        let mut count: u8 = 0;
        while count != 4 {
            needs.append(RFRFFFFFR);
            count += 1;
        }
        Objective {
            kind: CLOSE, bonus: LANDMARK_BONUS, site: 4, first: 4, count: 3, category: FOREST,
        }
    };
    ExpeditionMap { season, tiles: tiles.span(), needs: needs.span(), landmark }
}
