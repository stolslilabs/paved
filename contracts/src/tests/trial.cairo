//! `Trial` (#1193, C1): the seeded games (`SeededComponent`) and the Puzzle (`PuzzleComponent`).
//!
//! - Parity with game-core (`contracts/fixtures/puzzle.json`, `packages/game-core/scripts/
//!   puzzle-fixture.ts`): a day's deck from its deck seed, games of one day on the engine (the
//!   day's deck, each game's own random and draws, its moves and running score), and the day's
//!   winner from its results.
//! - The Puzzle's rules: one game of today open, today's context only, a move refused after the
//!   day's end and the game then recorded nowhere, the claim by the winner only, once.
//! - The calls: a Puzzle start, a move and an end call nothing but the VRF (they play with no
//!   `Account` and no organiser set); a claim makes one call for its batch; another kind's start
//!   and end each make one call to its organiser.

use core::poseidon::poseidon_hash_span;
use paved::components::seeded::SeededComponent::{Event as SeededEvent, TrialOver};
use paved::engine::Seeding;
use paved::mocks::engine_host::{IEngineHostMockDispatcher, IEngineHostMockDispatcherTrait};
use paved::mocks::organiser::{IOrganiserMockDispatcher, IOrganiserMockDispatcherTrait};
use paved::models::game::GameImpl;
use paved::ports::organiser::{pack_entry, pack_result};
use paved::store::StoreImpl;
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait};
use paved::systems::trial::{
    IPuzzleDispatcher, IPuzzleDispatcherTrait, ITrialDispatcher, ITrialDispatcherTrait,
    ITrialWiringDispatcher, ITrialWiringDispatcherTrait, Trial,
};
use paved::tests::ledger::deploy_ledger;
use paved::tests::setup::setup::{engine_class, next_tx, set_mock_vrf};
use paved::trial::context::{Context, KIND_JOUST, KIND_PUZZLE, boost_of, pack};
use paved::trial::puzzle::DAY_S;
use paved::types::deck::{Deck, DeckImpl};
use paved::types::mode::Mode;
use paved::types::plan::Plan;
use paved::views::{IGameViewDispatcher, IGameViewDispatcherTrait};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, interact_with_state,
    spy_events, start_cheat_block_timestamp_global, start_cheat_caller_address,
    stop_cheat_caller_address,
};
use starknet::ContractAddress;

/// A day of the tests and its first second.
const DAY: u32 = 20_400;
const START: u64 = 20_400 * 86_400;

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn ALICE() -> ContractAddress {
    'ALICE'.try_into().unwrap()
}

fn BOB() -> ContractAddress {
    'BOB'.try_into().unwrap()
}

/// Player `n` of the fixture's results.
fn player(n: u32) -> ContractAddress {
    ('PLAYER' + n.into()).try_into().unwrap()
}

#[derive(Copy, Drop)]
struct World {
    trial: ContractAddress,
    account: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

/// `Trial` on `Engine` and the VRF mock, at `START` + 100; `wired`: its `Account` set, of which it
/// is a reporter.
fn world(wired: bool) -> World {
    start_cheat_block_timestamp_global(START + 100);
    let (_, account) = deploy_ledger();
    let trial = deploy("Trial", array![OWNER().into(), engine_class()]);
    set_mock_vrf(trial);
    if wired {
        start_cheat_caller_address(trial, OWNER());
        ITrialWiringDispatcher { contract_address: trial }.set_account(account);
        stop_cheat_caller_address(trial);
        start_cheat_caller_address(account, OWNER());
        IAccountDispatcher { contract_address: account }.set_reporter(trial, true);
        stop_cheat_caller_address(account);
    }
    World { trial, account }
}

fn puzzle_of(day: u32) -> u64 {
    pack(Context { kind: KIND_PUZZLE, period: day, sub: 0 })
}

fn trial(world: World) -> ITrialDispatcher {
    ITrialDispatcher { contract_address: world.trial }
}

fn puzzle(world: World) -> IPuzzleDispatcher {
    IPuzzleDispatcher { contract_address: world.trial }
}

/// `who` starts a game of `context`, in a transaction of its own.
fn start(world: World, who: ContractAddress, context: u64) -> u32 {
    next_tx();
    start_cheat_caller_address(world.trial, who);
    let game_id = trial(world).start(context);
    stop_cheat_caller_address(world.trial);
    next_tx();
    game_id
}

fn discard(world: World, who: ContractAddress, game_id: u32) {
    next_tx();
    start_cheat_caller_address(world.trial, who);
    trial(world).discard(game_id);
    stop_cheat_caller_address(world.trial);
    next_tx();
}

fn surrender(world: World, who: ContractAddress, game_id: u32) {
    next_tx();
    start_cheat_caller_address(world.trial, who);
    trial(world).surrender(game_id);
    stop_cheat_caller_address(world.trial);
    next_tx();
}

fn claim(world: World, who: ContractAddress, days: Array<u32>) -> u32 {
    start_cheat_caller_address(world.trial, who);
    let cobbles = puzzle(world).claim(days.span());
    stop_cheat_caller_address(world.trial);
    cobbles
}

/// Writes `score` into `game_id`'s state, so that its surrender ends it with that score.
fn set_score(world: World, game_id: u32, score: u32) {
    interact_with_state(
        world.trial,
        || {
            let store = StoreImpl::new();
            let mut game = store.game(game_id);
            game.score = score;
            store.set_game_state(game);
        },
    );
}

fn cobbles_of(world: World, who: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: world.account }.purse(who.into()).cobbles
}

// Parity with game-core: its keys in alphabetical order (`read_json`), arrays flattened

#[derive(Drop, Serde)]
struct PuzzleFixture {
    boosts: Array<u32>,
    decks: Array<u32>,
    games: Array<u32>,
    results: Array<u32>,
    version: u32,
    winner: u32,
}

fn fixture() -> PuzzleFixture {
    FileParser::<PuzzleFixture>::parse_json(@FileTrait::new("fixtures/puzzle.json")).unwrap()
}

/// The deck seed of a fixture's case: `Poseidon(seed)`.
fn deck_seed_of(seed: u32) -> felt252 {
    poseidon_hash_span(array![seed.into()].span())
}

/// The 38 plans of a game started on `deck_seed` (any game seed): the starter, then each card
/// the deck seed keeps, in deck order (game-core's `puzzleDeck`).
fn deck_of(deck_seed: felt252) -> Array<u32> {
    let mut game = GameImpl::new(1, 0, Mode::Trial, 'PLAYER');
    game.start_on(0, 'ANY GAME SEED', deck_seed);
    let deck = Deck::Simple;
    let starter: u8 = Plan::RFFFRFCFR.into();
    let mut plans: Array<u32> = array![starter.into()];
    let total: u32 = deck.total_count().into();
    let mut index: u32 = 0;
    let mut bit: u128 = 1;
    while index != total {
        if game.tiles & bit == 0 {
            let plan: u8 = deck.plan(index + 1).into();
            plans.append(plan.into());
        }
        index += 1;
        bit *= 2;
    }
    plans
}

#[test]
fn test_parity_decks() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    // Each case: `[seed, 38 plans]`
    let values = fixture.decks.span();
    let mut at: u32 = 0;
    let mut cases: u32 = 0;
    while at < values.len() {
        let deck = deck_of(deck_seed_of(*values.at(at)));
        assert_eq!(deck.len(), 38);
        let mut k: u32 = 0;
        while k != 38 {
            assert_eq!(*deck.at(k), *values.at(at + 1 + k));
            k += 1;
        }
        at += 39;
        cases += 1;
    }
    assert_eq!(cases, 3);
}

/// The plan of the tile in hand of `game_id` and the game's score, on `host`.
fn hand_and_score(host: ContractAddress, game_id: u32) -> (u32, u32) {
    interact_with_state(
        host,
        || {
            let store = StoreImpl::new();
            let game = store.game(game_id);
            let plan: u32 = if game.over {
                0
            } else {
                store.tile(game, game.held_tile).plan.into()
            };
            (plan, game.score)
        },
    )
}

/// Each game of the fixture played on the engine (a host's library calls): the day's deck seed,
/// the game's random `Poseidon(game)`, each tile `id` it queues from `Poseidon(random, 'DRAW',
/// id)`, its boost (a Joust's: 1 roads, 2 cities): `[day seed, game, boost, n, (discard,
/// orientation, x, y, plan, score) x n]`, the plan in hand before each move and the running score
/// after it, as game-core's.
#[test]
fn test_parity_games_on_the_engine() {
    let fixture = fixture();
    let host = deploy("EngineHostMock", array![OWNER().into(), engine_class()]);
    let engine = IEngineHostMockDispatcher { contract_address: host };
    let values = fixture.games.span();
    let mut at: u32 = 0;
    let mut cases: u32 = 0;
    while at < values.len() {
        let deck_seed = deck_seed_of(*values.at(at));
        let random = poseidon_hash_span(array![(*values.at(at + 1)).into()].span());
        let boost: u8 = (*values.at(at + 2)).try_into().unwrap();
        let n = *values.at(at + 3);
        let seeding = Seeding { deck_seed, context: puzzle_of(DAY), ends_at: 0, boost };
        let game_id = engine.start_seeded(random, seeding);
        let mut m: u32 = 0;
        let mut over: u128 = 0;
        while m != n {
            let base = at + 4 + 6 * m;
            let (plan, _) = hand_and_score(host, game_id);
            assert_eq!(plan, *values.at(base + 4));
            // The tile the move queues: id 5 for the first move (the hand is tile 2)
            let id: felt252 = (5 + m).into();
            let drawn = poseidon_hash_span(array![random, 'DRAW', id].span());
            let given = paved::engine::MoveRandom::Given(Option::Some(drawn));
            over =
                if *values.at(base) == 1 {
                    engine.discard(game_id, given)
                } else {
                    let orientation: u8 = (*values.at(base + 1)).try_into().unwrap();
                    engine
                        .build(
                            game_id,
                            orientation.into(),
                            *values.at(base + 2),
                            *values.at(base + 3),
                            given,
                        )
                };
            let (_, score) = hand_and_score(host, game_id);
            assert_eq!(score, *values.at(base + 5));
            m += 1;
        }
        assert(over != 0, 'the game is over');
        at += 4 + 6 * n;
        cases += 1;
    }
    assert_eq!(cases, 5);
}

/// A Joust week's boost (`[week, boost]`), game-core's `joustBoostOf`, whatever the day of the
/// joust; no other kind has one.
#[test]
fn test_parity_joust_boosts() {
    let values = fixture().boosts.span();
    let mut at: u32 = 0;
    while at < values.len() {
        let week = *values.at(at);
        let expected: u8 = (*values.at(at + 1)).try_into().unwrap();
        assert_eq!(boost_of(Context { kind: KIND_JOUST, period: week, sub: 0 }), expected);
        assert_eq!(boost_of(Context { kind: KIND_JOUST, period: week, sub: 2 }), expected);
        assert_eq!(boost_of(Context { kind: KIND_PUZZLE, period: week, sub: 0 }), 0);
        at += 2;
    }
    assert_eq!(values.len(), 8);
}

/// The day's results of the fixture played on `Trial`, in their completion order: each a game of
/// the day started and surrendered at its second with its score. The day's leader is the winner of
/// game-core's ranking, and a player's best is their first result, not a later lower one.
#[test]
fn test_parity_the_day_s_winner() {
    let fixture = fixture();
    let world = world(false);
    let values = fixture.results.span();
    let mut at: u32 = 0;
    while at < values.len() {
        let who = player(*values.at(at));
        let second: u64 = (*values.at(at + 2)).into();
        start_cheat_block_timestamp_global(START + second);
        let game_id = start(world, who, puzzle_of(DAY));
        set_score(world, game_id, *values.at(at + 1));
        surrender(world, who, game_id);
        at += 3;
    }
    // The winner's first result: its score and its completion order
    let mut first: u32 = 0;
    while *values.at(first * 3) != fixture.winner {
        first += 1;
    }
    let (leader, score, _, order, claimed) = puzzle(world).leader(DAY);
    assert_eq!(leader, player(fixture.winner));
    assert_eq!(score, *values.at(first * 3 + 1));
    assert_eq!(order, (first + 1).into());
    assert!(!claimed);
    // Player 1's best is their first result, not the later 0
    let (best, time, order) = puzzle(world).best(DAY, player(1));
    assert_eq!(best, *values.at(1));
    assert_eq!(time, START + (*values.at(2)).into());
    assert_eq!(order, 1);
}

// A start

#[test]
fn test_a_start_writes_the_deck_seed_once_and_plays_its_deck() {
    let world = world(false);
    assert_eq!(trial(world).deck_seed(puzzle_of(DAY)), 0);
    let first = start(world, ALICE(), puzzle_of(DAY));
    let seed = trial(world).deck_seed(puzzle_of(DAY));
    assert(seed != 0, 'seed written');
    let second = start(world, BOB(), puzzle_of(DAY));
    assert_eq!(trial(world).deck_seed(puzzle_of(DAY)), seed);
    // Both games deal the context's deck, each from its own random
    let view = IGameViewDispatcher { contract_address: world.trial };
    let (a, b) = (view.game(first), view.game(second));
    assert(a.seed != b.seed, 'own randoms');
    let tiles = interact_with_state(
        world.trial,
        || {
            let store = StoreImpl::new();
            let (a, b) = (store.game(first), store.game(second));
            assert_eq!(a.mode, 4);
            assert_eq!(a.context, puzzle_of(DAY));
            assert_eq!(a.boost, 0);
            assert_eq!(a.ends_at, (DAY.into() + 1) * DAY_S);
            // The deck bitmap before the draws: the context's
            let mut fresh = GameImpl::new(1, 0, Mode::Trial, 'PLAYER');
            fresh.start_on(0, 'ANY', seed);
            (a.tiles | b.tiles, fresh.tiles)
        },
    );
    let (drawn, deck) = tiles;
    // Every card the context's deck withdrew is out of both games (their draws only add bits)
    assert_eq!(drawn & deck, deck);
    assert_eq!(puzzle(world).open_game(ALICE()), first);
}

#[test]
#[should_panic(expected: 'Puzzle: a game is open')]
fn test_a_second_open_game_is_refused() {
    let world = world(false);
    start(world, ALICE(), puzzle_of(DAY));
    start(world, ALICE(), puzzle_of(DAY));
}

#[test]
fn test_a_game_ended_lets_the_next_start() {
    let world = world(false);
    let first = start(world, ALICE(), puzzle_of(DAY));
    surrender(world, ALICE(), first);
    assert_eq!(puzzle(world).open_game(ALICE()), 0);
    let second = start(world, ALICE(), puzzle_of(DAY));
    assert_eq!(second, first + 1);
}

#[test]
fn test_yesterday_s_open_game_does_not_block_today() {
    let world = world(false);
    start(world, ALICE(), puzzle_of(DAY));
    start_cheat_block_timestamp_global(START + DAY_S + 5);
    start(world, ALICE(), puzzle_of(DAY + 1));
}

#[test]
#[should_panic(expected: 'Puzzle: the day is over')]
fn test_yesterday_s_context_is_refused() {
    let world = world(false);
    start(world, ALICE(), puzzle_of(DAY - 1));
}

#[test]
#[should_panic(expected: 'Puzzle: the day is not open')]
fn test_tomorrow_s_context_is_refused() {
    let world = world(false);
    start(world, ALICE(), puzzle_of(DAY + 1));
}

#[test]
#[should_panic(expected: 'Puzzle: no round')]
fn test_a_puzzle_context_has_no_round() {
    let world = world(false);
    start(world, ALICE(), pack(Context { kind: KIND_PUZZLE, period: DAY, sub: 1 }));
}

#[test]
#[should_panic(expected: 'Trial: unknown kind')]
fn test_an_unknown_kind_is_refused() {
    let world = world(false);
    start(world, ALICE(), 4 + DAY.into() * 256);
}

// The end

#[test]
fn test_a_game_ended_in_its_day_is_recorded() {
    let world = world(false);
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    set_score(world, game_id, 900);
    let mut spy = spy_events();
    surrender(world, ALICE(), game_id);
    let over = TrialOver {
        game_id, player: ALICE(), context: puzzle_of(DAY), score: 900, recorded: true,
    };
    spy
        .assert_emitted(
            @array![(world.trial, Trial::Event::SeededEvent(SeededEvent::TrialOver(over)))],
        );
    let (leader, score, time, _, _) = puzzle(world).leader(DAY);
    assert_eq!((leader, score, time), (ALICE(), 900, START + 100));
    // An equal score later does not take the lead; a higher one does
    let game_id = start(world, BOB(), puzzle_of(DAY));
    set_score(world, game_id, 900);
    surrender(world, BOB(), game_id);
    let (leader, _, _, _, _) = puzzle(world).leader(DAY);
    assert_eq!(leader, ALICE());
    let game_id = start(world, BOB(), puzzle_of(DAY));
    set_score(world, game_id, 901);
    surrender(world, BOB(), game_id);
    let (leader, _, _, order, _) = puzzle(world).leader(DAY);
    assert_eq!((leader, order), (BOB(), 3));
}

#[test]
#[should_panic(expected: 'Game: expired')]
fn test_a_move_after_the_day_s_end_is_refused() {
    let world = world(false);
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    start_cheat_block_timestamp_global(START + DAY_S);
    discard(world, ALICE(), game_id);
}

#[test]
fn test_a_game_past_its_day_is_recorded_nowhere() {
    let world = world(false);
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    discard(world, ALICE(), game_id);
    set_score(world, game_id, 900);
    start_cheat_block_timestamp_global(START + DAY_S);
    let mut spy = spy_events();
    surrender(world, ALICE(), game_id);
    let over = TrialOver {
        game_id, player: ALICE(), context: puzzle_of(DAY), score: 900, recorded: false,
    };
    spy
        .assert_emitted(
            @array![(world.trial, Trial::Event::SeededEvent(SeededEvent::TrialOver(over)))],
        );
    let (leader, _, _, _, _) = puzzle(world).leader(DAY);
    assert_eq!(leader, 0.try_into().unwrap());
    assert_eq!(puzzle(world).best(DAY, ALICE()), (0, 0, 0));
}

// The claim

/// Alice leads `DAY` with 900 and Bob `DAY + 1` with 500; the clock is then on `DAY + 2`.
fn two_days(world: World) {
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    set_score(world, game_id, 900);
    surrender(world, ALICE(), game_id);
    start_cheat_block_timestamp_global(START + DAY_S + 100);
    let game_id = start(world, BOB(), puzzle_of(DAY + 1));
    set_score(world, game_id, 500);
    surrender(world, BOB(), game_id);
    let game_id = start(world, ALICE(), puzzle_of(DAY + 1));
    set_score(world, game_id, 400);
    surrender(world, ALICE(), game_id);
    start_cheat_block_timestamp_global(START + 2 * DAY_S + 100);
}

#[test]
fn test_the_winner_claims_each_day_once() {
    let world = world(true);
    two_days(world);
    assert_eq!(claim(world, ALICE(), array![DAY]), 250);
    assert_eq!(cobbles_of(world, ALICE()), 250);
    let (_, _, _, _, claimed) = puzzle(world).leader(DAY);
    assert!(claimed);
    assert_eq!(claim(world, BOB(), array![DAY + 1]), 250);
    assert_eq!(cobbles_of(world, BOB()), 250);
}

#[test]
fn test_a_claim_of_several_days_credits_them_at_once() {
    let world = world(true);
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    surrender(world, ALICE(), game_id);
    start_cheat_block_timestamp_global(START + DAY_S + 100);
    let game_id = start(world, ALICE(), puzzle_of(DAY + 1));
    surrender(world, ALICE(), game_id);
    start_cheat_block_timestamp_global(START + 2 * DAY_S + 100);
    assert_eq!(claim(world, ALICE(), array![DAY, DAY + 1]), 500);
    assert_eq!(cobbles_of(world, ALICE()), 500);
}

#[test]
#[should_panic(expected: 'Puzzle: already claimed')]
fn test_a_second_claim_is_refused() {
    let world = world(true);
    two_days(world);
    claim(world, ALICE(), array![DAY]);
    claim(world, ALICE(), array![DAY]);
}

#[test]
#[should_panic(expected: 'Puzzle: not the day\'s winner')]
fn test_a_claim_by_another_than_the_winner_is_refused() {
    let world = world(true);
    two_days(world);
    claim(world, ALICE(), array![DAY + 1]);
}

#[test]
#[should_panic(expected: 'Puzzle: not the day\'s winner')]
fn test_a_claim_of_a_day_with_no_result_is_refused() {
    let world = world(true);
    two_days(world);
    claim(world, ALICE(), array![DAY - 1]);
}

#[test]
#[should_panic(expected: 'Puzzle: the day is not over')]
fn test_a_claim_of_today_is_refused() {
    let world = world(true);
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    surrender(world, ALICE(), game_id);
    claim(world, ALICE(), array![DAY]);
}

#[test]
#[should_panic(expected: 'Puzzle: no days')]
fn test_a_claim_of_no_day_is_refused() {
    let world = world(true);
    claim(world, ALICE(), array![]);
}

/// The calls: a Puzzle game started, played and ended with no `Account` and no organiser (none is
/// called); its claim is the one call, which then reverts for the missing `Account`.
#[test]
#[should_panic(expected: 'Trial: account not set')]
fn test_a_puzzle_game_calls_nothing_and_a_claim_calls_the_account() {
    let world = world(false);
    let game_id = start(world, ALICE(), puzzle_of(DAY));
    discard(world, ALICE(), game_id);
    surrender(world, ALICE(), game_id);
    start_cheat_block_timestamp_global(START + DAY_S + 100);
    claim(world, ALICE(), array![DAY]);
}

// Another kind: its organiser, by one call at the start and one at the end

fn joust_of(day: u32) -> u64 {
    pack(Context { kind: KIND_JOUST, period: day, sub: 0 })
}

fn with_organiser(world: World, ends_at: u64) -> IOrganiserMockDispatcher {
    let organiser = deploy("OrganiserMock", array![ends_at.into()]);
    start_cheat_caller_address(world.trial, OWNER());
    ITrialWiringDispatcher { contract_address: world.trial }.set_organiser(KIND_JOUST, organiser);
    stop_cheat_caller_address(world.trial);
    IOrganiserMockDispatcher { contract_address: organiser }
}

#[test]
fn test_another_kind_enters_and_records_with_its_organiser() {
    let world = world(false);
    let organiser = with_organiser(world, START + 1_000);
    let game_id = start(world, ALICE(), joust_of(DAY));
    assert_eq!(organiser.seen(), (1, pack_entry(joust_of(DAY), game_id), 0));
    let (ends_at, boost) = interact_with_state(
        world.trial, || {
            let game = StoreImpl::new().game(game_id);
            (game.ends_at, game.boost)
        },
    );
    assert_eq!(ends_at, START + 1_000);
    // A Joust of an even week (`DAY`): roads
    assert_eq!(boost, paved::engine::BOOST_ROADS);
    set_score(world, game_id, 700);
    surrender(world, ALICE(), game_id);
    let result = pack_result(joust_of(DAY), game_id, 700, START + 100);
    assert_eq!(organiser.seen(), (2, pack_entry(joust_of(DAY), game_id), result));
    // The Puzzle's slots are untouched
    let (leader, _, _, _, _) = puzzle(world).leader(DAY);
    assert_eq!(leader, 0.try_into().unwrap());
}

#[test]
#[should_panic(expected: 'Game: expired')]
fn test_another_kind_s_game_ends_with_its_context() {
    let world = world(false);
    with_organiser(world, START + 1_000);
    let game_id = start(world, ALICE(), joust_of(DAY));
    start_cheat_block_timestamp_global(START + 1_000);
    discard(world, ALICE(), game_id);
}

#[test]
#[should_panic(expected: 'Organiser: refused')]
fn test_an_organiser_s_refusal_reverts_the_start() {
    let world = world(false);
    let organiser = with_organiser(world, START + 1_000);
    organiser.set_refuse(true);
    start(world, ALICE(), joust_of(DAY));
}

#[test]
#[should_panic(expected: 'Trial: no organiser')]
fn test_a_kind_with_no_organiser_is_refused() {
    let world = world(false);
    start(world, ALICE(), joust_of(DAY));
}

#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_only_the_owner_sets_an_organiser() {
    let world = world(false);
    start_cheat_caller_address(world.trial, ALICE());
    ITrialWiringDispatcher { contract_address: world.trial }.set_organiser(KIND_JOUST, ALICE());
}

#[test]
#[should_panic(expected: 'Trial: context is over')]
fn test_an_end_already_past_is_refused() {
    let world = world(false);
    with_organiser(world, START + 100);
    start(world, ALICE(), joust_of(DAY));
}
