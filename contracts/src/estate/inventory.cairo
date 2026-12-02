//! The inventory packed (#1186, B2; `docs/architecture/village-v2.md`): the tiles a player holds,
//! one counter of `COUNT_BITS` bits per plan, `PER_PAGE` counters a page (one felt). Plan `p`
//! (1 to `PLAN_COUNT`) is the field `(p - 1) % PER_PAGE` of the page `(p - 1) / PER_PAGE`, low bits
//! first. The number of plans is the tables' (`structure::tables::PLAN_COUNT`), never written
//! here: 19 plans take one page, 32 or 64 (#1184, A6) take 2 or 4.
//!
//! A counter stops at `COUNT_MAX` (open point 2 of #1186: an add above it is cut). A page is read
//! and written whole: an add, a comparison and the founding's credit are word operations on it
//! (SWAR), one pass for every plan of the page, no loop over the plans.
//!
//! The SWAR: the even fields (0, 2, ...) and the odd ones (1, 3, ...) are taken apart, so each
//! field has the 12 free bits of its neighbour above it. Its lowest free bit is the field's guard:
//! a sum that passes `COUNT_MAX` carries into it, a difference that goes below 0 borrows from it.

use paved::structure::tables::PLAN_COUNT;

/// The bits of a counter: 4,095 copies of a plan at most.
pub const COUNT_BITS: u8 = 12;
pub const COUNT_MAX: u16 = 0xfff;
/// The counters of a page: `floor(251 / COUNT_BITS)`.
pub const PER_PAGE: u8 = 20;
/// The pages of an inventory, from the tables' count of plans.
pub const PAGES: u8 = (PLAN_COUNT + PER_PAGE - 1) / PER_PAGE;

/// The even fields of a page, their counters' bits.
const EVEN: u256 = 0xfff000fff000fff000fff000fff000fff000fff000fff000fff000fff;
/// The odd fields of a page.
const ODD: u256 = 0xfff000fff000fff000fff000fff000fff000fff000fff000fff000fff000;
/// The bit above each even field, and above each odd one (the last at bit 240, still in a u256).
const EVEN_GUARDS: u256 = 0x1000001000001000001000001000001000001000001000001000001000;
const ODD_GUARDS: u256 = 0x1000001000001000001000001000001000001000001000001000001000000;
/// A guard bit brought down to its field's lowest bit.
const GUARD_TO_FIELD: u256 = 0x1000;
const COUNT_MASK: u256 = 0xfff;

/// The page of `plan` (1 to `PLAN_COUNT`) and the unit of its field (`2^(12 x field)`); `None`
/// for a code that is not a plan.
pub fn locate(plan: u8) -> Option<(u8, u256)> {
    if plan == 0 || plan > PLAN_COUNT {
        return None;
    }
    let index = plan - 1;
    Some((index / PER_PAGE, unit_of(index % PER_PAGE)))
}

/// `2^(12 x field)`, `field` 0 to 19.
fn unit_of(field: u8) -> u256 {
    match field {
        0 => 0x1,
        1 => 0x1000,
        2 => 0x1000000,
        3 => 0x1000000000,
        4 => 0x1000000000000,
        5 => 0x1000000000000000,
        6 => 0x1000000000000000000,
        7 => 0x1000000000000000000000,
        8 => 0x1000000000000000000000000,
        9 => 0x1000000000000000000000000000,
        10 => 0x1000000000000000000000000000000,
        11 => 0x1000000000000000000000000000000000,
        12 => 0x1000000000000000000000000000000000000,
        13 => 0x1000000000000000000000000000000000000000,
        14 => 0x1000000000000000000000000000000000000000000,
        15 => 0x1000000000000000000000000000000000000000000000,
        16 => 0x1000000000000000000000000000000000000000000000000,
        17 => 0x1000000000000000000000000000000000000000000000000000,
        18 => 0x1000000000000000000000000000000000000000000000000000000,
        _ => 0x1000000000000000000000000000000000000000000000000000000000,
    }
}

/// The counter at `unit` in `page`.
pub fn count_at(page: felt252, unit: u256) -> u16 {
    let word: u256 = page.into();
    ((word / unit) & COUNT_MASK).try_into().unwrap()
}

/// `n` copies at `unit`, as a page to add (`n` cut at `COUNT_MAX`).
pub fn copies(n: u16, unit: u256) -> u256 {
    let n = if n > COUNT_MAX {
        COUNT_MAX
    } else {
        n
    };
    n.into() * unit
}

/// `page` with every counter of `added` added, each stopped at `COUNT_MAX`: one pass for every
/// field. `added` holds counters of 12 bits (a page, or `copies`).
pub fn add(page: felt252, added: u256) -> felt252 {
    let word: u256 = page.into();
    let even = (word & EVEN) + (added & EVEN);
    let odd = (word & ODD) + (added & ODD);
    // A carry into a guard fills its field: guard / 2^12 x 0xfff is the field's 12 bits set.
    let even = (even & EVEN) | ((even & EVEN_GUARDS) / GUARD_TO_FIELD * COUNT_MASK);
    let odd = (odd & ODD) | ((odd & ODD_GUARDS) / GUARD_TO_FIELD * COUNT_MASK);
    (even | odd).try_into().unwrap()
}

/// Whether every counter of `held` is at least its counter in `asked`: one pass for every field.
/// A field that would go below 0 borrows its guard.
pub fn has_all(held: felt252, asked: felt252) -> bool {
    let held: u256 = held.into();
    let asked: u256 = asked.into();
    let even = ((held & EVEN) | EVEN_GUARDS) - (asked & EVEN);
    let odd = ((held & ODD) | ODD_GUARDS) - (asked & ODD);
    (even & EVEN_GUARDS) == EVEN_GUARDS && (odd & ODD_GUARDS) == ODD_GUARDS
}

/// The counters of the plans packed in `plans` (`count` bytes, low byte first, each a plan code)
/// that fall in `page`, as a page to add. A byte that is not a plan is skipped.
pub fn plans_in_page(mut plans: u64, count: u8, page: u8) -> u256 {
    let mut added: u256 = 0;
    let mut left = count;
    while left != 0 {
        let plan: u8 = (plans % 0x100).try_into().unwrap();
        plans /= 0x100;
        left -= 1;
        if let Some((at, unit)) = locate(plan) {
            if at == page {
                added += unit;
            }
        }
    }
    added
}
