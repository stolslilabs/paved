//! The ranking's histogram (#1198, C6; `docs/architecture/masterpiece.md`, "The ranking"): the
//! counted boards of a week by bucket of their score (`rules::bucket_of`), 96 counters of 20 bits,
//! 12 a felt (6 in each half), 8 felts a week. A board's bucket moves with two counters, in one or
//! two felts; a claim reads the 8 and places the board after the boards of the buckets above it.

use paved::helpers::packing::{halves, word};
use super::rules::errors;

/// The counters of a felt, of a half, and the bits of one.
pub const PER_FELT: u8 = 12;
const PER_HALF: u8 = 6;
const COUNTER_BITS: u8 = 20;
/// The felts of a week's histogram.
pub const FELTS: u8 = 8;
const MASK_20: u128 = 0xfffff;
const COUNTER_NZ: NonZero<u128> = 0x100000;

/// The felt of `bucket` and the unit of its counter in its half (`low`: the low half).
pub fn slot_of(bucket: u8) -> (u8, bool, u128) {
    let index = bucket / PER_FELT;
    let rank = bucket % PER_FELT;
    let low = rank < PER_HALF;
    let rank = if low {
        rank
    } else {
        rank - PER_HALF
    };
    (index, low, unit(rank))
}

fn unit(rank: u8) -> u128 {
    let mut unit: u128 = 1;
    let mut n: u8 = 0;
    while n != rank {
        unit *= 0x100000;
        n += 1;
    }
    unit
}

/// The counter of `bucket` in its felt `packed`.
pub fn count_in(packed: felt252, bucket: u8) -> u32 {
    let (_, low, unit) = slot_of(bucket);
    let (lo, hi) = halves(packed);
    let half = if low {
        lo
    } else {
        hi
    };
    ((half / unit) & MASK_20).try_into().unwrap()
}

/// `packed` with the counter of `bucket` one more (`add`) or one less.
pub fn moved(packed: felt252, bucket: u8, add: bool) -> felt252 {
    let (_, low, unit) = slot_of(bucket);
    let (mut lo, mut hi) = halves(packed);
    let half = if low {
        lo
    } else {
        hi
    };
    let count = (half / unit) & MASK_20;
    let half = if add {
        assert(count != MASK_20, errors::BUCKET_FULL);
        half + unit
    } else {
        half - unit
    };
    if low {
        lo = half;
    } else {
        hi = half;
    }
    word(lo, hi)
}

/// The counters of a week's 8 felts: `(above, total)`, the boards in the buckets above `bucket`
/// and every counted board. Each half read once, its 6 counters shifted out in bucket order.
pub fn above_and_total(felts: Span<felt252>, bucket: u8) -> (u32, u32) {
    let mut above: u128 = 0;
    let mut total: u128 = 0;
    let mut b: u8 = 0;
    for felt in felts {
        let (low, high) = halves(*felt);
        let mut halves_left = array![low, high].span();
        while let Option::Some(half) = halves_left.pop_front() {
            let mut rest = *half;
            let mut rank: u8 = 0;
            while rank != PER_HALF {
                let (next, count) = DivRem::div_rem(rest, COUNTER_NZ);
                rest = next;
                total += count;
                if b > bucket {
                    above += count;
                }
                b += 1;
                rank += 1;
            }
        }
    }
    (above.try_into().unwrap(), total.try_into().unwrap())
}

/// The 96 counters of a week's 8 felts, bucket 0 first.
pub fn counts(felts: Span<felt252>) -> Array<u32> {
    let mut out: Array<u32> = array![];
    for felt in felts {
        let (low, high) = halves(*felt);
        let mut halves_left = array![low, high].span();
        while let Option::Some(half) = halves_left.pop_front() {
            let mut rest = *half;
            let mut rank: u8 = 0;
            while rank != PER_HALF {
                let (next, count) = DivRem::div_rem(rest, COUNTER_NZ);
                out.append(count.try_into().unwrap());
                rest = next;
                rank += 1;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::{FELTS, PER_FELT, above_and_total, count_in, counts, moved, slot_of};

    #[test]
    fn test_slots_cover_the_buckets() {
        assert_eq!(FELTS * PER_FELT, 96);
        let (index, low, unit) = slot_of(0);
        assert_eq!((index, low, unit), (0, true, 1));
        let (index, low, _) = slot_of(6);
        assert_eq!((index, low), (0, false));
        let (index, low, unit) = slot_of(95);
        assert_eq!((index, low), (7, false));
        assert_eq!(unit, 0x100000 * 0x100000 * 0x100000 * 0x100000 * 0x100000);
    }

    #[test]
    fn test_counters_move_alone() {
        let mut felt: felt252 = 0;
        felt = moved(felt, 11, true);
        felt = moved(felt, 11, true);
        felt = moved(felt, 5, true);
        felt = moved(felt, 6, true);
        assert_eq!(count_in(felt, 11), 2);
        assert_eq!(count_in(felt, 5), 1);
        assert_eq!(count_in(felt, 6), 1);
        assert_eq!(count_in(felt, 0), 0);
        felt = moved(felt, 11, false);
        assert_eq!(count_in(felt, 11), 1);
        assert_eq!(count_in(felt, 6), 1);
    }

    #[test]
    #[should_panic(expected: 'Masterpiece: bucket full')]
    fn test_a_full_counter_refuses() {
        let full: felt252 = 0xfffff;
        moved(full, 0, true);
    }

    #[test]
    fn test_place_after_the_buckets_above() {
        let mut felts: Array<felt252> = array![];
        let mut n = 0;
        while n != 8 {
            felts.append(0);
            n += 1;
        }
        let mut f = felts.span();
        let mut built: Array<felt252> = array![];
        let mut i: u32 = 0;
        while i != 8 {
            let mut felt = *f[i];
            if i == 0 {
                felt = moved(felt, 3, true);
                felt = moved(felt, 3, true);
            }
            if i == 7 {
                felt = moved(felt, 95, true);
            }
            if i == 2 {
                felt = moved(felt, 30, true);
            }
            built.append(felt);
            i += 1;
        }
        f = built.span();
        assert_eq!(above_and_total(f, 3), (2, 4));
        assert_eq!(above_and_total(f, 30), (1, 4));
        assert_eq!(above_and_total(f, 95), (0, 4));
        let all = counts(f);
        assert_eq!(*all[3], 2);
        assert_eq!(*all[30], 1);
        assert_eq!(*all[95], 1);
    }
}
