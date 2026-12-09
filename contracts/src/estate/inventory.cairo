//! The inventory packed (#1186, B2; `docs/architecture/village-v2.md`): the tiles a player holds,
//! one counter of `COUNT_BITS` bits per plan, `PER_PAGE` counters a page (one felt). Plan `p`
//! (1 to `PLAN_COUNT`) is the field `(p - 1) % PER_PAGE` of the page `(p - 1) / PER_PAGE`. The
//! number of plans is the tables' (`structure::tables::PLAN_COUNT`), never written here: 19 plans
//! take one page, 32 or 64 (#1184, A6) take 2 or 4.
//!
//! A page is two `u128` halves (`helpers::packing::halves`, `word`, as every packed slot): fields 0
//! to 9 in the low half, 10 to 19 in the high half, 12 bits each from the half's bit 0, so field
//! `f` is at bit `12 x (f % 10) + 128 x (f / 10)` of the felt. Every operation is `u128`
//! arithmetic (gas rule 5 of #1178: no `u256` outside the ERC20 interfaces).
//!
//! A counter stops at `COUNT_MAX` (open point 2 of #1186: an add above it is cut). A page is read
//! and written whole: an add, a comparison and the founding's credit are word operations on each
//! half (SWAR), one pass for every plan of the half, no loop over the plans.
//!
//! The SWAR: the even fields (0, 2, ...) and the odd ones (1, 3, ...) of a half are taken apart, so
//! each field has the 12 free bits of its neighbour above it (the last odd field's at bits [120,
//! 128) of its half). Its lowest free bit is the field's guard: a sum that passes `COUNT_MAX`
//! carries into it, a difference that goes below 0 borrows from it.

use paved::helpers::packing::{halves, word};
use paved::structure::tables::PLAN_COUNT;

/// The bits of a counter: 4,095 copies of a plan at most.
pub const COUNT_BITS: u8 = 12;
pub const COUNT_MAX: u16 = 0xfff;
/// The counters of a page, and of each of its halves.
pub const PER_PAGE: u8 = 20;
pub const PER_HALF: u8 = 10;
/// The pages of an inventory, from the tables' count of plans.
pub const PAGES: u8 = (PLAN_COUNT + PER_PAGE - 1) / PER_PAGE;

/// The even fields of a half, their counters' bits.
const EVEN: u128 = 0xfff000fff000fff000fff000fff;
/// The odd fields of a half.
const ODD: u128 = 0xfff000fff000fff000fff000fff000;
/// The bit above each even field, and above each odd one (the last at bit 120).
const EVEN_GUARDS: u128 = 0x1000001000001000001000001000;
const ODD_GUARDS: u128 = 0x1000001000001000001000001000000;
/// A guard bit brought down to its field's lowest bit.
const GUARD_TO_FIELD: u128 = 0x1000;
const COUNT_MASK: u128 = 0xfff;

/// The page of `plan` (1 to `PLAN_COUNT`) and its field in the page (0 to 19); `None` for a code
/// that is not a plan.
pub fn locate(plan: u8) -> Option<(u8, u8)> {
    if plan == 0 || plan > PLAN_COUNT {
        return None;
    }
    let index = plan - 1;
    Some((index / PER_PAGE, index % PER_PAGE))
}

/// `2^(12 x position)`, the unit of a field at `position` (0 to 9) of its half.
fn unit_of(position: u8) -> u128 {
    match position {
        0 => 0x1,
        1 => 0x1000,
        2 => 0x1000000,
        3 => 0x1000000000,
        4 => 0x1000000000000,
        5 => 0x1000000000000000,
        6 => 0x1000000000000000000,
        7 => 0x1000000000000000000000,
        8 => 0x1000000000000000000000000,
        _ => 0x1000000000000000000000000000,
    }
}

/// The counter of `field` (0 to 19) in `page`.
pub fn count_at(page: felt252, field: u8) -> u16 {
    let (low, high) = halves(page);
    let half = if field < PER_HALF {
        low
    } else {
        high
    };
    ((half / unit_of(field % PER_HALF)) & COUNT_MASK).try_into().unwrap()
}

/// `n` copies at `field` (0 to 19), as a page to add (`n` cut at `COUNT_MAX`).
pub fn copies(n: u16, field: u8) -> felt252 {
    let n: u128 = if n > COUNT_MAX {
        COUNT_MAX.into()
    } else {
        n.into()
    };
    let at = n * unit_of(field % PER_HALF);
    if field < PER_HALF {
        word(at, 0)
    } else {
        word(0, at)
    }
}

/// `half` with every counter of `added` added, each stopped at `COUNT_MAX`.
fn add_half(half: u128, added: u128) -> u128 {
    let even = (half & EVEN) + (added & EVEN);
    let odd = (half & ODD) + (added & ODD);
    // A carry into a guard fills its field: guard / 2^12 x 0xfff is the field's 12 bits set.
    let even = (even & EVEN) | ((even & EVEN_GUARDS) / GUARD_TO_FIELD * COUNT_MASK);
    let odd = (odd & ODD) | ((odd & ODD_GUARDS) / GUARD_TO_FIELD * COUNT_MASK);
    even | odd
}

/// Whether every counter of `held` is at least its counter in `asked`; a field that would go
/// below 0 borrows its guard.
fn has_all_half(held: u128, asked: u128) -> bool {
    let even = ((held & EVEN) | EVEN_GUARDS) - (asked & EVEN);
    let odd = ((held & ODD) | ODD_GUARDS) - (asked & ODD);
    (even & EVEN_GUARDS) == EVEN_GUARDS && (odd & ODD_GUARDS) == ODD_GUARDS
}

/// `page` with every counter of `added` added, each stopped at `COUNT_MAX`: one pass for every
/// field of each half. `added` holds counters of 12 bits (a page, or `copies`).
pub fn add(page: felt252, added: felt252) -> felt252 {
    let (low, high) = halves(page);
    let (added_low, added_high) = halves(added);
    word(add_half(low, added_low), add_half(high, added_high))
}

/// Whether every counter of `held` is at least its counter in `asked`: one pass for every field
/// of each half. Only the 20 fields are read: the bits between and above them are ignored.
pub fn has_all(held: felt252, asked: felt252) -> bool {
    let (held_low, held_high) = halves(held);
    let (asked_low, asked_high) = halves(asked);
    has_all_half(held_low, asked_low) && has_all_half(held_high, asked_high)
}

/// The counters of the plans packed in `plans` (`count` bytes, low byte first, each a plan code)
/// that fall in `page`, as a page to add. A byte that is not a plan is skipped.
pub fn plans_in_page(mut plans: u64, count: u8, page: u8) -> felt252 {
    let mut low: u128 = 0;
    let mut high: u128 = 0;
    let mut left = count;
    while left != 0 {
        let plan: u8 = (plans % 0x100).try_into().unwrap();
        plans /= 0x100;
        left -= 1;
        if let Some((at, field)) = locate(plan) {
            if at == page {
                if field < PER_HALF {
                    low += unit_of(field);
                } else {
                    high += unit_of(field - PER_HALF);
                }
            }
        }
    }
    word(low, high)
}
