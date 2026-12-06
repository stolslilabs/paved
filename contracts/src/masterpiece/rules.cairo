//! The Masterpiece's pure rules (#1198, C6; `docs/architecture/masterpiece.md`, "On chain"):
//! game-core's `masterpiece.ts` (the week's kind, the piece and its order, the score, the floor,
//! the buckets of the ranking, the tiers). The storage and the moves are `MasterpieceComponent`'s.

use core::poseidon::poseidon_hash_span;
use paved::helpers::multiplier::compute_multiplier;
use paved::helpers::random_deck::draw_from_bitmap;

/// The tiles a day brings, the days of a week: 84 tiles.
pub const DAILY: u8 = 12;
pub const DAYS: u8 = 7;
/// The smallest masterpiece the ranking counts (the engine's size).
pub const FLOOR: u16 = 8;
/// The points a discard takes off the masterpiece's (never under zero).
pub const DISCARD_POINTS: u32 = 50;
/// The wonder's flat points and tiles (itself and the 8 around it).
pub const WONDER_POINTS: u32 = 900;
pub const WONDER_TILES: u16 = 9;
/// The forest's base points (`Category::Forest.base_points()`).
pub const FOREST_POINTS: u32 = 300;

/// The kinds of a week, the engine's category codes: the city (winter), the road (spring), the
/// crowned wonder (summer), the forest (autumn).
pub const FOREST: u8 = 1;
pub const ROAD: u8 = 2;
pub const CITY: u8 = 3;
pub const WONDER: u8 = 5;

/// The ranking's histogram: 96 buckets, each bound 5 % above the one before (`bound / 20` more,
/// rounded down), from `FIRST_BOUND`. Bucket 0 holds the scores under it, bucket 95 every score
/// from its bound up.
pub const BUCKETS: u8 = 96;
pub const FIRST_BOUND: u32 = 400;

pub mod errors {
    pub const NO_BOARD: felt252 = 'Masterpiece: no board';
    pub const WRONG_PERIOD: felt252 = 'Masterpiece: not this week';
    pub const CLOSED: felt252 = 'Masterpiece: closed';
    pub const OPENED: felt252 = 'Masterpiece: day opened';
    pub const OPEN_FIRST: felt252 = 'Masterpiece: open first';
    pub const NO_TILE: felt252 = 'Masterpiece: no tile in hand';
    pub const NOT_OVER: felt252 = 'Masterpiece: week not over';
    pub const CLAIMED: felt252 = 'Masterpiece: already claimed';
    pub const NOT_COUNTED: felt252 = 'Masterpiece: not counted';
    pub const BUCKET_FULL: felt252 = 'Masterpiece: bucket full';
}

/// The kind of `week`: the four seasons in turn (game-core's `masterpieceKindOf`).
pub fn kind_of(week: u32) -> u8 {
    match week % 4 {
        0 => CITY,
        1 => ROAD,
        2 => WONDER,
        _ => FOREST,
    }
}

/// Whether a piece of `points` and `size` beats one of `best_points` and `best_size` (a size of 0:
/// none): more points, or as many and larger. At equal points and size the earlier stays.
#[inline(always)]
pub fn better(points: u32, size: u16, best_points: u32, best_size: u16) -> bool {
    best_size == 0 || points > best_points || (points == best_points && size > best_size)
}

/// A board's score: its masterpiece's points less 50 a discard, never under zero.
pub fn score_of(points: u32, discards: u8) -> u32 {
    let taken: u32 = discards.into() * DISCARD_POINTS;
    if points > taken {
        points - taken
    } else {
        0
    }
}

/// Whether the ranking counts a piece of `size`: `FLOOR` or more.
#[inline(always)]
pub fn counted(size: u16) -> bool {
    size >= FLOOR
}

/// The bounds of buckets 1 to 95: 400, then each `bound / 20` more than the one before (rounded
/// down), written out (game-core's `masterpieceBucketBound` computes them; the parity fixture
/// checks both).
const BOUNDS: [u32; 95] = [
    400, 420, 441, 463, 486, 510, 535, 561, 589, 618, 648, 680, 714, 749, 786, 825, 866, 909, 954,
    1001, 1051, 1103, 1158, 1215, 1275, 1338, 1404, 1474, 1547, 1624, 1705, 1790, 1879, 1972, 2070,
    2173, 2281, 2395, 2514, 2639, 2770, 2908, 3053, 3205, 3365, 3533, 3709, 3894, 4088, 4292, 4506,
    4731, 4967, 5215, 5475, 5748, 6035, 6336, 6652, 6984, 7333, 7699, 8083, 8487, 8911, 9356, 9823,
    10314, 10829, 11370, 11938, 12534, 13160, 13818, 14508, 15233, 15994, 16793, 17632, 18513,
    19438, 20409, 21429, 22500, 23625, 24806, 26046, 27348, 28715, 30150, 31657, 33239, 34900,
    36645, 38477,
];

/// The bucket of `score`: the count of bounds at most it (bucket 0 under `FIRST_BOUND`), at most
/// 95. A binary search of `BOUNDS`: 7 reads.
pub fn bucket_of(score: u32) -> u8 {
    let bounds = BOUNDS.span();
    // [Info] The count of bounds at most `score`, in `[low, high]`
    let mut low: u32 = 0;
    let mut high: u32 = 95;
    while low != high {
        let mid = (low + high + 1) / 2;
        if *bounds[mid - 1] <= score {
            low = mid;
        } else {
            high = mid - 1;
        }
    }
    low.try_into().unwrap()
}

/// The lowest score of `bucket` (0 for bucket 0).
pub fn bound_of(bucket: u8) -> u32 {
    if bucket == 0 {
        return 0;
    }
    let bounds = BOUNDS.span();
    *bounds[(bucket - 1).into()]
}

/// The cards of a day in `gone` (12 bits from bit `12 day`).
const DAY_MASK: u128 = 0xfff;

/// The next card of a board: the first day opened (`last`: the last day opened plus 1) with a
/// card left, and of its cards one not gone, picked by `draw_from_bitmap` on `Poseidon(seed,
/// day)` (its hash takes the count left, so each pick has its own). Returns `1 + 12 day + card`,
/// 0 when every card of the days opened is gone (game-core's `masterpieceChainPick`).
pub fn next_card(gone: u128, last: u8, seed: u32) -> u8 {
    let mut day: u8 = 0;
    let mut unit: u128 = 1;
    while day != last {
        let bits = (gone / unit) & DAY_MASK;
        if bits != DAY_MASK {
            let word = poseidon_hash_span(array![seed.into(), day.into()].span());
            let (card, _) = draw_from_bitmap(word, DAILY.into(), bits);
            return 1 + day * DAILY + card - 1;
        }
        day += 1;
        unit *= 0x1000;
    }
    0
}

/// The bit of `card` (`1 + 12 day + c`, not 0) in a board's `gone`.
pub fn card_bit(card: u8) -> u128 {
    let mut bit: u128 = 1;
    let mut n: u8 = 1;
    while n != card {
        bit *= 2;
        n += 1;
    }
    bit
}

/// The points of a closed forest of `size` nodes with `around` closed roads and cities along it
/// (`structure::forest::assess_forest`'s formula).
pub fn forest_points(size: u16, around: u32) -> u32 {
    let (num, den) = compute_multiplier(size.into());
    around * FOREST_POINTS * num / den
}

/// The tier of `place` (1 first) among `counted` boards and its Cobbles: the best share whose last
/// place (the share of `counted` rounded up) holds it. Top 1 % 300, top 5 % 150, top 20 % 60, top
/// 50 % 20, any counted board 5. Tier 5 is the best, 1 the counted; 0 outside.
pub fn tier_of(place: u32, counted: u32) -> (u8, u32) {
    if place == 0 || place > counted {
        (0, 0)
    } else if place <= (counted + 99) / 100 {
        (5, 300)
    } else if place <= (counted + 19) / 20 {
        (4, 150)
    } else if place <= (counted + 4) / 5 {
        (3, 60)
    } else if place <= (counted + 1) / 2 {
        (2, 20)
    } else {
        (1, 5)
    }
}

#[cfg(test)]
mod tests {
    use super::{
        BUCKETS, CITY, FIRST_BOUND, FOREST, ROAD, WONDER, better, bound_of, bucket_of, card_bit,
        forest_points, kind_of, next_card, score_of, tier_of,
    };

    #[test]
    fn test_next_card_the_first_day_left() {
        assert_eq!(next_card(0, 0, 7), 0);
        let first = next_card(0, 1, 7);
        assert!(first >= 1 && first <= 12);
        // [Check] A full day is passed over; the days not opened are never drawn
        let monday: u128 = 0xfff;
        let tuesday = next_card(monday, 2, 7);
        assert!(tuesday >= 13 && tuesday <= 24);
        assert_eq!(next_card(monday, 1, 7), 0);
        // [Check] Every card of a day, once each
        let mut gone: u128 = 0;
        let mut n = 0;
        while n != 12 {
            let card = next_card(gone, 1, 99);
            assert!(card >= 1 && card <= 12);
            assert_eq!(gone & card_bit(card), 0);
            gone = gone | card_bit(card);
            n += 1;
        }
        assert_eq!(gone, 0xfff);
        assert_eq!(card_bit(13), 0x1000);
    }

    #[test]
    fn test_kinds_in_turn() {
        assert_eq!(kind_of(0), CITY);
        assert_eq!(kind_of(1), ROAD);
        assert_eq!(kind_of(2), WONDER);
        assert_eq!(kind_of(3), FOREST);
        assert_eq!(kind_of(2976), CITY);
    }

    #[test]
    fn test_better_points_then_size() {
        assert!(better(10, 1, 0, 0));
        assert!(better(11, 1, 10, 9));
        assert!(better(10, 10, 10, 9));
        assert!(!better(10, 9, 10, 9));
        assert!(!better(9, 20, 10, 9));
    }

    #[test]
    fn test_score_never_under_zero() {
        assert_eq!(score_of(1_000, 3), 850);
        assert_eq!(score_of(100, 2), 0);
        assert_eq!(score_of(100, 3), 0);
    }

    #[test]
    fn test_bounds_follow_the_rule() {
        let mut bound: u32 = FIRST_BOUND;
        let mut bucket: u8 = 1;
        while bucket != BUCKETS {
            assert_eq!(bound_of(bucket), bound);
            bound += bound / 20;
            bucket += 1;
        }
    }

    #[test]
    fn test_buckets_five_percent_apart() {
        assert_eq!(bucket_of(0), 0);
        assert_eq!(bucket_of(399), 0);
        assert_eq!(bucket_of(400), 1);
        assert_eq!(bucket_of(419), 1);
        assert_eq!(bucket_of(420), 2);
        assert_eq!(bucket_of(1_000_000), BUCKETS - 1);
        let mut bucket: u8 = 1;
        while bucket != BUCKETS {
            let bound = bound_of(bucket);
            assert_eq!(bucket_of(bound), bucket);
            assert_eq!(bucket_of(bound - 1), bucket - 1);
            bucket += 1;
        }
    }

    #[test]
    fn test_forest_points_as_the_engine() {
        assert_eq!(forest_points(8, 0), 0);
        // 3 x 300 x 1.0235^8, rounded down as `compute_multiplier`
        let (num, den) = paved::helpers::multiplier::compute_multiplier(8);
        assert_eq!(forest_points(8, 3), 3 * 300 * num / den);
    }

    #[test]
    fn test_tiers_by_place_rounded_up() {
        assert_eq!(tier_of(1, 1), (5, 300));
        assert_eq!(tier_of(1, 200), (5, 300));
        assert_eq!(tier_of(2, 200), (5, 300));
        assert_eq!(tier_of(3, 200), (4, 150));
        assert_eq!(tier_of(10, 200), (4, 150));
        assert_eq!(tier_of(11, 200), (3, 60));
        assert_eq!(tier_of(40, 200), (3, 60));
        assert_eq!(tier_of(41, 200), (2, 20));
        assert_eq!(tier_of(100, 200), (2, 20));
        assert_eq!(tier_of(101, 200), (1, 5));
        assert_eq!(tier_of(200, 200), (1, 5));
        assert_eq!(tier_of(201, 200), (0, 0));
        assert_eq!(tier_of(0, 200), (0, 0));
        // Two boards: the first holds the top 1 %, the second is counted (the top 50 % is one)
        assert_eq!(tier_of(2, 2), (1, 5));
        assert_eq!(tier_of(3, 3), (1, 5));
    }
}
