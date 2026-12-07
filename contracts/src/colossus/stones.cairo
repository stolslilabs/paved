//! The stones of a Colossus board (#1199, C7): a structure that closes sets each of its tiles not
//! yet a stone as one (game-core's `ColossusBoard.settle`).
//!
//! A board holds at most 256 cells, all in memory (`grid.cairo`), so a closing is found by a walk
//! over the cells and no structure state is kept: from an area of a tile, the walk follows the
//! moves of the area (the engine's oriented rows) to the area they land on, as the engine's
//! union-find joins them. A move that lands on a hole leaves the structure open (the walk stops
//! there); a move that lands on the wall or on a sealed hole is closed, as the client's
//! `Board.wall` reads it. A wonder is closed when its eight neighbours are tiles or wall; its
//! stones are its tile and the tiles around it.
//!
//! A structure that closes always holds the tile laid (or, after a seal, a tile beside the sealed
//! hole): a closed structure takes no tile, so its stones are set the move it closes, and a walk
//! from a closed structure finds no new stone.

use core::dict::{Felt252Dict, Felt252DictTrait};
use paved::colossus::grid::{Grid, GridTrait, HOLE, SEALED, STONE, is_tile, tile_of};
use paved::colossus::tables::TablesTrait;
use paved::structure::{oriented, tables};

const CODE: u8 = 0x7f;
const NONE: u32 = 0xffffffff;
/// The categories a closing counts: forest, road, city (a wonder apart).
const CITY: u8 = 3;

/// The walks of a transaction: each node visited (`cell x 16 + area`) with the walk that reached
/// it (1, 2, ...). A walk that reaches a node of an earlier walk is in the same structure, and
/// that walk stopped at a hole (a closed walk takes every node of its structure, and a walk never
/// starts on a node visited): the structure is open.
#[derive(Default, Destruct)]
pub struct Visited {
    nodes: Felt252Dict<u32>,
    walks: u32,
}

#[inline(always)]
fn node_key(cell: u32, area: u8) -> felt252 {
    (cell * 16 + area.into()).into()
}

/// The side (0 north to 3 west) of an engine direction (2, 4, 6 or 8).
#[inline(always)]
fn side_of(direction: u8) -> u8 {
    direction / 2 - 1
}

/// Sets `cell` a stone if it is a tile and not one yet; returns 1 if it did.
fn stone(ref grid: Grid, cell: u32) -> u32 {
    let code = grid.get(cell);
    if !is_tile(code) || code & STONE != 0 {
        return 0;
    }
    grid.set(cell, code | STONE);
    1
}

/// Walks the structure of `area` of the tile in `cell`; if it is closed, sets its tiles not yet
/// stones as stones. Returns the stones set. Areas of no counted category, and nodes walked before
/// in the transaction (`Visited`), set none.
pub fn settle_area(ref grid: Grid, ref visited: Visited, cell: u32, area: u8) -> u32 {
    let category = tables::row_category(grid.tables.area_row_of(grid.get(cell) & CODE, area));
    if category == 0 || category > CITY || visited.nodes.get(node_key(cell, area)) != 0 {
        return 0;
    }
    visited.walks += 1;
    let walk = visited.walks;
    visited.nodes.insert(node_key(cell, area), walk);
    let mut nodes: Array<(u32, u8)> = array![(cell, area)];
    let mut index: u32 = 0;
    let mut closed = true;
    while index < nodes.len() {
        let (at_cell, at_area) = *nodes.at(index);
        index += 1;
        let row = grid.tables.area_row_of(grid.get(at_cell) & CODE, at_area);
        let mut moves = tables::row_moves(row);
        let mut count = tables::row_move_count(row);
        while count > 0 {
            let (direction, spot, rest) = oriented::next_move(moves);
            moves = rest;
            count -= 1;
            if spot == 0 {
                continue;
            }
            let next = grid.toward(at_cell, side_of(direction));
            if next == NONE {
                continue;
            }
            let code = grid.get(next) & CODE;
            if code == HOLE {
                closed = false;
                break;
            }
            if code == SEALED {
                continue;
            }
            let landing = oriented::area_of(grid.tables.plan_row_of(code), spot);
            let key = node_key(next, landing);
            let seen = visited.nodes.get(key);
            if seen == 0 {
                visited.nodes.insert(key, walk);
                nodes.append((next, landing));
            } else if seen != walk {
                // [Info] An earlier walk of this structure stopped at a hole
                closed = false;
                break;
            }
        }
        if !closed {
            break;
        }
    }
    if !closed {
        return 0;
    }
    let mut set = 0;
    for (node_cell, _) in nodes {
        set += stone(ref grid, node_cell);
    }
    set
}

/// The areas of the tile in `cell` that close their structures: their stones. Returns the stones
/// set.
pub fn settle_tile(ref grid: Grid, ref visited: Visited, cell: u32) -> u32 {
    let (plan, _) = tile_of(grid.get(cell));
    let mut areas = oriented::record_areas(plan);
    let mut set = 0;
    while areas != 0 {
        let area: u8 = (areas & 0xf).try_into().unwrap();
        areas = areas / 0x10;
        set += settle_area(ref grid, ref visited, cell, area);
    }
    set
}

/// The areas of the tile in `cell` with a move toward `side` (a sealed hole there): their
/// structures' stones if they closed. Returns the stones set.
pub fn settle_toward(ref grid: Grid, ref visited: Visited, cell: u32, side: u8) -> u32 {
    let code = grid.get(cell) & CODE;
    let (plan, _) = tile_of(code);
    let mut areas = oriented::record_areas(plan);
    let mut set = 0;
    while areas != 0 {
        let area: u8 = (areas & 0xf).try_into().unwrap();
        areas = areas / 0x10;
        let row = grid.tables.area_row_of(code, area);
        let mut moves = tables::row_moves(row);
        let mut count = tables::row_move_count(row);
        let mut toward = false;
        while count > 0 {
            let (direction, spot, rest) = oriented::next_move(moves);
            moves = rest;
            count -= 1;
            if spot != 0 && side_of(direction) == side {
                toward = true;
                break;
            }
        }
        if toward {
            set += settle_area(ref grid, ref visited, cell, area);
        }
    }
    set
}

/// If the tile in `cell` holds a wonder whose eight neighbours are tiles or wall: its tile and the
/// tiles around it become stones. Returns the stones set.
pub fn settle_wonder(ref grid: Grid, cell: u32) -> u32 {
    let code = grid.get(cell);
    if !is_tile(code) {
        return 0;
    }
    let (plan, _) = tile_of(code);
    if oriented::wonder_area(plan) == 0 {
        return 0;
    }
    let mut direction: u8 = 1;
    while direction <= 8 {
        let next = grid.toward8(cell, direction);
        if next != NONE && grid.get(next) & CODE == HOLE {
            return 0;
        }
        direction += 1;
    }
    let mut set = stone(ref grid, cell);
    let mut direction: u8 = 1;
    while direction <= 8 {
        let next = grid.toward8(cell, direction);
        if next != NONE {
            set += stone(ref grid, next);
        }
        direction += 1;
    }
    set
}

/// The wonders in `cell` and around it that closed: their stones.
pub fn settle_wonders_around(ref grid: Grid, cell: u32) -> u32 {
    let mut set = settle_wonder(ref grid, cell);
    let mut direction: u8 = 1;
    while direction <= 8 {
        let next = grid.toward8(cell, direction);
        if next != NONE {
            set += settle_wonder(ref grid, next);
        }
        direction += 1;
    }
    set
}

/// The closings of a tile laid in `cell`: its areas' structures and the wonders around.
pub fn settle_laid(ref grid: Grid, ref visited: Visited, cell: u32) -> u32 {
    settle_tile(ref grid, ref visited, cell) + settle_wonders_around(ref grid, cell)
}

/// The closings of a hole sealed in `cell`: the structures of the side tiles that reached it, and
/// the wonders around.
pub fn settle_sealed(ref grid: Grid, ref visited: Visited, cell: u32) -> u32 {
    let mut set = 0;
    let mut side: u8 = 0;
    while side < 4 {
        let next = grid.toward(cell, side);
        if next != NONE && is_tile(grid.get(next)) {
            set += settle_toward(ref grid, ref visited, next, (side + 2) % 4);
        }
        side += 1;
    }
    set + settle_wonders_around(ref grid, cell)
}

/// Every closed structure of a board's tiles, and every closed wonder: what a board's start sets
/// as stones of nobody. Returns the stones set.
pub fn settle_all(ref grid: Grid, ref visited: Visited) -> u32 {
    let total = grid.size * grid.size;
    let mut set = 0;
    let mut cell: u32 = 0;
    while cell < total {
        if is_tile(grid.get(cell)) {
            set += settle_tile(ref grid, ref visited, cell);
            set += settle_wonder(ref grid, cell);
        }
        cell += 1;
    }
    set
}

/// A full board: every tile not yet a stone becomes one. Returns the stones set.
pub fn settle_full(ref grid: Grid) -> u32 {
    let total = grid.size * grid.size;
    let mut set = 0;
    let mut cell: u32 = 0;
    while cell < total {
        set += stone(ref grid, cell);
        cell += 1;
    }
    set
}

/// A hole sealed: a wall, a stone of nobody.
pub fn seal(ref grid: Grid, cell: u32) {
    grid.set(cell, SEALED | STONE);
}
