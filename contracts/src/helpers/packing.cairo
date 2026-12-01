//! The bit-packing helpers of `Setup`'s records (moved from `systems/setup.cairo`, #1181): the
//! powers of two and masks of their layouts, the two halves of a slot, and the saturating sums of
//! their counts.

pub const TWO_POW_8: u128 = 0x100;
pub const TWO_POW_16: u128 = 0x10000;
pub const TWO_POW_32: u128 = 0x100000000;
pub const TWO_POW_40: u128 = 0x10000000000;
pub const TWO_POW_48: u128 = 0x1000000000000;
pub const TWO_POW_64: u128 = 0x10000000000000000;
pub const TWO_POW_80: u128 = 0x100000000000000000000;
pub const TWO_POW_96: u128 = 0x1000000000000000000000000;
pub const TWO_POW_112: u128 = 0x10000000000000000000000000000;
pub const TWO_POW_64_NZ: NonZero<u128> = 0x10000000000000000;
pub const MASK_8: u128 = 0xff;
pub const MASK_16: u128 = 0xffff;
pub const MASK_32: u128 = 0xffffffff;
pub const MASK_64: u128 = 0xffffffffffffffff;

/// The two halves of a packed slot.
pub fn halves(value: felt252) -> (u128, u128) {
    let word: u256 = value.into();
    (word.low, word.high)
}

/// A packed slot from its halves; every layout keeps `high` under 2^123, so it fits a felt.
pub fn word(low: u128, high: u128) -> felt252 {
    let word = u256 { low, high };
    word.try_into().unwrap()
}

#[inline(always)]
pub fn field(half: u128, unit: u128, mask: u128) -> u128 {
    (half / unit) & mask
}

/// `count + by`, saturating at `u16::MAX`.
#[inline(always)]
pub fn add_u16(count: u16, by: u32) -> u16 {
    let sum: u64 = count.into() + by.into();
    if sum > 0xffff {
        0xffff
    } else {
        sum.try_into().unwrap()
    }
}

/// `count + by`, saturating at `u32::MAX`.
#[inline(always)]
pub fn add_u32(count: u32, by: u32) -> u32 {
    let sum: u64 = count.into() + by.into();
    if sum > 0xffffffff {
        0xffffffff
    } else {
        sum.try_into().unwrap()
    }
}
