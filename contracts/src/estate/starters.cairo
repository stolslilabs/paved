//! The starter layouts (#1186, B2), as game-core's `rules/starters.ts`: a new village gets the
//! layout its address picks, `Poseidon('STARTER', player) % 64` (open point 1 of #1186: from the
//! address, no VRF call), and its 8 tiles in the inventory. The plans of each layout are a constant
//! table (`starter_plans`), from game-core's `STARTER_LAYOUTS` (`contracts/fixtures/estate.json`
//! checks both). The layout itself (its cells and orientations) is `Village`'s (#1189, B5).

use core::poseidon::poseidon_hash_span;
use paved::helpers::packing::halves;

/// The starter layouts, and the tiles of each (the Town Hall left out).
pub const STARTER_LAYOUTS: u8 = 64;
pub const STARTER_TILES: u8 = 8;
/// `'STARTER'`, the domain of the draw.
pub const STARTER: felt252 = 'STARTER';

/// The starter layout of `player`: `Poseidon('STARTER', player) % 64`.
pub fn starter_index(player: felt252) -> u8 {
    let (low, _) = halves(poseidon_hash_span([STARTER, player].span()));
    // 64 divides 2^128: the low half's 6 low bits are the hash's.
    (low & 0x3f).try_into().unwrap()
}

/// The 8 plan codes of the starter layout `index`, one byte each, in game-core's order, low byte
/// first.
pub fn starter_plans(index: u8) -> u64 {
    match index {
        0 => 0x120d0d0a0e0b050b,
        1 => 0x80d0a0e0b10030f,
        2 => 0xa0a0d02040b0403,
        3 => 0xa0a0a020202090b,
        4 => 0x120a08020e0b0904,
        5 => 0xa0207080c040303,
        6 => 0xd08070708080c03,
        7 => 0xa0d080702090403,
        8 => 0x12120a0d020b0f0f,
        9 => 0xa0d0d070e020c0b,
        10 => 0x120a0a0a0d0d050e,
        11 => 0x12120d070e05050b,
        12 => 0xa0a0d0707100c0e,
        13 => 0xd020c070e040f04,
        14 => 0xa0d0d0708030303,
        15 => 0xa120d0208070f0c,
        16 => 0xd0d0a0208021003,
        17 => 0xa0b0e090e10030f,
        18 => 0x120a0d020c10090c,
        19 => 0x80d0d0808070f0b,
        20 => 0x120a0d080c040503,
        21 => 0xd0d07070b0e1010,
        22 => 0x12120d0d0a040f05,
        23 => 0xa0d02080b080404,
        24 => 0xd070a070e090b03,
        25 => 0x120a0d0809040f04,
        26 => 0xa0d0d080b100503,
        27 => 0xa0d0d070b090510,
        28 => 0xa0d0d0a0208070b,
        29 => 0x120a0d02080e090c,
        30 => 0x120a0d0a0e0b0905,
        31 => 0xa0d090b050b030f,
        32 => 0x12070e040b030f0f,
        33 => 0x12080d0d0d0d0f0b,
        34 => 0xa070d02070c0f0b,
        35 => 0xa0d02080e04050b,
        36 => 0x7080d080c051010,
        37 => 0x12120d0a0c020903,
        38 => 0xa0a0d0d0e100f05,
        39 => 0x121208090b0e1003,
        40 => 0xa0a0d080207090e,
        41 => 0xa070d0b0b100f0b,
        42 => 0x12120d0a020e050f,
        43 => 0xd0a070b0b100403,
        44 => 0xa080807020e050b,
        45 => 0xd0d08090c0c1003,
        46 => 0xd0d080702080f04,
        47 => 0xa0d0d07070b1004,
        48 => 0x120d080708090504,
        49 => 0xd020d070904100f,
        50 => 0x12120a0209050403,
        51 => 0x12120d080b0b0905,
        52 => 0x1202070b04090505,
        53 => 0xa0b070c0c05050b,
        54 => 0xd0a080e0e100c0b,
        55 => 0xa0a0d0708020403,
        56 => 0xa0a0d0c09090903,
        57 => 0xd0d080807020510,
        58 => 0xa0d02070c020f05,
        59 => 0xa0d070c080b0403,
        60 => 0xa0d07020c020e0b,
        61 => 0xa0a02070e10030f,
        62 => 0x120a0d0a08090403,
        _ => 0x12120a070e040503,
    }
}
