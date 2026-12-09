//! The chests' rules (#1187, B3; `docs/architecture/village-rewards.md`), game-core's
//! `rules/chests.ts` (#732, #736, the owner's decisions of 2026-10-24): a chest's rank, the PvP
//! chests' daily cap, the draw of an opened chest from one random word, and its chance of Cobbles
//! boosted by the league. No storage; the parity is `contracts/fixtures/chests.json`, read by both
//! sides.
//!
//! The ranks are 1 basic (one plan, no choice), 2 rare (a choice of 1 among 2), 3 epic (1 among 3);
//! 0 is no chest. The odds and the boost are constants (open point 2 of #1187: the client's
//! figures).

use core::hash::HashStateTrait;
use core::poseidon::PoseidonTrait;
use paved::helpers::packing::halves;

pub const RANK_NONE: u8 = 0;
pub const RANK_BASIC: u8 = 1;
pub const RANK_RARE: u8 = 2;
pub const RANK_EPIC: u8 = 3;

/// Where a chest came from: an attack (under the daily cap) or a Story level (outside it).
pub const ORIGIN_PVP: u8 = 0;
pub const ORIGIN_STORY: u8 = 1;

/// The PvP chests a player can be granted in a chain day (`PVP_CHESTS_PER_DAY`).
pub const PVP_CHESTS_PER_DAY: u8 = 3;
/// The pending chests a player can hold (open point 1 of #1187): a grant beyond is dropped.
pub const MAX_PENDING: u8 = 8;
/// The Cobbles a chest holds when they drop (`CHEST_COBBLES`).
pub const CHEST_COBBLES: u32 = 10;
/// The highest league (`TOP_LEAGUE`, Grand Master); a league above it boosts as it.
pub const TOP_LEAGUE: u8 = 22;
/// The chain day: the quests' clock, `time / DAY`.
pub const DAY: u64 = 86400;

/// The kind of a chest's VRF draw (`paved::vrf::draw_salt`), keyed by the player and its opening's
/// number.
pub const CHEST_KIND: felt252 = 'CHEST';
/// The Poseidon domain of the Cobbles' roll (`COBBLE_ROLL`, 'COBBLE').
pub const COBBLE_ROLL: felt252 = 'COBBLE';

const BPS: u32 = 10_000;
/// The base deck's cards (`BASE_DECK_CARDS`).
pub const BASE_DECK_CARDS: u8 = 72;
/// The base deck's plans, codes 1 to 19.
pub const BASE_PLANS: u8 = 19;

/// The plans a chest of `rank` shows (`CHEST_CHOICES`): its rank itself.
pub fn choices(rank: u8) -> u8 {
    rank
}

/// The chance of Cobbles of a chest of `rank` before the boost, in basis points
/// (`CHEST_COBBLE_BPS`: 2 / 5 / 10 %).
pub fn cobble_bps(rank: u8) -> u32 {
    match rank {
        0 => 0,
        1 => 200,
        2 => 500,
        _ => 1_000,
    }
}

/// The league's boost of the Cobble chance, in basis points: x1 in the lowest league up to x2 in
/// the highest, linear (`leagueBoostBps`).
pub fn league_boost_bps(league: u8) -> u32 {
    let at: u32 = if league > TOP_LEAGUE {
        TOP_LEAGUE.into()
    } else {
        league.into()
    };
    BPS + (BPS * at) / TOP_LEAGUE.into()
}

/// The chance of Cobbles of a chest of `rank` for a player in `league`, in basis points
/// (`cobbleChanceBps`).
pub fn cobble_chance_bps(rank: u8, league: u8) -> u32 {
    (cobble_bps(rank) * league_boost_bps(league)) / BPS
}

/// The chest of an attack with `stars` (`pvpChestRank`): 0 for none.
pub fn pvp_rank(stars: u8) -> u8 {
    if stars >= 3 {
        RANK_EPIC
    } else {
        stars
    }
}

/// The rank of a Story level's chest by its place `level` (from 1) in a campaign of `levels`: the
/// first half basic, then rare, the last epic (`storyRankAt`).
pub fn story_rank_at(level: u8, levels: u8) -> u8 {
    if level >= levels {
        RANK_EPIC
    } else if level <= levels / 2 {
        RANK_BASIC
    } else {
        RANK_RARE
    }
}

/// The chest of a Story run with `stars` on a level whose best was `best`: only on 3 stars, the
/// first time (`storyChestRank`); 0 for none.
pub fn story_rank(level: u8, levels: u8, best: u8, stars: u8) -> u8 {
    if stars >= 3 && best < 3 {
        story_rank_at(level, levels)
    } else {
        RANK_NONE
    }
}

/// Whether a PvP chest is granted after `today` PvP chests that day (`pvpChestGranted`).
pub fn pvp_granted(today: u8) -> bool {
    today < PVP_CHESTS_PER_DAY
}

/// The copies of a base plan in the base deck (`baseCopies`). The base deck's cards are in the
/// order of the plans' codes (`elements::decks::base`), so the plans' copies walk its cards.
pub fn copies(plan: u8) -> u8 {
    match plan {
        0 => 0,
        1 => 1,
        2 => 4,
        3 => 3,
        4 => 3,
        5 => 3,
        6 => 2,
        7 => 5,
        8 => 5,
        9 => 4,
        10 => 8,
        11 => 5,
        12 => 3,
        13 => 9,
        14 => 3,
        15 => 3,
        16 => 4,
        17 => 1,
        18 => 4,
        19 => 2,
        _ => 0,
    }
}

/// `value % modulus` for a felt, in `u128` arithmetic (gas rule 5: no `u256`): with `value = high
/// x 2^128 + low`, `(high % m) x (2^128 % m) + low % m`, each term under `m^2`.
pub fn felt_mod(value: felt252, modulus: u128) -> u128 {
    let (low, high) = halves(value);
    // 2^128 % m, as (2^128 - 1) % m + 1, reduced
    let unit = (0xffffffffffffffffffffffffffffffff_u128 % modulus + 1) % modulus;
    ((high % modulus) * unit + low % modulus) % modulus
}

/// Poseidon of `a` and `b`, the sponge game-core's `poseidon(a, b)` is.
fn hash2(a: felt252, b: felt252) -> felt252 {
    PoseidonTrait::new().update(a).update(b).finalize()
}

/// A chest opened from `random` (`drawChest`): its plans, a byte each low first (the first shown
/// in the low byte), and the Cobbles it holds (0 or `CHEST_COBBLES`).
///
/// For choice `i`, the cards of the plans already shown leave the base deck's 72, and the choice is
/// the plan of the card at `Poseidon(random, i) % left` among the cards left, in the deck's order:
/// distinct plans, drawn without putting back, one Poseidon per choice and a walk of at most the
/// 19 plans, bounded by 3 choices. The Cobbles drop when `Poseidon(random, 'COBBLE') % 10,000` is
/// under the chance at `league`.
pub fn draw(rank: u8, league: u8, random: felt252) -> (u32, u32) {
    let mut plans: u32 = 0;
    let mut shown: u32 = 0;
    let mut unit: u32 = 1;
    let mut left: u8 = BASE_DECK_CARDS;
    let mut i: u8 = 0;
    let count = choices(rank);
    while i != count {
        let mut at: u8 = felt_mod(hash2(random, i.into()), left.into()).try_into().unwrap();
        let mut plan: u8 = 1;
        let mut bit: u32 = 2;
        loop {
            if shown & bit == 0 {
                let held = copies(plan);
                if at < held {
                    break;
                }
                at -= held;
            }
            plan += 1;
            bit *= 2;
        }
        shown = shown | bit;
        plans += plan.into() * unit;
        unit *= 0x100;
        left -= copies(plan);
        i += 1;
    }
    let roll: u32 = felt_mod(hash2(random, COBBLE_ROLL), BPS.into()).try_into().unwrap();
    let cobbles = if roll < cobble_chance_bps(rank, league) {
        CHEST_COBBLES
    } else {
        0
    };
    (plans, cobbles)
}

/// The plan of `choice` (0 first) among `plans` (`draw`'s), 0 past the shown ones.
pub fn plan_at(plans: u32, choice: u8) -> u8 {
    let shifted = match choice {
        0 => plans,
        1 => plans / 0x100,
        2 => plans / 0x10000,
        _ => 0,
    };
    (shifted & 0xff).try_into().unwrap()
}
