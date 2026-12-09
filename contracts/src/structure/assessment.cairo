//! Scoring of roads, cities and wonders from their roots (phase P5, PR P5-4; D-18): step 4 of the
//! update algorithm, the arms that `GenericCount` and `WonderCount` held.
//!
//! D-18: a structure scores once, on the move that closes it (`open == 0`), with no character. Its
//! points are the formula of one character of power 1 and weight 1 (P-45). `Game::assess` reads
//! the root, checks that it is closed and not yet scored by the move, and calls these arms; scoring
//! writes no record.
//!
//! A6: the points of a road or a city are `structure_points(category, size, record)`, which can
//! read the structure's marks from its root (`record::marks_of`): today's rule ignores them; a
//! rule for a shield or an inn is one line there. The tests build with a test-only rule
//! (`cfg(test)`) that the test-only plan scores through.
//!
//! D-19: a structure's points go to its winner, the owner of the most of its tiles
//! (`owners.cairo`), the game's player in a game with one player. On a tie the winner is 0: no
//! points are added, `Scored` is emitted with player 0 and points 0, and the closure counters still
//! count the structure.

use paved::engine::{BOOST_CITIES, BOOST_ROADS};
use paved::events::{Event, Scored};
use paved::helpers::multiplier::compute_multiplier;
use paved::models::game::{Game, GameImpl};
use paved::store::{Store, StoreImpl};
#[cfg(test)]
use paved::structure::record::marks_of;
use paved::structure::record::size_of;
use paved::types::category::{Category, CategoryImpl};

/// Scores the closed road or city of root record `record` for `winner` (0 on a tie): points
/// `structure_points`, one `Scored`.
pub fn score_generic(
    ref game: Game, ref store: Store, record: u64, category: Category, winner: felt252,
) {
    let size: u32 = size_of(record).into();
    let points = if winner == 0 {
        0
    } else {
        let points = if game.boost == 0 {
            structure_points(category, size, record)
        } else {
            boosted_points(game.boost, category, size, record)
        };
        game.add_score(points);
        points
    };
    game.count_structure(size);

    // [Event] Structure scored
    store
        .emit(
            Event::Scored(
                Scored {
                    game_id: game.id, player_id: winner, category: category.into(), size, points,
                },
            ),
        );
}

/// The points of a closed road or city of `size` nodes and root record `record` (A6): `size x
/// base x bonus(size)`. Today's rule gives its marks (`record::marks_of(record)`) no point, so
/// the shipped build adds nothing: a shield's rule is one line here, `+ marks x n` for
/// `Category::City`.
#[cfg(not(test))]
#[inline(always)]
pub fn structure_points(category: Category, size: u32, _record: u64) -> u32 {
    base_points(category, size)
}

/// The test build's rule (it ships nowhere): each marked area of a closed city (the shield of the
/// test-only plan) adds the city's base points.
#[cfg(test)]
pub fn structure_points(category: Category, size: u32, record: u64) -> u32 {
    let points = base_points(category, size);
    let marks: u32 = marks_of(record).into();
    if marks == 0 || category != Category::City {
        return points;
    }
    points + marks * category.base_points()
}

/// The points of a closed road or city in a game with a boost (#1193, a Joust's; game-core's
/// `EngineConfig.boost`): `BOOST_ROADS`, a road on the city's base points; `BOOST_CITIES`, a city's
/// base points doubled; the marks' points (`structure_points` less the base) as in any game.
fn boosted_points(boost: u8, category: Category, size: u32, record: u64) -> u32 {
    let base = base_points(category, size);
    let marks = structure_points(category, size, record) - base;
    if boost == BOOST_ROADS && category == Category::Road {
        return base_points(Category::City, size) + marks;
    }
    if boost == BOOST_CITIES && category == Category::City {
        return 2 * base + marks;
    }
    base + marks
}

/// `size x base x bonus(size)`.
#[inline(always)]
fn base_points(category: Category, size: u32) -> u32 {
    let (num, den) = compute_multiplier(size);
    size * category.base_points() * num / den
}

/// Scores a wonder whose 8 surrounding positions are taken for `winner` (0 on a tie): points
/// `base`, `Scored` with size 0.
pub fn score_wonder(ref game: Game, ref store: Store, winner: felt252) {
    let points = if winner == 0 {
        0
    } else {
        let points = Category::Wonder.base_points();
        game.add_score(points);
        points
    };
    game.count_wonder();

    // [Event] Wonder scored (a wonder has no size)
    store
        .emit(
            Event::Scored(
                Scored {
                    game_id: game.id,
                    player_id: winner,
                    category: Category::Wonder.into(),
                    size: 0,
                    points,
                },
            ),
        );
}
