//! The ration's pure rules (#1197, C5; `docs/architecture/expedition.md`, "On chain"): a week's
//! bag, the same for every board of the week, and a board's daily draw into its hand. Shared by
//! the boards of `Voyage` (the Expedition; the Masterpiece, #1198, with its own figures). game-core
//! holds the same functions (`expeditionChainBag`, `rationPicks` of `expedition.ts`), checked by
//! the parity fixture (`contracts/fixtures/expedition.json`).
//!
//! - **The bag**: the cards a board's objectives need, then cards of the simple deck (its 72 less
//!   the starter and the needs) kept by the selection sampling of the engine's deck
//!   (`types::deck::sample`) from the bag's seed, in plan code order: a card is its place there.
//!   One felt, a plan code every 5 bits from the low bits (at most 50 cards).
//! - **A draw** (`draw`): the rations due since the board's last day drawn come in, up to the
//!   hand's cap, and the rest is lost. Each card is picked from the bag's cards still to come with
//!   the engine's `draw_from_bitmap` on the draw's random word: the first picks fill the hand, the
//!   others are lost, as game-core's order of the week. The whole hand is in view.

use core::dict::{Felt252Dict, Felt252DictTrait};
use core::num::traits::Pow;
use paved::elements::decks::simple::DeckImpl as Simple;
use paved::helpers::packing::{halves, word};
use paved::helpers::random_deck::{bit_at, draw_from_bitmap, popcount};
use paved::types::deck::sample;

/// The plan codes a felt holds: 5 bits each.
pub const PLAN_BITS: u8 = 5;
/// The simple deck's starter, withdrawn from the bag (its index, 0-based: game-core's `starter`).
pub const STARTER_INDEX: u8 = 26;
/// The plan codes of the shipped plans: 1 to 19.
const PLAN_CODES: u8 = 20;
/// The cards of the low half of a packed bag (125 bits); the others are in the high half.
const LOW_CARDS: u8 = 25;
const MASK_5: u128 = 0x1f;

pub mod errors {
    pub const BAG_TOO_LARGE: felt252 = 'Ration: bag too large';
    pub const NOT_IN_HAND: felt252 = 'Ration: not in hand';
}

/// A board's ration: what it draws, holds and keeps.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Ration {
    /// The cards a day brings.
    pub daily: u8,
    /// The most cards a hand holds: the rest of a draw is lost.
    pub cap: u8,
    /// The days of a period: the bag holds `daily * days` cards.
    pub days: u8,
}

/// A board's hand: the last day drawn (`last`, the day plus 1, 0 before the first draw), the
/// cards held (`hand`, bit `c` for card `c` of the bag) and the cards gone from the bag (`gone`,
/// held, laid, discarded or lost).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Hand {
    pub last: u8,
    pub hand: u64,
    pub gone: u64,
}

/// The cards of a bag.
#[inline(always)]
pub fn bag_size(ration: Ration) -> u8 {
    ration.daily * ration.days
}

/// What a draw on `day` brings: the cards due since the last day drawn (at most those still in
/// the bag) and, of them, those the hand takes; the rest is lost. Nothing on a day already drawn.
pub fn due(ration: Ration, hand: Hand, day: u8) -> (u8, u8) {
    if day + 1 <= hand.last {
        return (0, 0);
    }
    let size = bag_size(ration);
    let last_day = if day >= ration.days {
        ration.days - 1
    } else {
        day
    };
    // [Compute] Days since the last draw (`last` is the day plus 1), the cards they bring
    let days: u16 = last_day.into() + 1 - hand.last.into();
    let left: u16 = size.into() - popcount(hand.gone.into()).try_into().unwrap();
    let mut due: u16 = days * ration.daily.into();
    if due > left {
        due = left;
    }
    let held: u16 = popcount(hand.hand.into()).try_into().unwrap();
    let room: u16 = ration.cap.into() - held;
    let drawn = if due < room {
        due
    } else {
        room
    };
    (drawn.try_into().unwrap(), (due - drawn).try_into().unwrap())
}

/// The draw of `day` from the random word `word`: the cards due, picked one by one from those
/// still in the bag (`draw_from_bitmap` on `word`: its hash takes the count left, so each pick has
/// its own), the first `drawn` into the hand, the others lost. Returns `(drawn, lost)`.
pub fn draw(ration: Ration, ref hand: Hand, day: u8, word: felt252) -> (u8, u8) {
    let (drawn, lost) = due(ration, hand, day);
    let size: u32 = bag_size(ration).into();
    let mut picked: u8 = 0;
    while picked != drawn + lost {
        let (card, _) = draw_from_bitmap(word, size, hand.gone.into());
        let bit: u64 = bit_at(card - 1).try_into().unwrap();
        hand.gone = hand.gone | bit;
        if picked < drawn {
            hand.hand = hand.hand | bit;
        }
        picked += 1;
    }
    let last_day = if day >= ration.days {
        ration.days - 1
    } else {
        day
    };
    if last_day + 1 > hand.last {
        hand.last = last_day + 1;
    }
    (drawn, lost)
}

/// The bit of card `card` of the hand, refused if not held.
pub fn held(hand: Hand, card: u8) -> u64 {
    assert(card < 64, errors::NOT_IN_HAND);
    let bit: u64 = bit_at(card).try_into().unwrap();
    assert(hand.hand & bit != 0, errors::NOT_IN_HAND);
    bit
}

/// The bag of `size` cards from `seed`: `needs` first withdrawn from the simple deck (the lowest
/// bit of each plan, after the starter's), then `size - needs` of the rest kept by the selection
/// sampling (`types::deck::sample`), every card in plan code order, packed 5 bits each.
pub fn bag(seed: felt252, needs: Span<u8>, size: u8) -> felt252 {
    assert(size <= 2 * LOW_CARDS, errors::BAG_TOO_LARGE);
    let total: u8 = Simple::total_count();
    let full: u128 = 2_u128.pow(total.into()) - 1;
    // [Compute] The counts of each plan code, the needs first, withdrawn from the deck
    let mut counts: Felt252Dict<u8> = Default::default();
    let mut tiles: u128 = bit_at(STARTER_INDEX);
    for need in needs {
        let indexes = Simple::indexes((*need).into());
        let mut found = false;
        for index in indexes.span() {
            // [Info] `plan(i)` reads index `i` of the deck, and the deck's bit `b` is its card
            // `b + 1`, `plan(b + 1)` (`Deck::tiles`): the bit of index `i` is `i - 1`
            let index = if *index == 0 {
                total - 1
            } else {
                *index - 1
            };
            let bit = bit_at(index);
            if !found && tiles & bit == 0 {
                tiles = tiles | bit;
                found = true;
            }
        }
        assert(found, errors::BAG_TOO_LARGE);
        counts.insert((*need).into(), counts.get((*need).into()) + 1);
    }
    // [Compute] The rest kept from the seed: `need` withdrawn of the free ones
    let free: u128 = total.into() - popcount(tiles).into();
    let keep: u128 = size.into() - needs.len().into();
    let tiles = sample(tiles, full, free, free - keep, seed);
    let mut index: u8 = 0;
    while index != total {
        if tiles & bit_at(index) == 0 {
            let plan: u8 = Simple::plan(index.into() + 1).into();
            counts.insert(plan.into(), counts.get(plan.into()) + 1);
        }
        index += 1;
    }
    // [Compute] In plan code order
    let mut codes: Array<u8> = array![];
    let mut code: u8 = 1;
    while code != PLAN_CODES {
        let mut count = counts.get(code.into());
        while count != 0 {
            codes.append(code);
            count -= 1;
        }
        code += 1;
    }
    pack(codes.span())
}

/// Plan codes packed as a bag, 5 bits each from the low bits: 25 cards a half (at most 50).
pub fn pack(codes: Span<u8>) -> felt252 {
    assert(codes.len() <= 2 * LOW_CARDS.into(), errors::BAG_TOO_LARGE);
    let mut low: u128 = 0;
    let mut high: u128 = 0;
    let mut card: u8 = 0;
    for code in codes {
        if card < LOW_CARDS {
            low += (*code).into() * bit_at(card * PLAN_BITS);
        } else {
            high += (*code).into() * bit_at((card - LOW_CARDS) * PLAN_BITS);
        }
        card += 1;
    }
    word(low, high)
}

/// The plan code of card `card` of a packed bag: one shift of its half.
pub fn plan_of(bag: felt252, card: u8) -> u8 {
    let (low, high) = halves(bag);
    let code = if card < LOW_CARDS {
        (low / bit_at(card * PLAN_BITS)) & MASK_5
    } else {
        (high / bit_at((card - LOW_CARDS) * PLAN_BITS)) & MASK_5
    };
    code.try_into().unwrap()
}
