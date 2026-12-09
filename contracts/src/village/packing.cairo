//! A village's layout packed (#1189, B5; `docs/architecture/village-v2.md`, section 6): the tiles
//! as the client sends them to `save_layout` and as `Village` stores them, and the head of a saved
//! layout.
//!
//! A tile is 25 bits: its plan code [0, 8), its orientation code [8, 11) (1 North to 4 West, as
//! sent: a code outside them is the layout's refusal, not the packing's), its cell relative to the
//! Town Hall's south-west cell, x east [11, 18) and y north [18, 25), each biased by `ORIGIN`
//! (the cell (-64, -64) is (0, 0)). A felt holds nine tiles, in its two `u128` halves
//! (`helpers::packing::halves`): five in the low half (125 bits), four in the high one (100 bits;
//! a felt's high half holds 123 bits at most, so not five). Tile `t` of a layout is in felt
//! `t / 9`, at bit `25 x (t % 9)` of the low half for `t % 9` below 5, else at bit
//! `25 x (t % 9 - 5)` of the high half. A layout of `n` tiles is `ceil(n / 9)` felts, every felt
//! full but the last; every bit that holds no tile is 0, so one layout has one packing. A tile is
//! never 0 (its plan would be 0), so the tiles of a half end at its first zero field.

use paved::helpers::packing::{TWO_POW_16, TWO_POW_8, halves, word};
use super::errors;

/// The bits of a tile, and its fields' units and masks.
pub const TILE_BITS: u32 = 25;
pub const TILE_UNIT: u128 = 0x2000000;
pub const TILE_MASK: u128 = 0x1ffffff;
const ORIENTATION_UNIT: u128 = 0x100;
const X_UNIT: u128 = 0x800;
const Y_UNIT: u128 = 0x40000;
const MASK_3: u128 = 0x7;
const MASK_7: u128 = 0x7f;
/// The tiles of the low half, of the high half, and of a felt.
pub const PER_LOW: u32 = 5;
pub const PER_HIGH: u32 = 4;
pub const PER_FELT: u32 = 9;
/// The bias of a coordinate: the Town Hall's south-west cell is at (`ORIGIN`, `ORIGIN`).
pub const ORIGIN: u8 = 64;
/// The most felts a layout may be sent in: 3 hold 27 tiles, more than the 26 of the largest Town
/// Hall (27 slots, itself one); a fourth felt means at least 28 tiles, too many for any slots.
pub const MAX_FELTS: u32 = 3;

/// A tile of a layout, the Town Hall left out: plan and orientation codes, its cell biased by
/// `ORIGIN` (the Town Hall's south-west cell is (`ORIGIN`, `ORIGIN`)).
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct LayoutTile {
    pub plan: u8,
    pub orientation: u8,
    pub x: u8,
    pub y: u8,
}

/// A tile's 25 bits.
pub fn tile_bits(tile: LayoutTile) -> u128 {
    tile.plan.into()
        + tile.orientation.into() * ORIENTATION_UNIT
        + tile.x.into() * X_UNIT
        + tile.y.into() * Y_UNIT
}

/// The tile of 25 bits.
pub fn tile_of(bits: u128) -> LayoutTile {
    LayoutTile {
        plan: (bits & 0xff).try_into().unwrap(),
        orientation: ((bits / ORIENTATION_UNIT) & MASK_3).try_into().unwrap(),
        x: ((bits / X_UNIT) & MASK_7).try_into().unwrap(),
        y: ((bits / Y_UNIT) & MASK_7).try_into().unwrap(),
    }
}

/// The tiles packed, nine a felt (`decode`'s inverse). A field wider than its bits is cut: the
/// caller packs codes and biased cells.
pub fn encode(tiles: Span<LayoutTile>) -> Array<felt252> {
    let mut felts: Array<felt252> = array![];
    let mut halves_of: (u128, u128) = (0, 0);
    let mut unit: u128 = 1;
    let mut index: u32 = 0;
    for tile in tiles {
        let bits = tile_bits(*tile) & TILE_MASK;
        let (low, high) = halves_of;
        let at = index % PER_FELT;
        halves_of =
            if at < PER_LOW {
                (low + bits * unit, high)
            } else {
                (low, high + bits * unit)
            };
        index += 1;
        unit = if at == PER_LOW - 1 || at == PER_FELT - 1 {
            1
        } else {
            unit * TILE_UNIT
        };
        if index % PER_FELT == 0 || index == tiles.len() {
            let (low, high) = halves_of;
            felts.append(word(low, high));
            halves_of = (0, 0);
        }
    }
    felts
}

/// The tiles of the felts `encode` gives, at most `MAX_FELTS` (`'Village: too many tiles'`
/// above), in one pass. A packing that is not `encode`'s (a tile after a zero field, a felt not
/// full before the last, a last felt with no tile, a bit above the tiles) is refused
/// (`'Village: bad packing'`).
pub fn decode(felts: Span<felt252>) -> Array<LayoutTile> {
    assert(felts.len() <= MAX_FELTS, errors::TOO_MANY_TILES);
    let mut tiles: Array<LayoutTile> = array![];
    let mut left = felts.len();
    for felt in felts {
        left -= 1;
        let (low, high) = halves(*felt);
        let in_low = take(ref tiles, low, PER_LOW);
        let in_high = take(ref tiles, high, PER_HIGH);
        // Full before the last; the high half used only once the low is full; something in each
        assert(in_low + in_high != 0, errors::BAD_PACKING);
        assert(in_high == 0 || in_low == PER_LOW, errors::BAD_PACKING);
        assert(left == 0 || in_low + in_high == PER_FELT, errors::BAD_PACKING);
    }
    tiles
}

/// Appends the tiles of a half to `tiles`, up to its first zero field and `most` tiles; every bit
/// above them is 0 (`'Village: bad packing'`). Returns how many.
fn take(ref tiles: Array<LayoutTile>, mut half: u128, most: u32) -> u32 {
    let mut count: u32 = 0;
    while half != 0 && count != most {
        let bits = half & TILE_MASK;
        assert(bits != 0, errors::BAD_PACKING);
        tiles.append(tile_of(bits));
        half /= TILE_UNIT;
        count += 1;
    }
    // The bits above a full half's tiles are no tile's
    assert(half == 0, errors::BAD_PACKING);
    count
}

/// A saved layout's head (`LayoutComponent::heads`): its tiles [0, 8), the Town Hall's slots when
/// it was saved [8, 16), its score [16, 48). 0: no layout saved (a founded village has 9 slots or
/// more).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct LayoutHead {
    pub tiles: u8,
    pub slots: u8,
    pub score: u32,
}

pub fn pack_head(head: LayoutHead) -> felt252 {
    let value: u128 = head.tiles.into()
        + head.slots.into() * TWO_POW_8
        + head.score.into() * TWO_POW_16;
    value.into()
}

pub fn unpack_head(value: felt252) -> LayoutHead {
    let (low, _) = halves(value);
    LayoutHead {
        tiles: (low & 0xff).try_into().unwrap(),
        slots: ((low / TWO_POW_8) & 0xff).try_into().unwrap(),
        score: ((low / TWO_POW_16) & 0xffffffff).try_into().unwrap(),
    }
}
