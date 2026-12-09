//! A village's layout (#1189, B5; `docs/architecture/village-v2.md`, sections 6 and 7), as
//! game-core's `rules/free-village.ts`: a connected set of tiles of the inventory round the Town
//! Hall, at most `slots` tiles with the Town Hall counted as one, every facing edge matching. Pure:
//! no storage. The edges are the engine's (`paved::engine::replay`, the board `board` gives): a
//! layout that passes `refusal` is laid in its order by the engine, which refuses a tile that does
//! not fit (`'Tile: cannot place'`) and gives the score.
//!
//! The canonical order (game-core's `buildOrder`): a breadth-first walk from the Town Hall's four
//! cells, in their id order, the neighbours of each cell taken north, east, south, west. The client
//! sends the tiles in that order and `refusal` checks it, in one pass over the list (`walk`).

use core::dict::{Felt252Dict, Felt252DictTrait};
use paved::constants::CENTER;
use paved::engine::{Board, BoardTile, ReplayMove};
use paved::estate::inventory::{PAGES, copies, has_all, locate};
use super::packing::{LayoutTile, ORIGIN};

/// The refusals, in game-core's order (`LayoutRefusal`), then the contract's own.
pub const NONE: u8 = 0;
pub const TOO_MANY_TILES: u8 = 1;
pub const INVALID_PLAN: u8 = 2;
pub const INVALID_ORIENTATION: u8 = 3;
pub const TOWN_HALL_CELL: u8 = 4;
pub const DUPLICATE_CELL: u8 = 5;
pub const NOT_HELD: u8 = 6;
pub const NOT_CONNECTED: u8 = 7;
/// A tile that does not fit its neighbours: the engine's, never `refusal`'s.
pub const CANNOT_PLACE: u8 = 8;
/// The tiles not in the canonical order: the contract's only (game-core takes any order).
pub const OUT_OF_ORDER: u8 = 9;

/// The cells a key moves by to its east and north neighbours (`cell_key`).
const EAST: felt252 = 0x100;
const NORTH: felt252 = 1;
/// The Town Hall's cells in the walk's queue, before the tiles.
const HALL_CELLS: u32 = 4;

/// The Town Hall's four cells (game-core's `TOWN_HALL_TILES`, `engine/town-hall.ts`), in their id
/// order: south-west, south-east, north-west, north-east. Each is a plan of the base deck whose
/// inner edges match the others': the engine lays them as any tile, nothing in the structure state
/// marks them.
pub fn town_hall() -> Span<LayoutTile> {
    array![
        LayoutTile { plan: 6, orientation: 4, x: ORIGIN, y: ORIGIN },
        LayoutTile { plan: 10, orientation: 2, x: ORIGIN + 1, y: ORIGIN },
        LayoutTile { plan: 10, orientation: 1, x: ORIGIN, y: ORIGIN + 1 },
        LayoutTile { plan: 16, orientation: 4, x: ORIGIN + 1, y: ORIGIN + 1 },
    ]
        .span()
}

/// Whether a cell (biased) is one of the Town Hall's.
pub fn is_town_hall_cell(x: u8, y: u8) -> bool {
    (x == ORIGIN || x == ORIGIN + 1) && (y == ORIGIN || y == ORIGIN + 1)
}

/// A cell's key: `x x 256 + y`, a felt, so a neighbour of a cell at 0 has a key of its own (never
/// a cell's: y is below 128).
fn cell_key(x: u8, y: u8) -> felt252 {
    let x: felt252 = x.into();
    x * EAST + y.into()
}

/// Why `tiles` are refused against `slots` (the Town Hall counted as one) and `inventory` (its
/// pages, `paved::estate::inventory`), or `NONE`: game-core's `layoutRefusal` without the edges
/// (the engine's), and `OUT_OF_ORDER` for tiles not in the canonical order. One pass checks each
/// tile (its plan, orientation, cell) and counts the plans; the counts are compared with the
/// inventory page by page; then `walk`.
pub fn refusal(tiles: Span<LayoutTile>, slots: u8, inventory: Span<felt252>) -> u8 {
    if tiles.len() + 1 > slots.into() {
        return TOO_MANY_TILES;
    }
    // [Check] Each tile, in the list's order; its cell keyed to its index + 1, its plan counted
    let mut cells: Felt252Dict<u32> = Default::default();
    let mut asked: Felt252Dict<felt252> = Default::default();
    let mut index: u32 = 0;
    for tile in tiles {
        let tile = *tile;
        let (page, field) = match locate(tile.plan) {
            Option::Some(at) => at,
            Option::None => { return INVALID_PLAN; },
        };
        if tile.orientation < 1 || tile.orientation > 4 {
            return INVALID_ORIENTATION;
        }
        if is_town_hall_cell(tile.x, tile.y) {
            return TOWN_HALL_CELL;
        }
        let key = cell_key(tile.x, tile.y);
        if cells.get(key) != 0 {
            return DUPLICATE_CELL;
        }
        index += 1;
        cells.insert(key, index);
        let page: felt252 = page.into();
        // At most 26 tiles: a field never passes its 12 bits, so a plain sum
        asked.insert(page, asked.get(page) + copies(1, field));
    }
    // [Check] The counts against the inventory, page by page (a missing page holds nothing)
    let mut page: u32 = 0;
    while page != PAGES.into() {
        let held = if page < inventory.len() {
            *inventory.at(page)
        } else {
            0
        };
        if !has_all(held, asked.get(page.into())) {
            return NOT_HELD;
        }
        page += 1;
    }
    walk(tiles, ref cells)
}

/// The canonical order checked, not computed (`village-v2.md`, section 7). The queue of the walk is
/// the Town Hall's four cells then the list itself: the tiles reached so far are always the
/// list's first `reached`, in its order. Each cell taken from the queue looks at its four
/// neighbours: a tile not reached yet must be the list's next, else the list is not the walk's
/// order (`OUT_OF_ORDER`). The walk ends when the queue does; a tile it never reached is not
/// connected. Each cell is taken once and looks four times: linear in the tiles.
fn walk(tiles: Span<LayoutTile>, ref cells: Felt252Dict<u32>) -> u8 {
    let hall = town_hall();
    let mut reached: u32 = 0;
    let mut head: u32 = 0;
    while head < HALL_CELLS + reached {
        let at = if head < HALL_CELLS {
            *hall.at(head)
        } else {
            *tiles.at(head - HALL_CELLS)
        };
        let key = cell_key(at.x, at.y);
        for side in array![key + NORTH, key + EAST, key - NORTH, key - EAST].span() {
            // The tile's index + 1 (0: no tile); reached when its index is below `reached`
            let found = cells.get(*side);
            if found == 0 || found <= reached {
                continue;
            }
            if found != reached + 1 {
                return OUT_OF_ORDER;
            }
            reached += 1;
        }
        head += 1;
    }
    if reached != tiles.len() {
        return NOT_CONNECTED;
    }
    NONE
}

/// A biased coordinate in the game's: the Town Hall's south-west cell at (`CENTER`, `CENTER`).
pub fn absolute(at: u8) -> u32 {
    CENTER - ORIGIN.into() + at.into()
}

fn board_tile(tile: LayoutTile) -> BoardTile {
    BoardTile {
        plan: tile.plan, orientation: tile.orientation, x: absolute(tile.x), y: absolute(tile.y),
    }
}

/// The Town Hall on a board: its south-west cell the board's starter (tile 1), the three others
/// its placed tiles (from `PLACED_ID`), at `CENTER`, `CENTER` and round it.
pub fn town_hall_board() -> (BoardTile, Span<BoardTile>) {
    let mut hall = town_hall();
    let starter = board_tile(*hall.pop_front().unwrap());
    let mut placed: Array<BoardTile> = array![];
    for tile in hall {
        placed.append(board_tile(*tile));
    }
    (starter, placed.span())
}

/// The board a layout is laid on (game-core's `starterBoard`): a new game of `player_id`, the Town
/// Hall alone, not kept. Each tile is checked by `refusal` first (its orientation, a free cell next
/// to a laid one), so the engine checks only that it fits.
pub fn board(player_id: felt252, tiles: u32) -> Board {
    let (starter, placed) = town_hall_board();
    Board {
        game_id: 0,
        player_id,
        tile_limit: (tiles + 1).try_into().unwrap(),
        starter,
        placed,
        checked: false,
        fits: true,
        kept: false,
    }
}

/// The tiles as the engine's moves, in their order (the canonical one, once `refusal` passed).
pub fn moves(tiles: Span<LayoutTile>) -> Array<ReplayMove> {
    let mut moves: Array<ReplayMove> = array![];
    for tile in tiles {
        let tile = *tile;
        moves
            .append(
                ReplayMove {
                    plan: tile.plan,
                    discard: false,
                    orientation: tile.orientation,
                    x: absolute(tile.x),
                    y: absolute(tile.y),
                },
            );
    }
    moves
}

/// The error a refusal reverts with (`super::errors`; `CANNOT_PLACE` is the engine's).
pub fn error_of(refusal: u8) -> felt252 {
    match refusal {
        0 => 0,
        1 => super::errors::TOO_MANY_TILES,
        2 => super::errors::INVALID_PLAN,
        3 => super::errors::INVALID_ORIENTATION,
        4 => super::errors::TOWN_HALL_CELL,
        5 => super::errors::DUPLICATE_CELL,
        6 => super::errors::NOT_HELD,
        7 => super::errors::NOT_CONNECTED,
        8 => paved::models::tile::errors::TILE_CANNOT_PLACE,
        _ => super::errors::OUT_OF_ORDER,
    }
}
