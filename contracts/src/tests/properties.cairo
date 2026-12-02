//! Tile properties beyond the nine letters (#1184, A6; `docs/architecture/tile-properties.md`).
//!
//! The test build carries a plan that ships nowhere, `tables::TEST_PLAN` (code 20, `VFFFVFCFV`):
//! the layout of `RFFFRFCFR` whose road is a river and whose city carries a shield, and a scoring
//! rule that ships nowhere either (`assessment::structure_points` under `cfg(test)`): each shield
//! of a closed city adds the city's base points (200). The game here plays it through
//! `Challenge.build` on the real structure state:
//!
//! - it places: its city cap closes the starter's city, whose record counts the shield (1 mark),
//!   and the city scores `2 x 200 x bonus(2)` + 200 = 419 + 200;
//! - it matches: a river edge fits a river edge, and never a road (`Tile: cannot place`);
//! - it merges its marks: two shielded caps written into storage (`Store::set_tile`), one on each
//!   side of a city corridor `CFFFCFFFC`; the corridor joins the two roots, whose marks add up
//!   (2), and the city of 3 scores `3 x 200 x bonus(3)` + 2 x 200 = 643 + 400.
//!
//! `property_steps` are the steps of `packages/game-core/__tests__/fixtures/tile-properties.json`,
//! which `tile-properties.test.ts` replays on the off-chain engine with the same plan and rule;
//! that test also reads this function back and checks that the two lists are equal.

use paved::models::index::Tile;
use paved::models::tile::CENTER;
use paved::structure::tables;
use paved::systems::challenge::{IChallengeSafeDispatcher, IChallengeSafeDispatcherTrait};
use paved::tests::setup::setup;
use paved::tests::setup::setup::{
    IChallengeDispatcherTrait, TestChallenge, TestStore, TestStoreTrait, next_tx,
};
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;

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

/// Puts `code` in the hand of the game's builder.
fn force(store: TestStore, game_id: u32, player_id: felt252, code: u8) {
    let game = store.game(game_id);
    let builder = store.builder(game, player_id);
    let mut tile = store.tile(game, builder.tile_id);
    tile.plan = code;
    store.set_tile(tile);
}

#[test]
#[feature("safe_dispatcher")]
fn test_properties_the_test_plan_places_matches_merges_and_scores() {
    let (store, systems, context) = setup::spawn_game(Mode::Challenge);
    let challenge: TestChallenge = systems.challenge;
    let game_id = context.game_id;
    let player_id = context.player_id;
    for step in property_steps() {
        match step {
            Step::Write((
                id, code, o, x, y,
            )) => {
                store
                    .set_tile(
                        Tile {
                            game_id, id, plan: code, orientation: o, x: at(x), y: at(y), owner: 0,
                        },
                    );
            },
            Step::Build((
                code, o, x, y, points, score,
            )) => {
                let before = store.game(game_id).score;
                force(store, game_id, player_id, code);
                challenge.build(game_id, o.into(), at(x), at(y));
                let after = store.game(game_id).score;
                assert_eq!(after - before, points);
                assert_eq!(after, score);
            },
            Step::Refused((
                code, o, x, y, reason,
            )) => {
                force(store, game_id, player_id, code);
                next_tx();
                let safe = IChallengeSafeDispatcher {
                    contract_address: challenge.contract_address,
                };
                let orientation: Orientation = o.into();
                match safe.build(game_id, orientation, at(x), at(y)) {
                    Result::Ok(_) => panic!("a refused step was built"),
                    Result::Err(e) => assert_eq!(*e.at(0), reason),
                }
                next_tx();
            },
        }
    }
}

/// The test plan's code is the one the fixture uses.
#[test]
fn test_properties_the_fixture_names_the_test_plan() {
    assert_eq!(tables::TEST_PLAN, 20);
}
