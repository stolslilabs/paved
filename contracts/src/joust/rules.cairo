//! The Joust's rules (#1196, C4; `docs/architecture/joust.md`, "On chain"): game-core's `joust.ts`
//! with no storage, checked by the parity fixture (`contracts/fixtures/joust.json`). Every function
//! here is constant in the number of guilds and members: its loops are bounded by the 32 bands, the
//! ten places of a top ten, the six steps of the rating table's search or the Euclid steps of a
//! `u32`.
//!
//! - **The rating**: an Elo from 1,000, K 32, with integer arithmetic. The change a joust makes is
//! a
//!   function of the two ratings' difference only, and a loss's and a draw's are a win's less 32
//!   and 16 (game-core's `Math.round` commutes with a whole shift): one table of 32 thresholds
//!   (`threshold`), game-core's rounding found by a scan of the differences, no exponent.
//! - **The bands**: 100 rating points each, 32 of them: a rating under 0 plays in band 0, one of
//!   3,100 or more in band 31 (game-core's `joustBandOf` clamps the same).
//! - **The pairing**: each band's guilds in the order of an affine shuffle of their registration
//!   index (the Tournament's `shuffle`, seeded by Poseidon(word, band)), the one carried from the
//!   band above first; the last of an odd pool is carried down, the last carried gets a bye
//!   (`draw_bands`, `opponent`).
//! - **The score**: a guild's ten best members' bests, kept sorted as games end (`rank`), with the
//!   11th best and the members who played beside; the outcome compares them (`outcome`).

use core::hash::HashStateTrait;
use core::poseidon::PoseidonTrait;
use paved::schedule::clock::{DAY_S, Schedule};
use paved::tournament::rules::{position, shuffle};

/// The games a member may play in a week; only their best counts (`JOUST_GAMES`).
pub const GAMES: u8 = 3;
/// The members a guild's total adds: its ten best (`JOUST_TOP`).
pub const TOP: u32 = 10;
/// Every guild's first rating (`JOUST_START_RATING`).
pub const START_RATING: i32 = 1_000;
/// The most a joust moves a rating (`JOUST_K`).
pub const K: i32 = 32;
/// The width of a band, in rating points (`JOUST_BAND`).
pub const BAND: u32 = 100;
/// The bands, 0 (under 100) to 31 (3,100 and above) (`JOUST_BANDS`).
pub const BANDS: u8 = 32;
/// The Cobbles of each member who played: on the winning side (a bye's too), on the other (a
/// draw's too) (`JOUST_WIN_COBBLES`, `JOUST_LOSS_COBBLES`).
pub const WIN_COBBLES: u32 = 50;
pub const LOSS_COBBLES: u32 = 15;

/// When a week's joust opens and ends, from the schedule that numbers the week and its first
/// second: it opens at the calendar's phase 1 (`joustOpensAt`) and ends with the week's open window
/// (`window_days`), or with the period when the window is the whole period (`joustEndsAt`). A
/// game counts only when it ends before.
pub fn joust_times(schedule: Schedule, start: u64) -> (u64, u64) {
    let opens = start + Into::<u8, u64>::into(schedule.phase_day_1) * DAY_S;
    let ends = if schedule.window_days == 0 {
        start + schedule.period.into()
    } else {
        start + Into::<u8, u64>::into(schedule.window_days) * DAY_S
    };
    (opens, ends)
}

/// A joust's outcome for a guild: 0 not settled.
pub const WIN: u8 = 1;
pub const LOSS: u8 = 2;
pub const DRAW: u8 = 3;
pub const BYE: u8 = 4;

/// The bound of the extended Euclid of two `u32`: a run of `n` steps needs a divisor of at least
/// the `n + 1`-th Fibonacci number, and F(48) is above `u32::MAX`.
const EUCLID_STEPS: u32 = 48;

/// The band of a rating (`joustBandOf`, as a band number): its hundreds, clamped to 0 and 31.
pub fn band_of(rating: i32) -> u8 {
    if rating < 0 {
        return 0;
    }
    let points: u32 = rating.try_into().unwrap();
    let band = points / BAND;
    if band >= BANDS.into() {
        BANDS - 1
    } else {
        band.try_into().unwrap()
    }
}

/// The `k`-th threshold (1 to 32) of a win's rating change: a win moves a rating by the number of
/// thresholds at or below the opponent's rating less the guild's (`joustRatingChange`, its
/// `Math.round` included; `contracts/fixtures/joust.json` checks every difference from -1,000 to
/// 1,000 against game-core).
fn threshold(k: u8) -> i32 {
    match k {
        0 => -0x7fffffff,
        1 => -719,
        2 => -523,
        3 => -428,
        4 => -364,
        5 => -314,
        6 => -273,
        7 => -237,
        8 => -205,
        9 => -176,
        10 => -149,
        11 => -124,
        12 => -100,
        13 => -77,
        14 => -54,
        15 => -32,
        16 => -10,
        17 => 11,
        18 => 33,
        19 => 55,
        20 => 78,
        21 => 101,
        22 => 125,
        23 => 150,
        24 => 177,
        25 => 206,
        26 => 238,
        27 => 274,
        28 => 315,
        29 => 365,
        30 => 429,
        31 => 524,
        _ => 720,
    }
}

/// A win's rating change against an opponent rated `difference` above: 0 to 32, by a binary search
/// of the thresholds (six steps).
pub fn win_change(difference: i32) -> i32 {
    // The largest `k` whose threshold is at or below the difference (`threshold(0)` always is)
    let mut low: u8 = 0;
    let mut high: u8 = 32;
    while low < high {
        let middle = (low + high + 1) / 2;
        if threshold(middle) <= difference {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    low.into()
}

/// The points a joust moves a rating by (`joustRatingChange`): a win's from the table, a draw's 16
/// less, a loss's 32 less; a bye moves none.
pub fn rating_change(own: i32, theirs: i32, outcome: u8) -> i32 {
    if outcome == BYE {
        return 0;
    }
    let win = win_change(theirs - own);
    if outcome == WIN {
        win
    } else if outcome == DRAW {
        win - K / 2
    } else {
        win - K
    }
}

/// A guild's score (`JoustScore`): the sum of its ten best members' bests, the 11th best, the
/// members who finished a game.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Score {
    pub total: u64,
    pub eleventh: u32,
    pub played: u8,
}

/// How a joust ends for `own` against `theirs` (`joustOutcome`): a total of zero loses whatever
/// the other side did; else the higher total, then the higher 11th, then the more members who
/// played win; a full tie is a draw.
pub fn outcome(own: Score, theirs: Score) -> u8 {
    if own.total == 0 {
        return LOSS;
    }
    if own.total != theirs.total {
        return if own.total > theirs.total {
            WIN
        } else {
            LOSS
        };
    }
    if own.eleventh != theirs.eleventh {
        return if own.eleventh > theirs.eleventh {
            WIN
        } else {
            LOSS
        };
    }
    if own.played != theirs.played {
        return if own.played > theirs.played {
            WIN
        } else {
            LOSS
        };
    }
    DRAW
}

/// The Cobbles an outcome pays each member who played (the mock's `cobblesOf`).
pub fn cobbles(outcome: u8) -> u32 {
    if outcome == WIN || outcome == BYE {
        WIN_COBBLES
    } else {
        LOSS_COBBLES
    }
}

/// A place of a top ten: a member's best and their number in their guild's week (from 1; 0 an
/// empty place).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Place {
    pub score: u32,
    pub member: u8,
}

/// The top ten after `member`'s best became `best` (at least their last), and the 11th best: their
/// place moved up, or they enter it, the 10th then moving to the 11th; or the 11th rises to `best`.
/// `top` is sorted by score, the highest first, with no empty place. A member out of the top ten
/// has a best at or under the 11th, so the 11th needs no identity.
pub fn rank(top: Span<Place>, member: u8, best: u32, eleventh: u32) -> (Array<Place>, u32) {
    // [Compute] The top without the member
    let mut rest: Array<Place> = array![];
    let mut found = false;
    for place in top {
        if *place.member == member {
            found = true;
        } else {
            rest.append(*place);
        }
    }
    // [Compute] A full top the member is not in: they take the 10th's place, or rise to the 11th
    let mut eleventh = eleventh;
    let mut kept = rest.len();
    if !found && kept == TOP {
        let last = *rest.at(TOP - 1);
        if best <= last.score {
            if best > eleventh {
                eleventh = best;
            }
            return (rest, eleventh);
        }
        if last.score > eleventh {
            eleventh = last.score;
        }
        kept = TOP - 1;
    }
    // [Compute] The member placed after every best at or above theirs
    let mut ranked: Array<Place> = array![];
    let mut placed = false;
    let mut i: u32 = 0;
    while i < kept {
        let place = *rest.at(i);
        if !placed && best > place.score {
            ranked.append(Place { score: best, member });
            placed = true;
        }
        ranked.append(place);
        i += 1;
    }
    if !placed {
        ranked.append(Place { score: best, member });
    }
    (ranked, eleventh)
}

/// The sum of a top's bests.
pub fn total_of(top: Span<Place>) -> u64 {
    let mut total: u64 = 0;
    for place in top {
        total += (*place.score).into();
    }
    total
}

/// A band's draw of a week, written by the pairing for each band with a guild: its guilds
/// (`players`), their shuffle (`a`, its inverse `inverse` mod `players`, `c`); whether a guild was
/// carried into it from above (`carried`) and which (`from_band`, `from_index`); and the opponent
/// of the guild it carries down, if it carries one (`down`: one was found below; else a bye).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct BandDraw {
    pub players: u32,
    pub a: u32,
    pub inverse: u32,
    pub c: u32,
    pub carried: bool,
    pub from_band: u8,
    pub from_index: u32,
    pub down: bool,
    pub down_band: u8,
    pub down_index: u32,
}

/// The seed of a band's shuffle: Poseidon of the week's word and the band (`joustBandSeed`).
pub fn band_seed(word: felt252, band: u8) -> felt252 {
    PoseidonTrait::new().update(word).update(band.into()).finalize()
}

/// The inverse of `a` mod `n` (`a` prime to `n`); 0 for `n` of 0 or 1. The extended Euclid, its
/// coefficient kept mod `n`.
pub fn inverse(a: u32, n: u32) -> u32 {
    if n <= 1 {
        return 0;
    }
    let modulus: u128 = n.into();
    let (mut r0, mut r1): (u128, u128) = (modulus, a.into() % modulus);
    let (mut t0, mut t1): (u128, u128) = (0, 1);
    let mut steps: u32 = 0;
    while r1 != 0 {
        assert(steps < EUCLID_STEPS, 'Joust: no inverse');
        let q = r0 / r1;
        let r2 = r0 - q * r1;
        // t2 = t0 - q * t1, mod n
        let t2 = (t0 + modulus - (q * t1) % modulus) % modulus;
        r0 = r1;
        r1 = r2;
        t0 = t1;
        t1 = t2;
        steps += 1;
    }
    assert(r0 == 1, 'Joust: no inverse');
    t0.try_into().unwrap()
}

/// The registration index of the guild at `slot` of a band's shuffled order.
pub fn index_at(draw: @BandDraw, slot: u32) -> u32 {
    let n = *draw.players;
    if n <= 1 {
        return 0;
    }
    let modulus: u128 = n.into();
    let shifted: u128 = (slot.into() + modulus - (*draw.c).into() % modulus) % modulus;
    ((shifted * (*draw.inverse).into()) % modulus).try_into().unwrap()
}

/// The pairing of a week (`joustDraw`), from the 32 bands' counts (band 0 first): each band with a
/// guild, the highest first, its draw. A band's pool is the guild carried from above (if any) then
/// its own in their shuffled order; when the pool is odd its last is carried down to the next band
/// with a guild, where it meets that band's first; the last one carried gets a bye.
pub fn draw_bands(counts: Span<u32>, word: felt252) -> Array<(u8, BandDraw)> {
    assert(counts.len() == BANDS.into(), 'Joust: 32 bands');
    let mut draws: Array<(u8, BandDraw)> = array![];
    // The guild carried down (its band and index) and the draw of its band, kept until its
    // opponent is known
    let mut carrying = false;
    let (mut carried_band, mut carried_index): (u8, u32) = (0, 0);
    let mut pending: (u8, BandDraw) = (0, Default::default());
    let mut band: u8 = BANDS;
    while band > 0 {
        band -= 1;
        let players = *counts.at(band.into());
        if players == 0 {
            continue;
        }
        let (a, c) = shuffle(players, band_seed(word, band));
        let mut draw = BandDraw {
            players, a, inverse: inverse(a, players), c, ..Default::default(),
        };
        // The carried guild meets this band's first: the draw it was carried from is complete
        if carrying {
            draw.carried = true;
            draw.from_band = carried_band;
            draw.from_index = carried_index;
            let (from, mut above) = pending;
            above.down = true;
            above.down_band = band;
            above.down_index = index_at(@draw, 0);
            draws.append((from, above));
        }
        // An odd pool carries its last down: this band's guild at the last slot
        let pool = if carrying {
            players + 1
        } else {
            players
        };
        if pool % 2 == 1 {
            carrying = true;
            carried_band = band;
            carried_index = index_at(@draw, players - 1);
            pending = (band, draw);
        } else {
            carrying = false;
            draws.append((band, draw));
        }
    }
    // The last carried has no opponent: a bye
    if carrying {
        draws.append(pending);
    }
    draws
}

/// The opponent of the guild of registration index `index` in `band`, whose draw is `draw`: its
/// band and index, or none (a bye).
pub fn opponent(band: u8, draw: @BandDraw, index: u32) -> Option<(u8, u32)> {
    let n = *draw.players;
    let carried: u32 = if *draw.carried {
        1
    } else {
        0
    };
    let slot = carried + position(index, n, *draw.a, *draw.c);
    let pool = n + carried;
    // The last of an odd pool: carried down
    if pool % 2 == 1 && slot == pool - 1 {
        return if *draw.down {
            Option::Some((*draw.down_band, *draw.down_index))
        } else {
            Option::None
        };
    }
    let partner = if slot % 2 == 0 {
        slot + 1
    } else {
        slot - 1
    };
    if carried == 1 && partner == 0 {
        return Option::Some((*draw.from_band, *draw.from_index));
    }
    Option::Some((band, index_at(draw, partner - carried)))
}

#[cfg(test)]
mod tests {
    use super::{
        BYE, BandDraw, DRAW, LOSS, Place, Score, WIN, band_of, draw_bands, index_at, inverse,
        opponent, outcome, rank, rating_change, total_of, win_change,
    };

    #[test]
    fn test_a_joust_ends_with_the_open_window() {
        let weekly = paved::schedule::clock::default_of(paved::schedule::clock::KIND_JOUST);
        assert_eq!(super::joust_times(weekly, 1_000), (1_000 + 4 * 86_400, 1_000 + 604_800));
        let fortnight = paved::schedule::clock::Schedule {
            period: 1_209_600, window_days: 7, ..weekly,
        };
        assert_eq!(super::joust_times(fortnight, 0), (4 * 86_400, 7 * 86_400));
    }

    #[test]
    fn test_bands_are_clamped_hundreds() {
        assert_eq!(band_of(-50), 0);
        assert_eq!(band_of(0), 0);
        assert_eq!(band_of(999), 9);
        assert_eq!(band_of(1_000), 10);
        assert_eq!(band_of(1_184), 11);
        assert_eq!(band_of(3_099), 30);
        assert_eq!(band_of(3_100), 31);
        assert_eq!(band_of(9_999), 31);
    }

    #[test]
    fn test_the_rating_table_of_game_core() {
        assert_eq!(win_change(0), 16);
        assert_eq!(rating_change(1_000, 1_000, LOSS), -16);
        assert_eq!(rating_change(1_000, 1_050, WIN), 18);
        assert_eq!(rating_change(1_000, 1_050, LOSS), -14);
        assert_eq!(rating_change(1_000, 1_200, WIN), 24);
        assert_eq!(rating_change(1_000, 1_200, LOSS), -8);
        assert_eq!(rating_change(1_184, 1_196, WIN), 17);
        assert_eq!(rating_change(1_000, 1_000, DRAW), 0);
        assert_eq!(rating_change(1_000, 1_400, BYE), 0);
        assert_eq!(win_change(-720), 0);
        assert_eq!(win_change(-719), 1);
        assert_eq!(win_change(719), 31);
        assert_eq!(win_change(720), 32);
        assert_eq!(win_change(-0x7fffffff), 0);
        assert_eq!(win_change(0x7fffffff), 32);
    }

    #[test]
    fn test_outcomes() {
        let score = |total: u64, eleventh: u32, played: u8| Score { total, eleventh, played };
        assert_eq!(outcome(score(10, 0, 10), score(9, 0, 10)), WIN);
        assert_eq!(outcome(score(9, 0, 10), score(10, 0, 10)), LOSS);
        assert_eq!(outcome(score(10, 5, 11), score(10, 4, 11)), WIN);
        assert_eq!(outcome(score(10, 5, 11), score(10, 5, 12)), LOSS);
        assert_eq!(outcome(score(10, 0, 10), score(10, 0, 10)), DRAW);
        assert_eq!(outcome(score(0, 0, 0), score(0, 0, 0)), LOSS);
        assert_eq!(outcome(score(0, 0, 3), score(0, 0, 0)), LOSS);
    }

    #[test]
    fn test_rank_keeps_the_ten_best_and_the_eleventh() {
        let mut top: Array<Place> = array![];
        let mut eleventh: u32 = 0;
        // Twelve members, each a best of 10 * k
        let mut k: u8 = 1;
        while k <= 12 {
            let (next, e) = rank(top.span(), k, 10 * k.into(), eleventh);
            top = next;
            eleventh = e;
            k += 1;
        }
        assert_eq!(top.len(), 10);
        assert_eq!(*top.at(0), Place { score: 120, member: 12 });
        assert_eq!(*top.at(9), Place { score: 30, member: 3 });
        assert_eq!(eleventh, 20);
        assert_eq!(total_of(top.span()), 750);
        // Member 1 rises to 25: the 11th; member 2 to 200: the first, 3 to the 11th
        let (top, eleventh) = rank(top.span(), 1, 25, eleventh);
        assert_eq!(eleventh, 25);
        let (top, eleventh) = rank(top.span(), 2, 200, eleventh);
        assert_eq!(*top.at(0), Place { score: 200, member: 2 });
        assert_eq!(eleventh, 30);
        assert_eq!(total_of(top.span()), 750 - 30 + 200);
        // A member of the ten improves: the order only
        let (top, eleventh) = rank(top.span(), 4, 115, eleventh);
        assert_eq!(*top.at(2), Place { score: 115, member: 4 });
        assert_eq!(eleventh, 30);
    }

    #[test]
    fn test_inverse() {
        assert_eq!(inverse(3, 7), 5);
        assert_eq!(inverse(1, 2), 1);
        assert_eq!(inverse(0, 1), 0);
        let a: u32 = 2_654_435_761;
        let n: u32 = 4_294_967_291;
        let product: u128 = a.into() * inverse(a, n).into();
        assert_eq!(product % n.into(), 1);
    }

    /// Every guild of a week has exactly one opponent, who has it as theirs; at most one bye.
    fn assert_symmetric(counts: Span<u32>, word: felt252) {
        let draws = draw_bands(counts, word);
        let mut byes: u32 = 0;
        let mut guilds: u32 = 0;
        for entry in draws.span() {
            let (band, draw) = *entry;
            let mut i: u32 = 0;
            while i < draw.players {
                guilds += 1;
                match opponent(band, @draw, i) {
                    Option::Some((
                        b, j,
                    )) => {
                        assert(b != band || j != i, 'self');
                        let theirs = find(draws.span(), b);
                        assert(j < theirs.players, 'index');
                        assert_eq!(opponent(b, @theirs, j), Option::Some((band, i)));
                    },
                    Option::None => { byes += 1; },
                }
                i += 1;
            }
        }
        assert_eq!(byes, guilds % 2);
    }

    fn find(draws: Span<(u8, BandDraw)>, band: u8) -> BandDraw {
        for entry in draws {
            let (b, draw) = *entry;
            if b == band {
                return draw;
            }
        }
        core::panic_with_felt252('band')
    }

    fn counts(bands: Span<(u8, u32)>) -> Span<u32> {
        let mut out: Array<u32> = array![];
        let mut b: u8 = 0;
        while b < 32 {
            let mut count: u32 = 0;
            for entry in bands {
                let (band, n) = *entry;
                if band == b {
                    count = n;
                }
            }
            out.append(count);
            b += 1;
        }
        out.span()
    }

    #[test]
    fn test_pairing_is_symmetric() {
        assert_symmetric(counts(array![(10, 1)].span()), 'W');
        assert_symmetric(counts(array![(10, 2)].span()), 'W');
        assert_symmetric(counts(array![(10, 7)].span()), 'W');
        assert_symmetric(counts(array![(11, 3), (10, 4), (9, 1)].span()), 'X');
        assert_symmetric(counts(array![(31, 1), (20, 1), (0, 1)].span()), 'Y');
        assert_symmetric(counts(array![(31, 5), (15, 2), (14, 3), (2, 9), (1, 1)].span()), 'Z');
        assert_symmetric(counts(array![].span()), 'Z');
    }

    #[test]
    fn test_a_shuffle_and_its_inverse() {
        let draws = draw_bands(counts(array![(10, 9)].span()), 'W');
        let (_, draw) = *draws.at(0);
        let mut slot: u32 = 0;
        while slot < 9 {
            let index = index_at(@draw, slot);
            assert_eq!(super::position(index, 9, draw.a, draw.c), slot);
            slot += 1;
        }
    }
}
