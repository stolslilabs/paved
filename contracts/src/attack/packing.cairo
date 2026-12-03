//! An attacker's last attack, one felt (#1190, B6; `docs/architecture/pvp-attacks.md`, section 8).
//! The defender is its own slot (an address does not fit beside the fields).

use paved::helpers::packing::{
    MASK_32, MASK_64, MASK_8, TWO_POW_112, TWO_POW_32, TWO_POW_40, TWO_POW_48, TWO_POW_64,
    TWO_POW_80, TWO_POW_96, halves, word,
};
use starknet::ContractAddress;

/// An attacker's last attack: its number (from 1), status (`attack::rules::STATUS_*`), defender,
/// whether the defender is an NPC, the snapshot's target (the stars' 100 %), the engine's game the
/// moves are played in, the deck's size and the moves played, the start's time, the running score
/// (the final one once ended) and the stars once ended.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Attack {
    pub id: u32,
    pub status: u8,
    pub defender: ContractAddress,
    pub npc: bool,
    pub target: u32,
    pub game: u32,
    pub size: u8,
    pub played: u8,
    pub started_at: u64,
    pub score: u32,
    pub stars: u8,
}

const TWO_POW_120: u128 = 0x1000000000000000000000000000000;

/// The slot of `attack` (its defender apart): `id` [0, 32) · `status` [32, 40) · `npc` [40, 48)
/// ·
/// `target` [48, 80) · `game` [80, 112) · `size` [112, 120) · `played` [120, 128) in the low
/// half;
/// `started_at` [0, 64) · `score` [64, 96) · `stars` [96, 104) in the high half.
pub fn pack(attack: Attack) -> felt252 {
    let npc: u128 = if attack.npc {
        1
    } else {
        0
    };
    let low: u128 = attack.id.into()
        + attack.status.into() * TWO_POW_32
        + npc * TWO_POW_40
        + attack.target.into() * TWO_POW_48
        + attack.game.into() * TWO_POW_80
        + attack.size.into() * TWO_POW_112
        + attack.played.into() * TWO_POW_120;
    let high: u128 = attack.started_at.into()
        + attack.score.into() * TWO_POW_64
        + attack.stars.into() * TWO_POW_96;
    word(low, high)
}

/// The attack of a slot and its `defender`.
pub fn unpack(value: felt252, defender: ContractAddress) -> Attack {
    let (low, high) = halves(value);
    Attack {
        id: (low & MASK_32).try_into().unwrap(),
        status: ((low / TWO_POW_32) & MASK_8).try_into().unwrap(),
        defender,
        npc: (low / TWO_POW_40) & MASK_8 == 1,
        target: ((low / TWO_POW_48) & MASK_32).try_into().unwrap(),
        game: ((low / TWO_POW_80) & MASK_32).try_into().unwrap(),
        size: ((low / TWO_POW_112) & MASK_8).try_into().unwrap(),
        played: (low / TWO_POW_120).try_into().unwrap(),
        started_at: (high & MASK_64).try_into().unwrap(),
        score: ((high / TWO_POW_64) & MASK_32).try_into().unwrap(),
        stars: ((high / TWO_POW_96) & MASK_8).try_into().unwrap(),
    }
}
