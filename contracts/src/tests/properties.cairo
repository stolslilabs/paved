//! Tile properties beyond the nine letters (#1184, A6; `docs/architecture/tile-properties.md`).
//!
//! The test build carries a plan that ships nowhere, `tables::TEST_PLAN` (code 20, `VFFFVFCFV`):
//! the layout of `RFFFRFCFR` whose road is a river and whose city carries a shield, and a scoring
//! rule that ships nowhere either (`assessment::structure_points` under `cfg(test)`): each shield
//! of a closed city adds the city's base points (200).
//!
//! snforge compiles the classes a test deploys without `cfg(test)`: a deployed `Challenge` knows
//! no plan 20 (so the gas scenarios measure the shipped code). The engine's own code runs here
//! instead, in the storage of a spawned Challenge game (`interact_with_state`): `engine::replay`,
//! the move loop that Story, Arena and Village replay on chain (fit check, placement, assessment,
//! flush), one move at a time, and `Store::set_tile` for the written tiles.
//!
//! - it places: its city cap closes the starter's city, whose record counts the shield (1 mark),
//!   and the city scores `2 x 200 x bonus(2)` + 200 = 419 + 200;
//! - it matches: a river edge fits a river edge, and never a road (`Tile: cannot place`);
//! - it merges its marks: two shielded caps written into storage, one on each side of a city
//!   corridor `CFFFCFFFC`; the corridor joins the two roots, whose marks add up (2), and the city
//!   of 3 scores `3 x 200 x bonus(3)` + 2 x 200 = 643 + 400.
//!
//! `property_steps` are the steps of `packages/game-core/__tests__/fixtures/tile-properties.json`,
//! which `tile-properties.test.ts` replays on the off-chain engine with the same plan and rule;
//! that test also reads this function back and checks that the two lists are equal.

use paved::engine::{Board, BoardTile, ReplayMove, replay};
use paved::models::index::Tile;
use paved::models::tile::CENTER;
use paved::store::{StoreImpl, StoreTrait};
use paved::structure::tables;
use paved::tests::setup::setup;
use paved::types::mode::Mode;
use snforge_std::interact_with_state;

/// A step of the fixture.
#[derive(Copy, Drop)]
enum Step {
    /// `(id, code, orientation, x, y)`: a placed tile written into storage, without a build.
    Write: (u32, u8, u8, i32, i32),
    /// `(code, orientation, x, y, points, score)`: a build of `code` forced into the hand.
    Build: (u8, u8, i32, i32, u32, u32),
    /// `(code, orientation, x, y, reason)`: a build that reverts.
    Refused: (u8, u8, i32, i32, felt252),
}

fn write(id: u32, code: u8, o: u8, x: i32, y: i32) -> Step {
    Step::Write((id, code, o, x, y))
}

fn build(code: u8, o: u8, x: i32, y: i32, points: u32, score: u32) -> Step {
    Step::Build((code, o, x, y, points, score))
}

fn refused(code: u8, o: u8, x: i32, y: i32, reason: felt252) -> Step {
    Step::Refused((code, o, x, y, reason))
}

/// The steps of `tile-properties.json`, in order, on one game whose starter (`RFFFRFCFR` facing
/// South at (0, 0)) has its city to the north and its road from west to east: `write(id, code,
/// orientation, x, y)`, `build(code, orientation, x, y, points, score)`, `refused(code,
/// orientation, x, y, reason)`, coordinates relative to the starter (`tile-properties.test.ts`
/// reads these calls back from this function).
fn property_steps() -> Array<Step> {
    array![
        build(20, 1, 0, 1, 619, 619), refused(20, 1, 1, 0, 'Tile: cannot place'),
        refused(20, 2, 1, 0, 'Tile: cannot place'), build(20, 1, 1, 1, 0, 619),
        write(90, 20, 4, 4, 0), write(91, 20, 2, 6, 0), build(4, 1, 5, 0, 1043, 1662),
    ]
}
// End of property_steps

fn at(d: i32) -> u32 {
    if d >= 0 {
        CENTER + d.try_into().unwrap()
    } else {
        CENTER - (-d).try_into().unwrap()
    }
}

/// Plays the steps on a spawned Challenge game, in its storage, with the engine's code; stops
/// before the refusal `refusal` (1 for the first) and plays it, which reverts (0: plays every step
/// and skips the refusals, which the `should_panic` tests play).
fn play(refusal: u32) {
    let (store, _, context) = setup::spawn_game(Mode::Challenge);
    let game_id = context.game_id;
    interact_with_state(
        store.contract,
        || {
            let s = StoreImpl::new();
            let mut refused_count: u32 = 0;
            let mut score: u32 = s.game(game_id).score;
            for step in property_steps() {
                match step {
                    Step::Write((
                        id, code, o, x, y,
                    )) => {
                        s
                            .set_tile(
                                Tile {
                                    game_id,
                                    id,
                                    plan: code,
                                    orientation: o,
                                    x: at(x),
                                    y: at(y),
                                    owner: 0,
                                },
                            );
                    },
                    Step::Build((
                        code, o, x, y, points, expected,
                    )) => {
                        let played = replay(board(game_id), moves(code, o, x, y));
                        assert_eq!(played.score - score, points);
                        assert_eq!(played.score, expected);
                        score = played.score;
                    },
                    Step::Refused((
                        code, o, x, y, _,
                    )) => {
                        refused_count += 1;
                        if refused_count == refusal {
                            replay(board(game_id), moves(code, o, x, y));
                        }
                    },
                }
            }
        },
    );
}

/// The board of the spawned game: read as it is, every move checked and fitted, its state kept.
fn board(game_id: u32) -> Board {
    let none = BoardTile { plan: 0, orientation: 0, x: 0, y: 0 };
    Board {
        game_id,
        player_id: 0,
        tile_limit: 0,
        starter: none,
        placed: array![].span(),
        checked: true,
        fits: true,
        kept: true,
    }
}

fn moves(code: u8, o: u8, x: i32, y: i32) -> Span<ReplayMove> {
    array![ReplayMove { plan: code, discard: false, orientation: o, x: at(x), y: at(y) }].span()
}

#[test]
fn test_properties_the_test_plan_places_matches_merges_and_scores() {
    play(0);
}

#[test]
#[should_panic(expected: 'Tile: cannot place')]
fn test_properties_a_river_never_fits_a_road() {
    play(1);
}

#[test]
#[should_panic(expected: 'Tile: cannot place')]
fn test_properties_a_river_never_fits_a_road_turned() {
    play(2);
}

/// The test plan's code is the one the fixture uses.
#[test]
fn test_properties_the_fixture_names_the_test_plan() {
    assert_eq!(tables::TEST_PLAN, 20);
}
