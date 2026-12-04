//! Story mode on chain (`systems/story.cairo`, `docs/architecture/story-mode.md`): the owner's
//! campaigns and levels, the runs a player submits, the stars and their spoils granted by `Account`
//! (#1192, B8: 5 XP per new star, the level's chest on its first 3 stars, one call, no Cobbles).
//!
//! The levels of campaign 1 are three of the Tutorial plan (`docs/client/story-mode.md`): level 1
//! "First stone" (best 321), level 4 "The price of a discard" (788, with a discard) and level 10
//! "The monastery" (900, five tiles placed before the first draw), each replayed on its best line.
//! Campaign 2 has one level of 38 tiles (the Simple deck's played count) and campaign 3 one of the
//! whole deck (72 tiles): their decks and lines come from the client engine
//! (`packages/game-core/src/engine/game.ts`, deck `story`), a greedy line on a Simple draw and on a
//! shuffle of the base deck, and the score each line gets there is the one asserted here (a parity
//! check of the two engines on long decks).

use core::testing::get_available_gas;
// `Story`'s events are `CampaignsComponent`'s since #1211, emitted flat: same names, keys and data
use paved::components::campaigns::CampaignsComponent::Event as StoryEvent;
use paved::components::chest::ChestComponent::{ChestGranted, Event as ChestEvent};
use paved::components::level::LevelComponent::{Event as LevelEvent, XpGained};
use paved::constants::CENTER;
use paved::engine::{IEngineHostDispatcher, IEngineHostDispatcherTrait};
use paved::systems::account::{
    IAccountChestsDispatcher, IAccountChestsDispatcherTrait, IAccountDispatcher,
    IAccountDispatcherTrait,
};
use paved::systems::missions::IMissionsDispatcher;
use paved::systems::story::Story::RunSubmitted;
use paved::systems::story::{
    IStoryAccountDispatcher, IStoryAccountDispatcherTrait, IStoryDispatcher, IStoryDispatcherTrait,
    StoryCampaign, StoryMove, StoryTile, every_level_at, run_spoils, star_unit, stars_at, stars_of,
};
use paved::tests::ledger::{account_of, deploy_ledger};
use paved::tests::setup::setup::engine_class;
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, spy_events,
    start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

// Ceiling of the L2 gas of one `submit_run` of the 38-tile level (`test_story_gas_submit_38`), on
// the test profile: the figure measured on the VPS (160,534,980) + 5 %, rounded up.
pub const CEILING_SUBMIT_38: u128 = 168561729;

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn PLAYER() -> ContractAddress {
    'PLAYER'.try_into().unwrap()
}

fn ANYONE() -> ContractAddress {
    'ANYONE'.try_into().unwrap()
}

#[derive(Copy, Drop)]
struct World {
    story: IStoryDispatcher,
    setup: IMissionsDispatcher,
    account: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

/// `Missions` and its `Account`, and `Story` wired to the `Account`, one of its reporters
/// (#1192); no campaign yet.
fn world() -> World {
    let (setup, account) = deploy_ledger();
    let story = deploy("Story", array![OWNER().into(), account.into(), engine_class()]);
    let world = World {
        story: IStoryDispatcher { contract_address: story },
        setup: IMissionsDispatcher { contract_address: setup },
        account,
    };
    reporter(world, true);
    world
}

/// Allows or revokes `Story` as a reporter of `Account`, as its owner.
fn reporter(world: World, allowed: bool) {
    start_cheat_caller_address(world.account, OWNER());
    IAccountDispatcher { contract_address: world.account }
        .set_reporter(world.story.contract_address, allowed);
    stop_cheat_caller_address(world.account);
}

/// A coordinate relative to the starter, as the client plan writes them, in the game's.
pub fn at(d: i32) -> u32 {
    if d >= 0 {
        CENTER + d.try_into().unwrap()
    } else {
        CENTER - (-d).try_into().unwrap()
    }
}

/// The moves of a line written `(orientation, dx, dy)`, orientation 0 for a discard, as the client
/// sends them: `discard` set and zeros for a discard, the game's coordinates for a build.
fn moves(line: Array<(u8, i32, i32)>) -> Span<StoryMove> {
    let mut moves: Array<StoryMove> = array![];
    for (o, x, y) in line {
        if o == 0 {
            moves.append(StoryMove { discard: true, orientation: 0, x: 0, y: 0 });
        } else {
            moves.append(StoryMove { discard: false, orientation: o, x: at(x), y: at(y) });
        }
    }
    moves.span()
}

pub fn starter() -> StoryTile {
    // `RFFFRFCFR` facing South at the centre
    StoryTile { plan: 9, orientation: 3, x: CENTER, y: CENTER }
}

fn tile(plan: u8, o: u8, x: i32, y: i32) -> StoryTile {
    StoryTile { plan, orientation: o, x: at(x), y: at(y) }
}

// Plan codes (`types/plan.cairo`): 1 CCCCCCCCC, 3 CCCCCFRFC, 5 FFCFFFCFF, 7 FFFFCCCFF,
// 13 RFRFFFFFR, 14 RFRFRFCFF, 17 SFRFRFRFR, 18 WFFFFFFFF. Orientations: 1 North, 2 East,
// 3 South, 4 West.

/// Tutorial level 1, "First stone": a road of 3 closed by two crossroads, 321.
pub fn first_stone() -> (Array<u8>, Array<(u8, i32, i32)>) {
    (array![17, 17], array![(1, 1, 0), (1, -1, 0)])
}

/// Tutorial level 4, "The price of a discard": two cities of 2, one discard, 788.
pub fn price_of_a_discard() -> (Array<u8>, Array<(u8, i32, i32)>) {
    (array![5, 1, 14, 17], array![(1, 0, 1), (0, 0, 0), (1, 0, 2), (1, 1, 0)])
}

/// Tutorial level 10, "The monastery": the wonder and four neighbours placed; 900.
pub fn monastery() -> (Array<u8>, Array<StoryTile>, Array<(u8, i32, i32)>) {
    (
        array![5, 13, 3],
        array![
            tile(18, 1, 0, -1), tile(13, 2, -1, 0), tile(14, 4, 1, 0), tile(7, 2, -1, -1),
            tile(7, 1, 1, -1),
        ],
        array![(1, -1, -2), (3, 0, -2), (2, 1, -2)],
    )
}

/// deck_38: 37 drawn tiles after the starter, 36 built and 1 discarded; 5629 points.
pub fn deck_38_plans() -> Array<u8> {
    array![
        14, 9, 8, 1, 13, 7, 10, 13, 15, 13, 18, 16, 7, 2, 13, 7, 12, 12, 10, 12, 10, 15, 10, 16, 13,
        3, 16, 4, 10, 2, 17, 5, 13, 11, 4, 9, 5,
    ]
}

pub fn deck_38_moves() -> Array<(u8, i32, i32)> {
    array![
        (1, 0, 1), (1, 1, 0), (3, 1, -1), (0, 0, 0), (4, 0, -1), (2, -1, 1), (2, 0, 2), (1, 1, 1),
        (3, -1, 0), (1, 2, 0), (1, 2, -1), (2, 2, 1), (1, 1, -2), (1, -2, 1), (1, 0, -2),
        (3, -1, 2), (2, -1, -1), (4, -2, -1), (2, 0, 3), (3, 1, 2), (1, -2, 0), (1, -3, 0),
        (2, 3, 0), (3, -1, -2), (2, 3, -1), (1, -3, 1), (3, 2, 2), (1, 2, -2), (1, 0, -3),
        (3, 3, -2), (1, 0, 4), (1, 1, 3), (4, 3, 1), (4, 1, -3), (1, 2, -3), (3, -3, -1),
        (1, -1, 3),
    ]
}

/// deck_72: 71 drawn tiles after the starter, 71 built and 0 discarded; 16546 points.
pub fn deck_72_plans() -> Array<u8> {
    array![
        3, 10, 7, 13, 8, 5, 2, 9, 7, 16, 18, 10, 3, 9, 15, 8, 8, 13, 6, 10, 13, 3, 7, 10, 16, 11,
        13, 12, 11, 13, 4, 13, 13, 19, 7, 11, 10, 6, 13, 18, 15, 5, 8, 8, 11, 10, 15, 14, 11, 19,
        14, 10, 18, 16, 12, 16, 18, 2, 17, 7, 5, 9, 4, 1, 2, 10, 13, 4, 14, 12, 2,
    ]
}

pub fn deck_72_moves() -> Array<(u8, i32, i32)> {
    array![
        (2, 0, 1), (1, 1, 0), (1, 0, -1), (2, -1, 0), (1, 0, 2), (2, 1, 1), (3, 1, -1), (2, 2, 1),
        (3, 0, -2), (2, -1, 1), (1, -1, -1), (2, -2, 0), (1, 2, -1), (3, 0, 3), (1, 2, 0),
        (1, 0, 4), (3, 1, 2), (4, -1, 2), (2, 1, -2), (2, 2, 2), (2, 3, 1), (3, 2, -2), (1, 0, -3),
        (2, -2, 1), (2, 2, 3), (2, 3, -1), (1, -2, -1), (1, 1, 3), (3, -2, 2), (1, -3, 0),
        (1, -1, -2), (2, -1, 3), (4, 3, 0), (3, -3, -1), (1, -2, -2), (1, 4, 1), (1, 0, 5),
        (4, 1, -3), (3, 1, 4), (1, -1, -3), (3, 0, -4), (1, 2, -3), (3, 2, -4), (1, -2, 3),
        (3, 3, -2), (2, -1, 4), (4, -3, 2), (3, -2, -3), (4, 2, 4), (1, 4, -1), (3, 1, -4),
        (2, 3, 2), (1, -3, -2), (2, -1, 5), (4, 3, 3), (2, 4, 2), (1, -4, -1), (1, 5, 1),
        (1, 1, -5), (4, 4, 0), (2, 0, 6), (4, -1, 6), (1, 5, 0), (1, 2, 5), (2, 3, -4), (2, -3, 1),
        (2, 0, -5), (1, 3, 4), (2, 4, 3), (2, 1, 6), (1, 3, 5),
    ]
}

/// Campaign 1: three Tutorial levels (their chests basic, rare, epic); campaign 2: the 38-tile
/// level, open once every level of campaign 1 is finished (`unlock_stars` 1, the client's rule);
/// campaign 3: the whole deck (open to all: `unlock_stars` 0).
fn campaigns(world: World) {
    let story = world.story;
    start_cheat_caller_address(story.contract_address, OWNER());
    story.set_campaign(1, 3, 2);
    let (plans, _) = first_stone();
    story.set_level(1, 1, plans.span(), starter(), array![].span(), 321);
    let (plans, _) = price_of_a_discard();
    story.set_level(1, 2, plans.span(), starter(), array![].span(), 788);
    let (plans, placed, _) = monastery();
    story.set_level(1, 3, plans.span(), starter(), placed.span(), 900);
    story.set_campaign(2, 1, 1);
    story.set_level(2, 1, deck_38_plans().span(), starter(), array![].span(), 5629);
    story.set_campaign(3, 1, 0);
    story.set_level(3, 1, deck_72_plans().span(), starter(), array![].span(), 16546);
    stop_cheat_caller_address(story.contract_address);
}

fn submit(
    world: World,
    player: ContractAddress,
    campaign_id: u8,
    level_id: u8,
    line: Array<(u8, i32, i32)>,
) -> u8 {
    start_cheat_caller_address(world.story.contract_address, player);
    let stars = world.story.submit_run(campaign_id, level_id, moves(line));
    stop_cheat_caller_address(world.story.contract_address);
    stars
}

fn xp(world: World, player: ContractAddress) -> u32 {
    account_of(world.setup.contract_address, player.into()).xp
}

fn cobbles(world: World, player: ContractAddress) -> u64 {
    account_of(world.setup.contract_address, player.into()).cobbles
}

/// The chests `player` holds pending in `Account`.
fn chests(world: World, player: ContractAddress) -> u8 {
    IAccountChestsDispatcher { contract_address: world.account }.chests(player.into()).count
}

fn set_target(world: World, target: u32) {
    let (plans, _) = first_stone();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_level(1, 1, plans.span(), starter(), array![].span(), target);
    stop_cheat_caller_address(world.story.contract_address);
}

/// A Story chest of `rank` queued at `index` (`origin` 1, no league).
fn chest(player_id: felt252, rank: u8, index: u8) -> ChestEvent {
    ChestEvent::ChestGranted(ChestGranted { player_id, rank, league: 0, origin: 1, index })
}

// Stars

#[test]
fn test_story_stars_of() {
    assert(stars_of(0, 321) == 1, 'Story: 0 finishes');
    assert(stars_of(320, 321) == 2, 'Story: 99 % is 2');
    assert(stars_of(321, 321) == 3, 'Story: the target is 3');
    assert(stars_of(5000, 321) == 3, 'Story: above is 3');
    // 70 % of 458 is 320.6, rounded up 321; of 459, 321.3, rounded up 322
    assert(stars_of(321, 458) == 2, 'Story: at 70 % rounded up');
    assert(stars_of(321, 459) == 1, 'Story: under 70 % rounded up');
    assert(stars_of(7, 10) == 2, 'Story: exactly 70 %');
    assert(stars_of(6, 10) == 1, 'Story: 60 %');
}

#[test]
fn test_story_star_bits() {
    assert(star_unit(1) == 1, 'Story: unit of level 1');
    assert(star_unit(3) == 16, 'Story: unit of level 3');
    assert(star_unit(64) == 0x40000000000000000000000000000000, 'Story: unit of level 64');
    let word: u128 = 3 + 2 * 4 + 1 * 16;
    assert(stars_at(word, 1) == 3, 'Story: level 1');
    assert(stars_at(word, 2) == 2, 'Story: level 2');
    assert(stars_at(word, 3) == 1, 'Story: level 3');
    assert(stars_at(word, 4) == 0, 'Story: level 4');
}

// Parity with game-core (#1192): `contracts/fixtures/story.json`, written from game-core's plan
// (`story/plan.ts`) and rules (`story/progress.ts`'s stars, `rules/xp.ts`'s `storyXp`,
// `rules/chests.ts`'s `storyChestRank`) and read by both sides (`story-parity.test.ts`)

/// The fixture, its keys in alphabetical order (`read_json`), each array of arrays flattened.
#[derive(Drop, Serde)]
struct StoryFixture {
    /// `[campaign, level, levels, target, two_stars]` per level of the three campaigns.
    levels: Array<u32>,
    /// `[campaign, level, best, stars, xp, chest]` per level, best 0 to 3 and stars 1 to 3.
    runs: Array<u32>,
    version: u8,
}

fn fixture() -> StoryFixture {
    FileParser::<StoryFixture>::parse_json(@FileTrait::new("fixtures/story.json")).unwrap()
}

fn narrow(value: u32) -> u8 {
    value.try_into().unwrap()
}

#[test]
fn test_story_stars_match_game_core_on_every_level() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    let levels = fixture.levels.span();
    assert_eq!(levels.len(), 36 * 5);
    let mut at = 0;
    while at != levels.len() {
        let (target, two) = (*levels.at(at + 3), *levels.at(at + 4));
        assert_eq!(stars_of(0, target), 1, "{:?}", levels.slice(at, 5));
        assert_eq!(stars_of(two - 1, target), 1, "{:?}", levels.slice(at, 5));
        assert_eq!(stars_of(two, target), 2, "{:?}", levels.slice(at, 5));
        assert_eq!(stars_of(target - 1, target), 2, "{:?}", levels.slice(at, 5));
        assert_eq!(stars_of(target, target), 3, "{:?}", levels.slice(at, 5));
        at += 5;
    }
}

#[test]
fn test_story_spoils_match_game_core_on_every_level() {
    let fixture = fixture();
    let levels = fixture.levels.span();
    let runs = fixture.runs.span();
    assert_eq!(runs.len(), 36 * 12 * 6);
    let mut at = 0;
    while at != runs.len() {
        let case = runs.slice(at, 6);
        // The campaign's level count, from its level row (12 rows of runs per level)
        let levels_count = narrow(*levels.at((at / (12 * 6)) * 5 + 2));
        let spoils = run_spoils(
            narrow(*case.at(1)), levels_count, narrow(*case.at(2)), narrow(*case.at(3)),
        );
        assert_eq!(spoils.xp, *case.at(4), "{:?}", case);
        assert_eq!(spoils.chest.into(), *case.at(5), "{:?}", case);
        assert_eq!(spoils.cobbles, 0, "{:?}", case);
        if spoils.xp != 0 {
            assert_eq!(spoils.source, 2, "{:?}", case);
        }
        at += 6;
    }
}

// Set-up

#[test]
fn test_story_set_up() {
    let world = world();
    campaigns(world);
    let story = world.story;
    assert(story.campaign(1) == StoryCampaign { level_count: 3, unlock_stars: 2 }, 'Story: c1');
    assert(story.campaign(2) == StoryCampaign { level_count: 1, unlock_stars: 1 }, 'Story: c2');
    assert(story.campaign(3) == StoryCampaign { level_count: 1, unlock_stars: 0 }, 'Story: c3');
    assert(story.campaign(4) == StoryCampaign { level_count: 0, unlock_stars: 0 }, 'Story: c4');
    let (plans, placed, _) = monastery();
    let level = story.level(1, 3);
    assert(level.plans == plans, 'Story: plans');
    assert(level.placed == placed, 'Story: placed');
    assert(level.starter == starter(), 'Story: starter');
    assert(level.target == 900, 'Story: target');
    // Several pages of plans read back in order
    assert(story.level(3, 1).plans == deck_72_plans(), 'Story: 72 plans');
    assert(story.level(2, 1).plans == deck_38_plans(), 'Story: 38 plans');
    let account = IStoryAccountDispatcher { contract_address: story.contract_address }.account();
    assert(account == world.account, 'Story: account');
}

#[test]
#[should_panic(expected: ('Ownable: caller is not owner',))]
fn test_story_set_campaign_owner_only() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, ANYONE());
    world.story.set_campaign(1, 11, 2);
}

#[test]
#[should_panic(expected: ('Ownable: caller is not owner',))]
fn test_story_set_level_owner_only() {
    let world = world();
    campaigns(world);
    let (plans, _) = first_stone();
    start_cheat_caller_address(world.story.contract_address, ANYONE());
    world.story.set_level(1, 1, plans.span(), starter(), array![].span(), 1);
}

#[test]
#[should_panic(expected: ('Story: invalid campaign',))]
fn test_story_set_campaign_no_gap() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(2, 11, 2);
}

#[test]
#[should_panic(expected: ('Story: invalid level count',))]
fn test_story_set_campaign_too_many_levels() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(1, 65, 2);
}

#[test]
#[should_panic(expected: ('Story: invalid level',))]
fn test_story_set_level_beyond_its_campaign() {
    let world = world();
    campaigns(world);
    let (plans, _) = first_stone();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_level(1, 4, plans.span(), starter(), array![].span(), 321);
}

#[test]
#[should_panic(expected: ('Story: invalid plan',))]
fn test_story_set_level_unknown_plan() {
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_level(1, 1, array![17, 20].span(), starter(), array![].span(), 321);
}

#[test]
#[should_panic(expected: ('Story: invalid tile',))]
fn test_story_set_level_placed_on_the_starter() {
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_level(1, 1, array![17].span(), starter(), array![tile(1, 1, 0, 0)].span(), 1);
}

#[test]
fn test_story_set_level_more_levels_later() {
    // The owner adds levels to a campaign: the count first, then the level
    let world = world();
    campaigns(world);
    let (plans, _) = first_stone();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(1, 4, 2);
    world.story.set_level(1, 4, plans.span(), starter(), array![].span(), 321);
    stop_cheat_caller_address(world.story.contract_address);
    assert(world.story.level(1, 4).target == 321, 'Story: level 4 added');
}

// Runs

#[test]
fn test_story_submit_a_full_run() {
    let world = world();
    campaigns(world);
    let mut spy = spy_events();
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 3, 'Story: 3 stars');
    let player: felt252 = PLAYER().into();
    assert(world.story.best_score(player, 1, 1) == 321, 'Story: best score');
    assert(world.story.stars(player, 1, 1) == 3, 'Story: stars kept');
    let progress = world.story.progress(player, 1);
    assert(progress.stars == 3 && progress.total == 3, 'Story: progress');
    assert(xp(world, PLAYER()) == 15, 'Story: 5 XP a star');
    assert(cobbles(world, PLAYER()) == 0, 'Story: no cobbles');
    assert(chests(world, PLAYER()) == 1, 'Story: one chest');
    // One grant on `Account`: the XP, then the level's chest (level 1 of 3: basic)
    let xp_gained = LevelEvent::XpGained(
        XpGained { player_id: player, source: 2, xp: 15, total: 15, level: 1 },
    );
    spy.assert_emitted(@array![(world.account, xp_gained)]);
    spy.assert_emitted(@array![(world.account, chest(player, 1, 0))]);
    let run = StoryEvent::RunSubmitted(
        RunSubmitted {
            player_id: player,
            campaign_id: 1,
            level_id: 1,
            game_id: 1,
            score: 321,
            stars: 3,
            best_stars: 3,
            gained: 3,
            xp: 15,
            chest: 1,
        },
    );
    spy.assert_emitted(@array![(world.story.contract_address, run)]);
}

#[test]
fn test_story_submit_with_a_discard() {
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    let (_, line) = price_of_a_discard();
    assert(submit(world, PLAYER(), 1, 2, line) == 3, 'Story: 3 stars');
    assert(world.story.best_score(PLAYER().into(), 1, 2) == 788, 'Story: 788');
    assert(xp(world, PLAYER()) == 30, 'Story: 15 XP per level');
    assert(chests(world, PLAYER()) == 2, 'Story: a chest per level');
}

#[test]
fn test_story_submit_with_placed_tiles() {
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    let (_, line) = price_of_a_discard();
    submit(world, PLAYER(), 1, 2, line);
    let (_, _, line) = monastery();
    assert(submit(world, PLAYER(), 1, 3, line) == 3, 'Story: 3 stars');
    assert(world.story.best_score(PLAYER().into(), 1, 3) == 900, 'Story: the wonder');
    let progress = world.story.progress(PLAYER().into(), 1);
    assert(progress.stars == 3 + 3 * 4 + 3 * 16 && progress.total == 9, 'Story: 2 bits per level');
}

#[test]
#[should_panic(expected: ('Tile: no neighbors',))]
fn test_story_illegal_move_no_neighbour() {
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 1, 1, array![(1, 1, 0), (1, 5, 5)]);
}

#[test]
#[should_panic(expected: ('Tile: cannot place',))]
fn test_story_illegal_move_edges() {
    // A crossroads north of the starter: a road against its city
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 1, 1, array![(1, 1, 0), (1, 0, 1)]);
}

#[test]
#[should_panic(expected: ('Tile: already exists',))]
fn test_story_illegal_move_taken() {
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 1, 1, array![(1, 1, 0), (1, 1, 0)]);
}

#[test]
#[should_panic(expected: ('Story: invalid position',))]
fn test_story_illegal_move_position() {
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, PLAYER());
    let moves = array![
        StoryMove { discard: false, orientation: 1, x: CENTER + 1, y: CENTER },
        StoryMove { discard: false, orientation: 1, x: 0, y: CENTER },
    ];
    world.story.submit_run(1, 1, moves.span());
}

#[test]
#[should_panic(expected: ('Story: invalid orientation',))]
fn test_story_illegal_move_orientation() {
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, PLAYER());
    let moves = array![
        StoryMove { discard: false, orientation: 1, x: CENTER + 1, y: CENTER },
        StoryMove { discard: false, orientation: 5, x: CENTER - 1, y: CENTER },
    ];
    world.story.submit_run(1, 1, moves.span());
}

#[test]
fn test_story_discard_ignores_its_position() {
    // A discard is a discard whatever its other fields hold: the first tile thrown away, the
    // second closes nothing (a road of 2 left open): 1 star
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, PLAYER());
    let moves = array![
        StoryMove { discard: true, orientation: 3, x: 0, y: 5 },
        StoryMove { discard: false, orientation: 1, x: CENTER + 1, y: CENTER },
    ];
    assert(world.story.submit_run(1, 1, moves.span()) == 1, 'Story: 1 star');
}

#[test]
#[should_panic(expected: ('Story: invalid moves',))]
fn test_story_run_not_finished() {
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 1, 1, array![(1, 1, 0)]);
}

#[test]
#[should_panic(expected: ('Story: invalid moves',))]
fn test_story_run_too_long() {
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 1, 1, array![(1, 1, 0), (1, -1, 0), (0, 0, 0)]);
}

#[test]
#[should_panic(expected: ('Story: invalid level',))]
fn test_story_no_such_level() {
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 1, 4, array![(1, 1, 0)]);
}

#[test]
#[should_panic(expected: ('Story: invalid campaign',))]
fn test_story_no_such_campaign() {
    let world = world();
    campaigns(world);
    submit(world, PLAYER(), 4, 1, array![(1, 1, 0)]);
}

#[test]
#[should_panic(expected: ('Story: no level',))]
fn test_story_level_not_set() {
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(3, 2, 0);
    stop_cheat_caller_address(world.story.contract_address);
    submit(world, PLAYER(), 3, 2, array![(1, 1, 0)]);
}

// Locks

#[test]
#[should_panic(expected: ('Story: level locked',))]
fn test_story_level_locked() {
    let world = world();
    campaigns(world);
    let (_, line) = price_of_a_discard();
    submit(world, PLAYER(), 1, 2, line);
}

#[test]
#[should_panic(expected: ('Story: level locked',))]
fn test_story_level_locked_for_another_player() {
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    let (_, line) = price_of_a_discard();
    submit(world, ANYONE(), 1, 2, line);
}

/// Campaign 1 finished: its three levels at 3 stars.
fn finish_campaign_1(world: World, player: ContractAddress) {
    let (_, line) = first_stone();
    submit(world, player, 1, 1, line);
    let (_, line) = price_of_a_discard();
    submit(world, player, 1, 2, line);
    let (_, _, line) = monastery();
    submit(world, player, 1, 3, line);
}

#[test]
#[should_panic(expected: ('Story: campaign locked',))]
fn test_story_campaign_locked() {
    // Two levels of campaign 1 at 3 stars, its level 3 not finished: campaign 2 stays shut, as
    // the client's (every Tutorial level finished), however many stars are held
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    let (_, line) = price_of_a_discard();
    submit(world, PLAYER(), 1, 2, line);
    submit(world, PLAYER(), 2, 1, deck_38_moves());
}

#[test]
fn test_story_campaign_unlocked_when_the_first_is_finished() {
    let world = world();
    campaigns(world);
    finish_campaign_1(world, PLAYER());
    assert(submit(world, PLAYER(), 2, 1, deck_38_moves()) == 3, 'Story: 3 stars');
    assert(world.story.best_score(PLAYER().into(), 2, 1) == 5629, 'Story: the client score');
    assert(xp(world, PLAYER()) == 60, 'Story: 4 levels of 15');
    assert(chests(world, PLAYER()) == 4, 'Story: 4 chests');
}

#[test]
fn test_story_campaign_unlocked_at_one_star_per_level() {
    // Level 1 at 1 star (its target raised to 459), the others at 3: every level finished
    let world = world();
    campaigns(world);
    set_target(world, 459);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    set_target(world, 321);
    let (_, line) = price_of_a_discard();
    submit(world, PLAYER(), 1, 2, line);
    let (_, _, line) = monastery();
    submit(world, PLAYER(), 1, 3, line);
    assert(submit(world, PLAYER(), 2, 1, deck_38_moves()) == 3, 'Story: campaign 2 open');
}

#[test]
#[should_panic(expected: ('Story: campaign locked',))]
fn test_story_unlock_stars_asked_on_every_level() {
    // The owner asks 2 stars a level: level 1 at 1 star keeps campaign 2 shut
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(2, 1, 2);
    stop_cheat_caller_address(world.story.contract_address);
    set_target(world, 459);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    set_target(world, 321);
    let (_, line) = price_of_a_discard();
    submit(world, PLAYER(), 1, 2, line);
    let (_, _, line) = monastery();
    submit(world, PLAYER(), 1, 3, line);
    submit(world, PLAYER(), 2, 1, deck_38_moves());
}

#[test]
fn test_story_removed_level_does_not_count() {
    // The owner cuts campaign 1 to its first two levels: they are finished, the third (never
    // played) no longer counts
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    let (_, line) = price_of_a_discard();
    submit(world, PLAYER(), 1, 2, line);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(1, 2, 0);
    stop_cheat_caller_address(world.story.contract_address);
    assert(submit(world, PLAYER(), 2, 1, deck_38_moves()) == 3, 'Story: campaign 2 open');
}

#[test]
fn test_story_open_campaign_stays_open_after_added_levels() {
    // Campaign 2 opened and its level 1 finished; the owner adds a level to campaign 1: the
    // finished level 1 replays
    let world = world();
    campaigns(world);
    finish_campaign_1(world, PLAYER());
    submit(world, PLAYER(), 2, 1, deck_38_moves());
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(1, 4, 0);
    stop_cheat_caller_address(world.story.contract_address);
    assert(submit(world, PLAYER(), 2, 1, deck_38_moves()) == 3, 'Story: replayed');
    assert(xp(world, PLAYER()) == 60, 'Story: nothing granted twice');
    assert(chests(world, PLAYER()) == 4, 'Story: no chest twice');
}

#[test]
#[should_panic(expected: ('Story: campaign locked',))]
fn test_story_added_levels_raise_the_bar_for_a_new_player() {
    let world = world();
    campaigns(world);
    finish_campaign_1(world, PLAYER());
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(1, 4, 0);
    stop_cheat_caller_address(world.story.contract_address);
    submit(world, PLAYER(), 2, 1, deck_38_moves());
}

#[test]
fn test_story_every_level_at() {
    let word: u128 = 3 + 1 * 4 + 2 * 16;
    assert(every_level_at(word, 3, 1), 'Story: all finished');
    assert(!every_level_at(word, 3, 2), 'Story: one under 2');
    assert(!every_level_at(word, 4, 1), 'Story: level 4 unplayed');
    assert(every_level_at(0, 12, 0), 'Story: 0 opens');
    assert(every_level_at(word, 0, 3), 'Story: no level');
}

// Stars, corrections, payments

#[test]
fn test_story_improvements_pay_the_new_stars_only() {
    let world = world();
    campaigns(world);
    let player: felt252 = PLAYER().into();
    // 321 against 459: under 70 % rounded up (322), 1 star, 5 XP, no chest
    set_target(world, 459);
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 1, 'Story: 1 star');
    assert(xp(world, PLAYER()) == 5, 'Story: 5');
    assert(chests(world, PLAYER()) == 0, 'Story: no chest under 3');
    // The owner corrects the target to 458: 70 % rounded up is 321, 2 stars, the second paid
    set_target(world, 458);
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 2, 'Story: 2 stars');
    assert(xp(world, PLAYER()) == 10, 'Story: + 5');
    assert(chests(world, PLAYER()) == 0, 'Story: still no chest');
    // To 321: 3 stars, the third paid
    set_target(world, 321);
    let mut spy = spy_events();
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 3, 'Story: 3 stars');
    assert(xp(world, PLAYER()) == 15, 'Story: + 5 again');
    assert(chests(world, PLAYER()) == 1, 'Story: the chest of 3 stars');
    let run = StoryEvent::RunSubmitted(
        RunSubmitted {
            player_id: player,
            campaign_id: 1,
            level_id: 1,
            game_id: 3,
            score: 321,
            stars: 3,
            best_stars: 3,
            gained: 1,
            xp: 5,
            chest: 1,
        },
    );
    spy.assert_emitted(@array![(world.story.contract_address, run)]);
    assert(world.story.progress(player, 1).total == 3, 'Story: 3 stars held');
}

#[test]
fn test_story_no_double_payment() {
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 3, 'Story: 3 stars again');
    assert(xp(world, PLAYER()) == 15, 'Story: granted once');
    assert(chests(world, PLAYER()) == 1, 'Story: one chest');
    // A worse run keeps the best stars and score, and pays nothing
    set_target(world, 1000);
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 1, 'Story: 1 star now');
    assert(world.story.stars(PLAYER().into(), 1, 1) == 3, 'Story: best stars kept');
    assert(world.story.best_score(PLAYER().into(), 1, 1) == 321, 'Story: best score kept');
    assert(xp(world, PLAYER()) == 15, 'Story: nothing more');
    assert(chests(world, PLAYER()) == 1, 'Story: no more chest');
    // Another player is granted on its own
    let (_, line) = first_stone();
    submit(world, ANYONE(), 1, 1, line);
    assert(xp(world, ANYONE()) == 5, 'Story: its own first star');
}

#[test]
fn test_story_level_corrected_deck() {
    // The owner replaces the deck of level 1: a run of the new deck is replayed on it
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_level(1, 1, array![17, 17, 17].span(), starter(), array![].span(), 600);
    stop_cheat_caller_address(world.story.contract_address);
    assert(world.story.level(1, 1).plans == array![17, 17, 17], 'Story: new deck');
    // The best line of the old deck, then a crossroads east of the first: a road of 2 more
    let stars = submit(world, PLAYER(), 1, 1, array![(1, 1, 0), (1, -1, 0), (1, 2, 0)]);
    let score = world.story.best_score(PLAYER().into(), 1, 1);
    assert(score > 321, 'Story: the third tile scores');
    assert(stars == stars_of(score, 600), 'Story: stars of the new target');
}

#[test]
#[should_panic(expected: ('Story: invalid moves',))]
fn test_story_level_corrected_old_run_refused() {
    let world = world();
    campaigns(world);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_level(1, 1, array![17, 17, 17].span(), starter(), array![].span(), 600);
    stop_cheat_caller_address(world.story.contract_address);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
}

#[test]
#[should_panic(expected: ('Quest: not reporter',))]
fn test_story_run_ungranted_without_the_reporter() {
    // `Account`'s owner revokes `Story`: a run that gains a star reverts (the emergency stop)
    let world = world();
    campaigns(world);
    reporter(world, false);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
}

#[test]
fn test_story_run_without_a_new_star_makes_no_call() {
    // `Story` revoked after a 3-star run: a run that gains no star still lands, as it calls nothing
    let world = world();
    campaigns(world);
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
    reporter(world, false);
    let (_, line) = first_stone();
    assert(submit(world, PLAYER(), 1, 1, line) == 3, 'Story: replayed, no grant');
    assert(xp(world, PLAYER()) == 15, 'Story: nothing more');
}

#[test]
#[should_panic(expected: ('Ownable: caller is not owner',))]
fn test_story_set_account_owner_only() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, ANYONE());
    IStoryAccountDispatcher { contract_address: world.story.contract_address }
        .set_account(ANYONE());
}

#[test]
#[should_panic(expected: ('Story: account is zero',))]
fn test_story_set_account_never_zero() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    IStoryAccountDispatcher { contract_address: world.story.contract_address }
        .set_account(0.try_into().unwrap());
}

// Gas

/// The L2 gas of one `submit_run` of the 38-tile level (37 drawn, 36 built, 13 structures
/// scored), the setup and the levels before it excluded.
#[test]
fn test_story_gas_submit_38() {
    let world = world();
    campaigns(world);
    finish_campaign_1(world, PLAYER());
    let moves = moves(deck_38_moves());
    start_cheat_caller_address(world.story.contract_address, PLAYER());
    let before = get_available_gas();
    world.story.submit_run(2, 1, moves);
    let gas = before - get_available_gas();
    println!("gas: submit_run of 38 tiles: {}", gas);
    assert(gas <= CEILING_SUBMIT_38, 'Story: gas of 38 tiles');
}

/// The whole deck, 72 tiles (71 drawn, all built): the gas of the largest level the plan allows,
/// and the score of the client engine.
#[test]
fn test_story_gas_submit_72() {
    let world = world();
    campaigns(world);
    let moves = moves(deck_72_moves());
    start_cheat_caller_address(world.story.contract_address, PLAYER());
    let before = get_available_gas();
    assert(world.story.submit_run(3, 1, moves) == 3, 'Story: 3 stars');
    let gas = before - get_available_gas();
    println!("gas: submit_run of 72 tiles: {}", gas);
    assert(world.story.best_score(PLAYER().into(), 3, 1) == 16546, 'Story: the client score');
}

// The class of `Engine` (#1211): set by the constructor and by the owner only, never zero, only a
// class that answers the engine's version; with none (an in-place upgrade before
// `set_engine_class`) a run replays nothing

fn engine_host(world: World) -> IEngineHostDispatcher {
    IEngineHostDispatcher { contract_address: world.story.contract_address }
}

#[test]
fn test_story_engine_class_set_by_the_constructor() {
    let world = world();
    assert(engine_host(world).engine_class().into() == engine_class(), 'Story: engine class');
}

#[test]
fn test_story_engine_class_constructor_refuses_zero() {
    let (setup, _) = deploy_ledger();
    let class = declare("Story").unwrap().contract_class();
    let panic = class.deploy(@array![OWNER().into(), setup.into(), 0]).unwrap_err();
    assert(*panic.at(0) == 'Engine: class is zero', 'Story: engine zero');
}

#[test]
#[should_panic(expected: ('Ownable: caller is not owner',))]
fn test_story_engine_class_owner_only() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, PLAYER());
    engine_host(world).set_engine_class(engine_class().try_into().unwrap());
}

#[test]
#[should_panic(expected: ('Engine: class is zero',))]
fn test_story_engine_class_never_zero() {
    let world = world();
    start_cheat_caller_address(world.story.contract_address, OWNER());
    engine_host(world).set_engine_class(0.try_into().unwrap());
}

/// A declared class that is not the engine (no `version`) is refused.
#[test]
#[should_panic]
fn test_story_engine_class_of_another_class_refused() {
    let world = world();
    let other = *declare("MockAccount").unwrap().contract_class().class_hash;
    start_cheat_caller_address(world.story.contract_address, OWNER());
    engine_host(world).set_engine_class(other);
}

#[test]
#[should_panic(expected: ('Engine: class not set',))]
fn test_story_engine_class_not_set_replays_nothing() {
    let world = world();
    campaigns(world);
    snforge_std::store(world.story.contract_address, selector!("engine_class"), array![0].span());
    let (_, line) = first_stone();
    submit(world, PLAYER(), 1, 1, line);
}
