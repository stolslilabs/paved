//! The daily tile shop's rules (#1188, B4; `docs/architecture/village-rewards.md`, section 11), as
//! game-core's `rules/shop.ts` and `rules/rarity.ts` (#737, the owner's decisions of 2026-10-24):
//! 3 base plans a day, the same for everyone, drawn from the day; their prices by rarity; each
//! offer bought at most once a day per player. The offers are drawn from the day; the day's first
//! purchase stores them for the rest of the day (`day_offers`: a read costs less than the draw,
//! measured in section 11). The parity is `contracts/fixtures/shop.json`, read by both sides.

use core::hash::HashStateTrait;
use core::poseidon::PoseidonTrait;
use paved::chests::rules::{BASE_PLANS, copies};
use paved::helpers::packing::halves;

/// The offers of a day (`SHOP_OFFERS`).
pub const SHOP_OFFERS: u8 = 3;
/// The Poseidon domain of the draw ('SHOP').
pub const SHOP: felt252 = 'SHOP';
/// The chain day: `time / DAY`, as the chests' and the quests' clock.
pub const DAY: u64 = 86400;

/// The prices by rarity, in Cobbles (`SHOP_PRICES`, open point 1 of #1188: 10 / 20 / 50).
pub const PRICE_COMMON: u32 = 10;
pub const PRICE_UNCOMMON: u32 = 20;
pub const PRICE_MYTHIC: u32 = 50;
/// A plan with at least this many copies in the base deck is common, with at least
/// `UNCOMMON_COPIES` uncommon, mythic below (`COMMON_COPIES`, `UNCOMMON_COPIES`).
pub const COMMON_COPIES: u8 = 5;
pub const UNCOMMON_COPIES: u8 = 3;

/// The rarity of a base plan (`rarityOf`): 1 common, 2 uncommon, 3 mythic; 0 for a code that is
/// not one.
pub fn rarity(plan: u8) -> u8 {
    let held = copies(plan);
    if held == 0 {
        0
    } else if held >= COMMON_COPIES {
        1
    } else if held >= UNCOMMON_COPIES {
        2
    } else {
        3
    }
}

/// The price of a base plan by its rarity (`SHOP_PRICES[rarityOf(plan)]`), 0 for a code that is
/// not one.
pub fn price(plan: u8) -> u32 {
    match rarity(plan) {
        0 => 0,
        1 => PRICE_COMMON,
        2 => PRICE_UNCOMMON,
        _ => PRICE_MYTHIC,
    }
}

/// `Poseidon('SHOP', day, k) % modulus`, in `u128` arithmetic (gas rule 5: no `u256`).
fn pick(day: u32, k: u8, modulus: u128) -> u8 {
    let hash = PoseidonTrait::new().update(SHOP).update(day.into()).update(k.into()).finalize();
    let (low, high) = halves(hash);
    // 2^128 % m, as (2^128 - 1) % m + 1, reduced
    let unit = (0xffffffffffffffffffffffffffffffff_u128 % modulus + 1) % modulus;
    (((high % modulus) * unit + low % modulus) % modulus).try_into().unwrap()
}

/// The pool of the draw after its first swap, at position `j`: the plans 1 to 19 in order, with
/// positions 0 and `p0` swapped.
fn pool1(j: u8, p0: u8) -> u8 {
    if j == p0 {
        1
    } else if j == 0 {
        p0 + 1
    } else {
        j + 1
    }
}

/// The day's 3 offers (`shopOffers`), a byte each, slot 0 in the low byte: a partial Fisher-Yates
/// over the 19 base plans, the `k`-th pick `k + Poseidon('SHOP', day, k) % (19 - k)`. Three
/// Poseidons, no loop over the plans: the pool after each swap is computed at the one position
/// read.
pub fn offers(day: u32) -> u32 {
    let n: u128 = BASE_PLANS.into();
    let p0 = pick(day, 0, n);
    let plan0 = p0 + 1;
    let p1 = 1 + pick(day, 1, n - 1);
    let plan1 = pool1(p1, p0);
    let p2 = 2 + pick(day, 2, n - 2);
    // The pool after the second swap (positions 1 and p1), at p2 (2 or more)
    let plan2 = if p2 == p1 {
        pool1(1, p0)
    } else {
        pool1(p2, p0)
    };
    plan0.into() + plan1.into() * 0x100 + plan2.into() * 0x10000
}

/// The shop's stored copy of a day's offers (`ShopComponent::day_offers`): the day times 2^24 plus
/// its offers (`offers`'s 3 bytes).
pub fn day_offers(day: u32, offers: u32) -> u64 {
    day.into() * 0x1000000 + offers.into()
}

/// The offers of `day` in the stored copy `stored`, if it holds that day's.
pub fn stored_offers(stored: u64, day: u32) -> Option<u32> {
    if stored / 0x1000000 == day.into() && stored != 0 {
        Option::Some((stored % 0x1000000).try_into().unwrap())
    } else {
        Option::None
    }
}

/// The plan of offer `slot` (0 to 2) among `offers` (`offers`'s), 0 past them.
pub fn offer_at(offers: u32, slot: u8) -> u8 {
    let shifted = match slot {
        0 => offers,
        1 => offers / 0x100,
        2 => offers / 0x10000,
        _ => 0,
    };
    (shifted & 0xff).try_into().unwrap()
}

/// The shop's field of the purse (`paved::systems::account::Purse::shop`): the day of the last
/// purchase above, the bitmap of the offers bought that day in the low 3 bits (bit `i` slot `i`).
/// A day up to 2^29 - 1 (1.47 million years) fits.
pub fn bought_on(shop: u32, day: u32) -> u8 {
    if shop / 8 == day {
        (shop % 8).try_into().unwrap()
    } else {
        0
    }
}

/// The bit of offer `slot` (0 to 2) in a day's bitmap.
pub fn slot_bit(slot: u8) -> u8 {
    match slot {
        0 => 1,
        1 => 2,
        _ => 4,
    }
}

/// The shop's field after slot `slot` bought on `day`, which held `bought`.
pub fn shop_field(day: u32, bought: u8, slot: u8) -> u32 {
    day * 8 + (bought | slot_bit(slot)).into()
}
