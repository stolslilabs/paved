//! The attack of PvP v2 (#1190, B6; `docs/architecture/pvp-attacks.md`), as game-core's
//! `rules/attack.ts`: the deck of ceil(1.15 x S) tiles from one random, the stars at 80 / 90 / 100
//! %
//! of the village's score, and the spoils of the stars (`rules/xp.ts`, `rules/chests.ts`). Pure: no
//! storage. Tested against game-core by `contracts/fixtures/attack.json`.

use core::dict::{Felt252Dict, Felt252DictTrait};
use core::poseidon::poseidon_hash_span;
use paved::chests::rules::{BASE_DECK_CARDS, copies, felt_mod, pvp_rank};
use paved::level::curve::{XP_ATTACK, attack_xp};
use paved::ports::spoils::Spoils;

/// The deck is `DECK_PERCENT` % of the defender's slots, rounded up (X = 15 %, #732 open point 1;
/// game-core's `ATTACK_DECK_PERCENT`).
pub const DECK_PERCENT: u32 = 115;
/// The tiles the attacker sees: the one in hand and the next two (`ATTACK_VIEW`).
pub const VIEW: u8 = 3;
/// The star marks, in whole percent of the village's score (`ATTACK_STAR_PERCENTS`).
pub const ONE_STAR_PERCENT: u64 = 80;
pub const TWO_STARS_PERCENT: u64 = 90;
pub const THREE_STARS_PERCENT: u64 = 100;
/// The random's kinds: the extras' draws and the order's (game-core's `EXTRA`, `ORDER`).
pub const EXTRA: felt252 = 'EXTRA';
pub const ORDER: felt252 = 'ORDER';
/// The most tiles a deck holds: an NPC level's whole deck (72) with a margin, within a byte.
pub const MAX_DECK: u32 = 99;

/// No attack yet.
pub const STATUS_NONE: u8 = 0;
/// An attack in progress: a tile in hand.
pub const STATUS_OPEN: u8 = 1;
/// Ended by its last move, settled at its stars.
pub const STATUS_FINISHED: u8 = 2;
/// Ended at 0 stars by the attacker (`surrender`).
pub const STATUS_SURRENDERED: u8 = 3;
/// Not played: the drawn opponent could not be attacked (no layout saved, an NPC with no level);
/// its match was cancelled, nothing moved.
pub const STATUS_SKIPPED: u8 = 4;

/// The deck of an attack on a village of `slots` slots: ceil(1.15 x S) (`attackDeckSize`).
pub fn deck_size(slots: u8) -> u32 {
    (DECK_PERCENT * slots.into() + 99) / 100
}

/// The plan code of the base deck's card `card` (0 to 71): the cards are in the order of the
/// plans' codes, `copies(plan)` each (`basePlanOfCard`).
pub fn base_plan_of_card(card: u8) -> u8 {
    let mut at = card;
    let mut plan: u8 = 1;
    loop {
        let held = copies(plan);
        if at < held {
            break plan;
        }
        at -= held;
        plan += 1;
    }
}

/// The plan a random draws from the base deck's odds: its card `random % 72` (`basePlanOf`).
pub fn base_plan_of(random: felt252) -> u8 {
    base_plan_of_card(felt_mod(random, BASE_DECK_CARDS.into()).try_into().unwrap())
}

/// Poseidon of `random`, a kind and an index, the sponge game-core's `poseidon(random, kind, i)`.
fn hash3(random: felt252, kind: felt252, index: u32) -> felt252 {
    poseidon_hash_span(array![random, kind, index.into()].span())
}

/// An attack's deck, in draw order (`attackDeck`): the defender's `plans`, then extras drawn from
/// the base deck (`base_plan_of(Poseidon(random, 'EXTRA', i))`) up to `deck_size(slots)`, then
/// shuffled by Fisher-Yates from the end (`j = Poseidon(random, 'ORDER', i) % (i + 1)`). A deck is
/// never smaller than `plans`. At most `MAX_DECK` tiles (`'Attack: deck too large'`).
pub fn deck(plans: Span<u8>, slots: u8, random: felt252) -> Array<u8> {
    let placed = plans.len();
    let wanted = deck_size(slots);
    let size = if wanted > placed {
        wanted
    } else {
        placed
    };
    assert(size <= MAX_DECK, super::errors::DECK_TOO_LARGE);
    let mut cards: Felt252Dict<u8> = Default::default();
    let mut index: u32 = 0;
    for plan in plans {
        cards.insert(index.into(), *plan);
        index += 1;
    }
    let mut extra: u32 = 0;
    while index != size {
        cards.insert(index.into(), base_plan_of(hash3(random, EXTRA, extra)));
        index += 1;
        extra += 1;
    }
    let mut i = size;
    while i > 1 {
        i -= 1;
        let j: felt252 = felt_mod(hash3(random, ORDER, i), (i + 1).into()).into();
        let at_i = cards.get(i.into());
        let at_j = cards.get(j);
        cards.insert(i.into(), at_j);
        cards.insert(j, at_i);
    }
    let mut out: Array<u8> = array![];
    let mut k: u32 = 0;
    while k != size {
        out.append(cards.get(k.into()));
        k += 1;
    }
    out
}

/// The stars an attack's `score` earns against the village's `target` (`attackStars`): 0 for a
/// score of 0, else the marks reached among 80, 90 and 100 % (`score x 100 >= p x target`).
pub fn stars(score: u32, target: u32) -> u8 {
    if score == 0 {
        return 0;
    }
    let reached: u64 = score.into() * 100;
    let target: u64 = target.into();
    if reached >= target * THREE_STARS_PERCENT {
        3
    } else if reached >= target * TWO_STARS_PERCENT {
        2
    } else if reached >= target * ONE_STAR_PERCENT {
        1
    } else {
        0
    }
}

/// What an attack with `stars` gives its attacker (`Spoils`): the XP of the stars (0, 5, 10, 20),
/// the chest of the stars (none, basic, rare, epic) and the attacker's `league` (the chest's chance
/// of Cobbles). A 0-star attack gives nothing (`Spoils` all zero).
pub fn spoils(stars: u8, league: u8) -> Spoils {
    if stars == 0 {
        return Default::default();
    }
    Spoils { xp: attack_xp(stars), chest: pvp_rank(stars), source: XP_ATTACK, league, cobbles: 0 }
}
