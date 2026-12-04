//! The context of a seeded game (#1193, `docs/architecture/contracts-v2.md`, section 17): the
//! feature that runs it, its period and its round, packed in 48 bits of a `u64`. A context is what
//! the games of one deck share: the Puzzle and its UTC day, the Joust and its day (its week and
//! the day of its joust: `period` the week, `sub` the day), the Tournament and its round. `Trial`
//! keeps it in each game's `GameConfig` (`Game.context`), with the boost of its kind (`boost_of`).
//!
//! Its deck seed is Poseidon(kind, period, sub, secret), the secret a VRF word drawn by the
//! context's first start and written once: no deck is known before its context's first game.

use core::hash::HashStateTrait;
use core::poseidon::PoseidonTrait;
use paved::engine::{BOOST_CITIES, BOOST_NONE, BOOST_ROADS};
use paved::schedule::clock::variant;

/// The kinds of a context: which organiser admits and records its games.
pub const KIND_PUZZLE: u8 = 1;
pub const KIND_JOUST: u8 = 2;
pub const KIND_TOURNAMENT: u8 = 3;
/// The highest kind a context may name.
pub const KIND_COUNT: u8 = 3;

const TWO_POW_8: u64 = 0x100;
const TWO_POW_40: u64 = 0x10000000000;

pub mod errors {
    pub const UNKNOWN_KIND: felt252 = 'Trial: unknown kind';
}

/// A context unpacked: `kind` (1 to `KIND_COUNT`), `period` (the Puzzle's day, `t / 86400`), `sub`
/// (a round of the period, 0 for a feature with none).
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Context {
    pub kind: u8,
    pub period: u32,
    pub sub: u8,
}

/// Layout: `kind` [0, 8) · `period` [8, 40) · `sub` [40, 48).
pub fn pack(context: Context) -> u64 {
    context.kind.into() + context.period.into() * TWO_POW_8 + context.sub.into() * TWO_POW_40
}

/// The context of a packed word; reverts on a kind no organiser serves (0 included) and on bits
/// above the 48.
pub fn unpack(word: u64) -> Context {
    let kind: u8 = (word % TWO_POW_8).try_into().unwrap();
    assert(kind != 0 && kind <= KIND_COUNT, errors::UNKNOWN_KIND);
    let period: u32 = ((word / TWO_POW_8) % 0x100000000).try_into().unwrap();
    let sub: u8 = (word / TWO_POW_40).try_into().unwrap();
    Context { kind, period, sub }
}

/// The deck seed of `context`: Poseidon of its three fields and the secret of its first start.
pub fn deck_seed(context: Context, secret: felt252) -> felt252 {
    PoseidonTrait::new()
        .update(context.kind.into())
        .update(context.period.into())
        .update(context.sub.into())
        .update(secret)
        .finalize()
}

/// The structure a context's games double (`paved::engine::BOOST_*`), a parameter of its kind: a
/// Joust's week doubles roads and cities in turn (game-core's `joustBoostOf(week)`: roads in an
/// even week), every other kind none.
pub fn boost_of(context: Context) -> u8 {
    if context.kind != KIND_JOUST {
        return BOOST_NONE;
    }
    if variant(context.period, 2) == 0 {
        BOOST_ROADS
    } else {
        BOOST_CITIES
    }
}

#[cfg(test)]
mod tests {
    use paved::engine::{BOOST_CITIES, BOOST_NONE, BOOST_ROADS};
    use super::{
        Context, KIND_JOUST, KIND_PUZZLE, KIND_TOURNAMENT, boost_of, deck_seed, pack, unpack,
    };

    #[test]
    fn test_only_a_joust_has_a_boost_roads_and_cities_in_turn() {
        assert_eq!(boost_of(Context { kind: KIND_PUZZLE, period: 2_978, sub: 0 }), BOOST_NONE);
        assert_eq!(boost_of(Context { kind: KIND_TOURNAMENT, period: 2_978, sub: 1 }), BOOST_NONE);
        assert_eq!(boost_of(Context { kind: KIND_JOUST, period: 2_978, sub: 0 }), BOOST_ROADS);
        assert_eq!(boost_of(Context { kind: KIND_JOUST, period: 2_979, sub: 2 }), BOOST_CITIES);
    }

    #[test]
    fn test_context_round_trips() {
        let context = Context { kind: KIND_TOURNAMENT, period: 0xffffffff, sub: 0xff };
        assert_eq!(unpack(pack(context)), context);
        assert_eq!(pack(Context { kind: KIND_PUZZLE, period: 20_400, sub: 0 }), 1 + 20_400 * 256);
    }

    #[test]
    #[should_panic(expected: 'Trial: unknown kind')]
    fn test_context_refuses_kind_zero() {
        unpack(20_400 * 256);
    }

    #[test]
    #[should_panic(expected: 'Trial: unknown kind')]
    fn test_context_refuses_an_unknown_kind() {
        unpack(4);
    }

    #[test]
    #[should_panic]
    fn test_context_refuses_bits_above_48() {
        unpack(1 + 0x1000000000000);
    }

    #[test]
    fn test_deck_seed_changes_with_each_field() {
        let context = Context { kind: KIND_PUZZLE, period: 20_400, sub: 0 };
        let seed = deck_seed(context, 'SECRET');
        assert(seed != deck_seed(Context { period: 20_401, ..context }, 'SECRET'), 'period');
        assert(seed != deck_seed(Context { kind: 2, ..context }, 'SECRET'), 'kind');
        assert(seed != deck_seed(Context { sub: 1, ..context }, 'SECRET'), 'sub');
        assert(seed != deck_seed(context, 'OTHER'), 'secret');
    }
}
