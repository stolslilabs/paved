//! A Colossus board in memory (#1199, C7): its cells, the placing rules and the two fair-play rules
//! (game-core's `ColossusBoard.refusal`), and the dead holes a seal takes (`ColossusBoard.dead`).
//!
//! A board is read once per transaction from its felts (31 cells of 8 bits each, 3 felts for a
//! district of 64 cells, 9 for the heart's 256) and written once, the felts it changed. A cell is
//! 0 for a hole, `SEALED` for a sealed hole, or a tile's code `4 (plan - 1) + orientation`, with
//! `STONE` once it is a stone of the Colossus (a sealed hole is one from its seal).
//!
//! Sides (north, east, south, west) as a hole sees them: `WALL` (the board's wall, a sealed hole:
//! any edge may face it), a category 1 to 3 (the facing tile's edge: forest, road, city), or
//! `OPEN` (another hole).

use core::dict::{Felt252Dict, Felt252DictTrait};
use paved::colossus::rules::errors;
use paved::colossus::tables::{Tables, TablesTrait, tables};

pub const HOLE: u8 = 0;
pub const SEALED: u8 = 0x7f;
pub const STONE: u8 = 0x80;
const CODE: u8 = 0x7f;
pub const WALL: u8 = 0;
pub const OPEN: u8 = 4;
/// The cells a felt holds: 16 in its low half, 15 in its high half (under 2^123).
pub const CELLS_PER_FELT: u32 = 31;
/// No tile taken as laid (`sides_of`).
const NONE: u32 = 0xffffffff;
/// The pair rule's reach: a hole's deadness reads the cells this many side steps from it.
const REACH: u32 = 3;

/// A board's cells in memory.
#[derive(Destruct)]
pub struct Grid {
    pub size: u32,
    cells: Felt252Dict<u8>,
    /// The oriented facts, taken once (`colossus::tables`).
    pub tables: Tables,
}

/// The four sides of a cell: north, east, south, west.
#[derive(Copy, Drop, Debug, PartialEq)]
pub struct Sides {
    pub n: u8,
    pub e: u8,
    pub s: u8,
    pub w: u8,
}

#[generate_trait]
pub impl SidesImpl of SidesTrait {
    #[inline(always)]
    fn at(self: Sides, side: u8) -> u8 {
        match side {
            0 => self.n,
            1 => self.e,
            2 => self.s,
            _ => self.w,
        }
    }

    #[inline(always)]
    fn with(self: Sides, side: u8, value: u8) -> Sides {
        match side {
            0 => Sides { n: value, ..self },
            1 => Sides { e: value, ..self },
            2 => Sides { s: value, ..self },
            _ => Sides { w: value, ..self },
        }
    }

    /// The sides that are another hole, and the last of them.
    #[inline(always)]
    fn open(self: Sides) -> (u8, u8) {
        let mut count = 0;
        let mut last = 0;
        if self.n == OPEN {
            count += 1;
        }
        if self.e == OPEN {
            count += 1;
            last = 1;
        }
        if self.s == OPEN {
            count += 1;
            last = 2;
        }
        if self.w == OPEN {
            count += 1;
            last = 3;
        }
        if count == 1 && self.n == OPEN {
            last = 0;
        }
        (count, last)
    }

    /// Whether a side is a tile's edge.
    #[inline(always)]
    fn any_tile(self: Sides) -> bool {
        is_edge(self.n) || is_edge(self.e) || is_edge(self.s) || is_edge(self.w)
    }

    /// Whether some card of the deck fits a hole closed on these sides (none open), in some turn.
    #[inline(always)]
    fn fits(self: Sides) -> bool {
        let key: u32 = ((self.n.into() * 4 + self.e.into()) * 4 + self.s.into()) * 4
            + self.w.into();
        (fits_chunk(key / 16) / bit16(key % 16)) & 1 == 1
    }
}

/// The closings that fit some card of the deck, by key `((n x 4 + e) x 4 + s) x 4 + w`, a side 0
/// for any edge (a wall) or a category: 256 bits, 16 from key `16 chunk`, low first. Of the 81
/// keys with four categories, 26 fit no card (`test_grid_fitting_table_is_the_decks`).
fn fits_chunk(chunk: u32) -> u32 {
    match chunk {
        0 => 0xffff,
        1 => 0xffff,
        2 => 0xffff,
        3 => 0xffff,
        4 => 0xffff,
        5 => 0xb7ff,
        6 => 0x5f7f,
        7 => 0xb5bf,
        8 => 0xffff,
        9 => 0x5f7f,
        10 => 0xffff,
        11 => 0xd75f,
        12 => 0xffff,
        13 => 0xb5bf,
        14 => 0x9f5f,
        _ => 0xfdbf,
    }
}

/// 2^k for k < 16.
fn bit16(k: u32) -> u32 {
    match k {
        0 => 0x1,
        1 => 0x2,
        2 => 0x4,
        3 => 0x8,
        4 => 0x10,
        5 => 0x20,
        6 => 0x40,
        7 => 0x80,
        8 => 0x100,
        9 => 0x200,
        10 => 0x400,
        11 => 0x800,
        12 => 0x1000,
        13 => 0x2000,
        14 => 0x4000,
        _ => 0x8000,
    }
}

#[inline(always)]
fn is_edge(side: u8) -> bool {
    side != WALL && side != OPEN
}

/// Bit `c` of a set of categories (c 0 to 3).
#[inline(always)]
fn bit(c: u8) -> u32 {
    match c {
        0 => 1,
        1 => 2,
        2 => 4,
        _ => 8,
    }
}

/// A tile's code: `4 (plan - 1) + orientation`.
#[inline(always)]
pub fn code_of(plan: u8, orientation: u8) -> u8 {
    (plan - 1) * 4 + orientation
}

/// The plan and the orientation of a cell's code (a tile's).
#[inline(always)]
pub fn tile_of(code: u8) -> (u8, u8) {
    let c = (code & CODE) - 1;
    (c / 4 + 1, c % 4 + 1)
}

/// Whether a cell's code is a tile's.
#[inline(always)]
pub fn is_tile(code: u8) -> bool {
    let c = code & CODE;
    c != HOLE && c != SEALED
}

/// The category of a tile's edge on `side` (0 north to 3 west), from its edge word.
#[inline(always)]
pub fn edge(edges: u8, side: u8) -> u8 {
    match side {
        0 => edges & 0x3,
        1 => (edges / 0x4) & 0x3,
        2 => (edges / 0x10) & 0x3,
        _ => edges / 0x40,
    }
}

#[generate_trait]
pub impl GridImpl of GridTrait {
    /// A board of `size` by `size` cells, all holes.
    fn new(size: u32) -> Grid {
        Grid { size, cells: Default::default(), tables: tables() }
    }

    /// A board from its felts.
    fn load(size: u32, felts: Span<felt252>) -> Grid {
        let mut grid = Self::new(size);
        let total = size * size;
        let mut cell: u32 = 0;
        for felt in felts {
            let word: u256 = (*felt).into();
            let mut low = word.low;
            let mut high = word.high;
            let mut i: u32 = 0;
            while i < CELLS_PER_FELT && cell < total {
                let byte = if i < 16 {
                    let b = low & 0xff;
                    low = low / 0x100;
                    b
                } else {
                    let b = high & 0xff;
                    high = high / 0x100;
                    b
                };
                if byte != 0 {
                    grid.cells.insert(cell.into(), byte.try_into().unwrap());
                }
                cell += 1;
                i += 1;
            }
        }
        grid
    }

    /// The felts of the board, `ceil(cells / 31)`.
    fn felts(ref self: Grid) -> Array<felt252> {
        let total = self.size * self.size;
        let mut felts = array![];
        let mut first: u32 = 0;
        while first < total {
            felts.append(self.felt(first / CELLS_PER_FELT));
            first += CELLS_PER_FELT;
        }
        felts
    }

    /// Felt `index` of the board.
    fn felt(ref self: Grid, index: u32) -> felt252 {
        let total = self.size * self.size;
        let first = index * CELLS_PER_FELT;
        let mut low: u128 = 0;
        let mut high: u128 = 0;
        let mut i: u32 = CELLS_PER_FELT;
        while i > 0 {
            i -= 1;
            let cell = first + i;
            let byte: u128 = if cell < total {
                self.cells.get(cell.into()).into()
            } else {
                0
            };
            if i < 16 {
                low = low * 0x100 + byte;
            } else {
                high = high * 0x100 + byte;
            }
        }
        u256 { low, high }.try_into().unwrap()
    }

    #[inline(always)]
    fn get(ref self: Grid, cell: u32) -> u8 {
        self.cells.get(cell.into())
    }

    #[inline(always)]
    fn set(ref self: Grid, cell: u32, code: u8) {
        self.cells.insert(cell.into(), code);
    }

    #[inline(always)]
    fn is_hole(ref self: Grid, cell: u32) -> bool {
        self.cells.get(cell.into()) == HOLE
    }

    /// The cell next to `cell` on `side` (0 north, y up; 1 east; 2 south; 3 west), `NONE` outside.
    #[inline(always)]
    fn toward(self: @Grid, cell: u32, side: u8) -> u32 {
        let size = *self.size;
        let x = cell % size;
        let y = cell / size;
        match side {
            0 => if y + 1 < size {
                cell + size
            } else {
                NONE
            },
            1 => if x + 1 < size {
                cell + 1
            } else {
                NONE
            },
            2 => if y > 0 {
                cell - size
            } else {
                NONE
            },
            _ => if x > 0 {
                cell - 1
            } else {
                NONE
            },
        }
    }

    /// The cell next to `cell` in engine direction `direction` (1 north-west, clockwise to 8 west),
    /// `NONE` outside.
    fn toward8(self: @Grid, cell: u32, direction: u8) -> u32 {
        match direction {
            1 => {
                let n = self.toward(cell, 0);
                if n == NONE {
                    NONE
                } else {
                    self.toward(n, 3)
                }
            },
            2 => self.toward(cell, 0),
            3 => {
                let n = self.toward(cell, 0);
                if n == NONE {
                    NONE
                } else {
                    self.toward(n, 1)
                }
            },
            4 => self.toward(cell, 1),
            5 => {
                let s = self.toward(cell, 2);
                if s == NONE {
                    NONE
                } else {
                    self.toward(s, 1)
                }
            },
            6 => self.toward(cell, 2),
            7 => {
                let s = self.toward(cell, 2);
                if s == NONE {
                    NONE
                } else {
                    self.toward(s, 3)
                }
            },
            _ => self.toward(cell, 3),
        }
    }

    /// A side of `cell`: the tile at `tile_cell` (edge word `tile_edges`) taken as laid.
    #[inline(always)]
    fn side_of(ref self: Grid, cell: u32, side: u8, tile_cell: u32, tile_edges: u8) -> u8 {
        let next = self.toward(cell, side);
        if next == NONE {
            return WALL;
        }
        let facing = (side + 2) % 4;
        if next == tile_cell {
            return edge(tile_edges, facing);
        }
        let code = self.get(next) & CODE;
        if code == HOLE {
            return OPEN;
        }
        if code == SEALED {
            return WALL;
        }
        edge(self.tables.edges_of(code), facing)
    }

    /// The four sides of `cell`, the tile at `tile_cell` taken as laid (`NONE`: no tile).
    fn sides_with(ref self: Grid, cell: u32, tile_cell: u32, tile_edges: u8) -> Sides {
        Sides {
            n: self.side_of(cell, 0, tile_cell, tile_edges),
            e: self.side_of(cell, 1, tile_cell, tile_edges),
            s: self.side_of(cell, 2, tile_cell, tile_edges),
            w: self.side_of(cell, 3, tile_cell, tile_edges),
        }
    }

    #[inline(always)]
    fn sides_of(ref self: Grid, cell: u32) -> Sides {
        self.sides_with(cell, NONE, 0)
    }

    /// Why laying `plan` with `orientation` in `cell` is refused (0: it is not): a hole, a side
    /// neighbour, the same edge on every side, then the enclosure rule and the pair rule, side by
    /// side (game-core's `ColossusBoard.refusal`).
    fn refusal(ref self: Grid, plan: u8, orientation: u8, cell: u32) -> felt252 {
        if !self.is_hole(cell) {
            return errors::NOT_A_HOLE;
        }
        let sides = self.sides_of(cell);
        self.refusal_known(plan, orientation, cell, sides)
    }

    /// `refusal` of a hole whose sides are `sides`.
    fn refusal_known(
        ref self: Grid, plan: u8, orientation: u8, cell: u32, sides: Sides,
    ) -> felt252 {
        if !sides.any_tile() {
            return errors::NO_NEIGHBORS;
        }
        let edges = self.tables.edges_of(code_of(plan, orientation));
        let mut side: u8 = 0;
        let mut fits = true;
        while side < 4 {
            let s = sides.at(side);
            if is_edge(s) && edge(edges, side) != s {
                fits = false;
                break;
            }
            side += 1;
        }
        if !fits {
            return errors::CANNOT_PLACE;
        }
        // [Check] The holes around: none left that no card fits, no two facing ones that no pair
        // of cards fills
        let mut side: u8 = 0;
        let mut refused: felt252 = 0;
        while side < 4 {
            if sides.at(side) != OPEN {
                side += 1;
                continue;
            }
            let hole_cell = self.toward(cell, side);
            let hole = self.sides_with(hole_cell, cell, edges);
            let (open, last) = hole.open();
            if open == 0 && !hole.fits() {
                refused = errors::DEAD_HOLE;
                break;
            }
            if open != 1 {
                side += 1;
                continue;
            }
            let pair_cell = self.toward(hole_cell, last);
            let pair = self.sides_with(pair_cell, cell, edges);
            let (pair_open, _) = pair.open();
            if pair_open != 1 {
                side += 1;
                continue;
            }
            let back = (last + 2) % 4;
            let mut category: u8 = 1;
            let mut filled = false;
            while category <= 3 {
                if hole.with(last, category).fits() && pair.with(back, category).fits() {
                    filled = true;
                    break;
                }
                category += 1;
            }
            if !filled {
                refused = errors::DEAD_PAIR;
                break;
            }
            side += 1;
        }
        refused
    }

    /// Whether a hole can never take a tile: no tile beside it and no hole either, or a tile
    /// beside it and no card of the deck legal there (game-core's `ColossusBoard.dead`).
    ///
    /// The same answer as `refusal_known` asked for every plan in every turn, in fewer reads: the
    /// fair-play check of an open side depends on a card only through the category it shows that
    /// side, so each open side is checked once per category (12 checks at most), and the cards are
    /// then asked of the fitting table (`test_grid_dead_is_every_refusal`).
    fn dead(ref self: Grid, cell: u32) -> bool {
        let sides = self.sides_of(cell);
        if !sides.any_tile() {
            let (open, _) = sides.open();
            return open == 0;
        }
        // [Compute] Each side's values: a tile's edge, the wall any (0), a hole the categories its
        // fair-play rules let face it (any when all three do)
        let mut options: Array<Span<u8>> = array![];
        let mut side: u8 = 0;
        while side < 4 {
            let s = sides.at(side);
            let values: Span<u8> = if s == OPEN {
                let bits = self.open_side(cell, side);
                if bits == 0 {
                    return true;
                }
                if bits == 0xe {
                    array![WALL].span()
                } else {
                    let mut values = array![];
                    let mut category: u8 = 1;
                    while category <= 3 {
                        if bits & bit(category) != 0 {
                            values.append(category);
                        }
                        category += 1;
                    }
                    values.span()
                }
            } else {
                array![s].span()
            };
            options.append(values);
            side += 1;
        }
        // [Compute] A card of the deck that fits some choice of them
        for n in *options.at(0) {
            for e in *options.at(1) {
                for s in *options.at(2) {
                    for w in *options.at(3) {
                        if (Sides { n: *n, e: *e, s: *s, w: *w }).fits() {
                            return false;
                        }
                    }
                }
            }
        }
        true
    }

    /// The categories (bit `c`) a tile laid in `cell` may show the hole on its `side` under the
    /// two fair-play rules (`refusal_known`'s checks of that side).
    fn open_side(ref self: Grid, cell: u32, side: u8) -> u32 {
        let hole_cell = self.toward(cell, side);
        let facing = (side + 2) % 4;
        let hole = self.sides_with(hole_cell, cell, 0);
        let (open, last) = hole.open();
        // [Compute] The pair: the hole's one other hole, when it has one other hole only
        let mut pair = Sides { n: WALL, e: WALL, s: WALL, w: WALL };
        let mut paired = false;
        if open == 1 {
            let pair_cell = self.toward(hole_cell, last);
            pair = self.sides_of(pair_cell);
            let (pair_open, _) = pair.open();
            paired = pair_open == 1;
        }
        let back = (last + 2) % 4;
        let mut bits: u32 = 0;
        let mut category: u8 = 1;
        while category <= 3 {
            let with = hole.with(facing, category);
            let ok = if open == 1 {
                // [Check] The hole closed on every side but its pair's: no dead hole now
                if !paired {
                    true
                } else {
                    let mut filled = false;
                    let mut c: u8 = 1;
                    while c <= 3 {
                        if with.with(last, c).fits() && pair.with(back, c).fits() {
                            filled = true;
                            break;
                        }
                        c += 1;
                    }
                    filled
                }
            } else if open == 0 {
                with.fits()
            } else {
                true
            };
            if ok {
                bits += bit(category);
            }
            category += 1;
        }
        bits
    }

    /// The dead holes within 3 side steps (the pair rule's reach) of one of `cells`, in cell
    /// order. A hole's deadness reads only the cells within 3 steps of it (its sides, its
    /// neighbour holes' sides, their pair's sides), and a board has no dead hole after a move (its
    /// start has none: each hole's drawn tile passes both rules), so after a tile or a seal these
    /// are all the dead holes of the board: the client's search of the whole board after a seal
    /// finds the same (`ColossusBoard.place`).
    fn dead_near(ref self: Grid, cells: Span<u32>) -> Array<u32> {
        let size = self.size;
        let mut x0 = size;
        let mut x1 = 0;
        let mut y0 = size;
        let mut y1 = 0;
        for cell in cells {
            let x = *cell % size;
            let y = *cell / size;
            x0 = core::cmp::min(x0, x);
            x1 = core::cmp::max(x1, x);
            y0 = core::cmp::min(y0, y);
            y1 = core::cmp::max(y1, y);
        }
        x0 = if x0 > REACH {
            x0 - REACH
        } else {
            0
        };
        y0 = if y0 > REACH {
            y0 - REACH
        } else {
            0
        };
        x1 = core::cmp::min(x1 + REACH, size - 1);
        y1 = core::cmp::min(y1 + REACH, size - 1);
        let mut found = array![];
        let mut y = y0;
        while y <= y1 {
            let mut x = x0;
            while x <= x1 {
                let at = y * size + x;
                if self.is_hole(at) && near(cells, size, x, y) && self.dead(at) {
                    found.append(at);
                }
                x += 1;
            }
            y += 1;
        }
        found
    }
}

/// Whether `(x, y)` is within `REACH` side steps of one of `cells`.
fn near(cells: Span<u32>, size: u32, x: u32, y: u32) -> bool {
    for cell in cells {
        let cx = *cell % size;
        let cy = *cell / size;
        let dx = if cx > x {
            cx - x
        } else {
            x - cx
        };
        let dy = if cy > y {
            cy - y
        } else {
            y - cy
        };
        if dx + dy <= REACH {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use paved::colossus::draw::draw_board;
    use paved::structure::{oriented, tables};
    use super::{GridImpl, GridTrait, OPEN, SEALED, Sides, SidesTrait, WALL, code_of, edge, tile_of};

    /// The fitting table is the deck's: a key fits iff some plan in some turn has the edge of
    /// every side that is not a wall.
    #[test]
    fn test_grid_fitting_table_is_the_decks() {
        let mut dead = 0;
        let mut key: u32 = 0;
        while key < 256 {
            let n: u8 = ((key / 64) % 4).try_into().unwrap();
            let e: u8 = ((key / 16) % 4).try_into().unwrap();
            let s: u8 = ((key / 4) % 4).try_into().unwrap();
            let w: u8 = (key % 4).try_into().unwrap();
            let sides = Sides { n, e, s, w };
            let mut found = false;
            let mut plan: u8 = 1;
            while plan <= tables::PLAN_COUNT && !found {
                let mut orientation: u8 = 1;
                while orientation <= 4 && !found {
                    let edges = oriented::edges(plan, orientation);
                    let mut side: u8 = 0;
                    let mut ok = true;
                    while side < 4 {
                        let v = sides.at(side);
                        if v != WALL && edge(edges, side) != v {
                            ok = false;
                        }
                        side += 1;
                    }
                    found = ok;
                    orientation += 1;
                }
                plan += 1;
            }
            assert_eq!(sides.fits(), found);
            if n != 0 && e != 0 && s != 0 && w != 0 && !found {
                dead += 1;
            }
            key += 1;
        }
        assert_eq!(dead, 26);
    }

    #[test]
    fn test_grid_felts_round_trip() {
        let mut grid = GridImpl::new(16);
        grid.set(0, code_of(19, 4));
        grid.set(15, 0x80 + code_of(1, 1));
        grid.set(16, SEALED + 0x80);
        grid.set(255, code_of(10, 2));
        let felts = grid.felts();
        assert_eq!(felts.len(), 9);
        let mut back = GridImpl::load(16, felts.span());
        assert_eq!(back.get(0), code_of(19, 4));
        assert_eq!(back.get(15), 0x80 + code_of(1, 1));
        assert_eq!(back.get(16), 0xff);
        assert_eq!(back.get(255), code_of(10, 2));
        assert_eq!(back.get(100), 0);
        assert_eq!(tile_of(code_of(19, 4)), (19, 4));
        assert_eq!(tile_of(0x80 + code_of(3, 1)), (3, 1));
    }

    #[test]
    fn test_grid_sides() {
        let mut grid = GridImpl::new(8);
        // A tile at (1, 0): its west edge faces cell (0, 0)
        grid.set(1, code_of(1, 1));
        let sides = grid.sides_of(0);
        assert_eq!(sides, Sides { n: OPEN, e: 3, s: WALL, w: WALL });
        assert_eq!(sides.open(), (1, 0));
    }

    /// `dead` answers as `refusal_known` asked for every plan in every turn, on districts drawn
    /// and then thinned (a pseudo-random third, then two thirds, of their tiles taken out).
    #[test]
    fn test_grid_dead_is_every_refusal() {
        dead_is_every_refusal(0);
        dead_is_every_refusal(1);
    }

    #[test]
    fn test_grid_dead_is_every_refusal_again() {
        dead_is_every_refusal(2);
        dead_is_every_refusal(3);
    }

    fn dead_is_every_refusal(round: u32) {
        let size: u32 = 8;
        let mut grid = draw_board(0x5eed + round.into(), round, size, size * size * 36 / 64, 0);
        let mut cell: u32 = 0;
        while cell < size * size {
            if (cell * 7 + round * 13) % 3 <= round % 2 {
                grid.set(cell, 0);
            }
            cell += 1;
        }
        let mut cell: u32 = 0;
        while cell < size * size {
            if grid.is_hole(cell) {
                let sides = grid.sides_of(cell);
                let mut brute = true;
                if !sides.any_tile() {
                    let (open, _) = sides.open();
                    brute = open == 0;
                } else {
                    let mut plan: u8 = 1;
                    while plan <= tables::PLAN_COUNT && brute {
                        let mut orientation: u8 = 1;
                        while orientation <= 4 && brute {
                            if grid.refusal_known(plan, orientation, cell, sides) == 0 {
                                brute = false;
                            }
                            orientation += 1;
                        }
                        plan += 1;
                    }
                }
                assert_eq!(grid.dead(cell), brute);
            }
            cell += 1;
        }
    }
}
