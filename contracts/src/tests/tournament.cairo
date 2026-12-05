//! `Tournament` (#1194, C2): registration by league group, the lazy bracket, the claim.
//!
//! - Parity with game-core (`contracts/fixtures/tournament.json`, `packages/game-core/scripts/
//!   tournament-fixture.ts`): the groups' carry and the shuffles from `rules`; and whole weeks
//!   played through the contract, `Trial`'s side cheated (its `enter` and `record` called as
//!   `Trial`): every player registers in their group, the week is drawn with the fixture's word,
//!   each game the fixture's materialised brackets played is entered and recorded (an entry the
//!   contract refused would fail the test), and every claim pays the fixture's Cobbles.
//! - The rules: registration on day 0, once; the draw once, after it; an entry on its round's
//!   day, from `Trial` only, one a round, refused on a bye and after a lost match; the claim once,
//!   after the run, and none without a game; a `record` that matches no entry changes nothing.
//! - The calls, with the real `Trial` and `Matchmaker`: registration reads the league (one call),
//!   a game's start and end each make one call to the Tournament, a claim one to `Account`.

use core::poseidon::poseidon_hash_span;
use paved::components::schedulable::{ISchedulableAdminDispatcher, ISchedulableAdminDispatcherTrait};
use paved::components::tournament::TournamentComponent::{
    Event as TournamentEvent, TournamentRecorded,
};
use paved::matchmaker::leagues::floor_of;
use paved::mocks::standing::{IStandingMockDispatcher, IStandingMockDispatcherTrait};
use paved::ports::organiser::{
    IOrganiserDispatcher, IOrganiserDispatcherTrait, pack_entry, pack_result,
};
use paved::schedule::clock::{
    DAY_S, FIRST_MONDAY_S, KIND_TOURNAMENT as SCHEDULE_TOURNAMENT, Schedule, WEEK_S,
};
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait};
use paved::systems::matchmaker::{
    IMatchmakerAdminDispatcher, IMatchmakerAdminDispatcherTrait, IMatchmakerDispatcher,
    IMatchmakerDispatcherTrait,
};
use paved::systems::missions::{IMissionsDispatcher, IMissionsDispatcherTrait};
use paved::systems::tournament::{
    ITournamentDispatcher, ITournamentDispatcherTrait, ITournamentWiringDispatcher,
    ITournamentWiringDispatcherTrait, Tournament,
};
use paved::systems::trial::{
    ITrialDispatcher, ITrialDispatcherTrait, ITrialWiringDispatcher, ITrialWiringDispatcherTrait,
};
use paved::tests::ledger::wire;
use paved::tests::setup::setup::{engine_class, next_tx, set_mock_vrf};
use paved::tournament::rules::{beats, groups, shuffle};
use paved::trial::context::{Context, KIND_TOURNAMENT, pack};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, spy_events,
    start_cheat_block_timestamp_global, start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

/// The week of the tests and its first second (Monday 00:00 UTC on the default calendar).
const WEEK: u32 = 3_000;

fn week_start() -> u64 {
    FIRST_MONDAY_S + WEEK.into() * WEEK_S.into()
}

/// A second of the week's day `day`.
fn on_day(day: u8, second: u64) -> u64 {
    week_start() + day.into() * DAY_S + second
}

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn TRIAL() -> ContractAddress {
    'TRIAL'.try_into().unwrap()
}

fn OPERATOR() -> ContractAddress {
    'OPERATOR'.try_into().unwrap()
}

/// The `k`-th player of a test.
fn player(k: u32) -> ContractAddress {
    ('PLAYER' + k.into()).try_into().unwrap()
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

#[derive(Copy, Drop)]
struct World {
    tournament: ContractAddress,
    standing: ContractAddress,
    account: ContractAddress,
}

/// `Tournament`, its leagues from the mock, its Cobbles on an `Account` (of which it is a
/// reporter), its draws from a provider that answers `word`, `TRIAL` its `Trial`; on the week's day
/// 0.
fn world(word: felt252) -> World {
    start_cheat_block_timestamp_global(on_day(0, 100));
    let account = deploy("Account", array![OWNER().into()]);
    let standing = deploy("StandingMock", array![]);
    let vrf = deploy("FixedVrfProvider", array![word]);
    let tournament = deploy("Tournament", array![OWNER().into()]);
    let wiring = ITournamentWiringDispatcher { contract_address: tournament };
    start_cheat_caller_address(tournament, OWNER());
    wiring.set_trial(TRIAL());
    wiring.set_matchmaker(standing);
    wiring.set_account(account);
    wiring.set_vrf_provider(vrf);
    stop_cheat_caller_address(tournament);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(tournament, true);
    stop_cheat_caller_address(account);
    next_tx();
    World { tournament, standing, account }
}

fn tournament(world: World) -> ITournamentDispatcher {
    ITournamentDispatcher { contract_address: world.tournament }
}

/// The league of group `group` (`rules::league_group`'s inverse: its first league).
fn league_of_group(group: u8) -> u8 {
    if group == 0 {
        0
    } else {
        3 * group - 2
    }
}

/// `who` registers, in the league of group `group`.
fn register(world: World, who: ContractAddress, group: u8) {
    IStandingMockDispatcher { contract_address: world.standing }
        .set_league(who, league_of_group(group));
    start_cheat_caller_address(world.tournament, who);
    tournament(world).register();
    stop_cheat_caller_address(world.tournament);
}

fn draw(world: World) {
    next_tx();
    tournament(world).draw(WEEK);
    next_tx();
}

fn context(round: u8) -> u64 {
    pack(Context { kind: KIND_TOURNAMENT, period: WEEK, sub: round })
}

fn organiser(world: World) -> IOrganiserDispatcher {
    IOrganiserDispatcher { contract_address: world.tournament }
}

/// `Trial` admits `who` to `game_id` of `round`; returns the round's end.
fn enter(world: World, who: ContractAddress, round: u8, game_id: u32) -> u64 {
    start_cheat_caller_address(world.tournament, TRIAL());
    let ends = organiser(world).enter(who, pack_entry(context(round), game_id));
    stop_cheat_caller_address(world.tournament);
    ends
}

/// `Trial` records `game_id` of `who`'s `round` with `score` at `time`.
fn record(world: World, who: ContractAddress, round: u8, game_id: u32, score: u32, time: u64) {
    start_cheat_caller_address(world.tournament, TRIAL());
    organiser(world).record(who, pack_result(context(round), game_id, score, time));
    stop_cheat_caller_address(world.tournament);
}

fn claim(world: World, who: ContractAddress) -> u32 {
    start_cheat_caller_address(world.tournament, who);
    let cobbles = tournament(world).claim(WEEK);
    stop_cheat_caller_address(world.tournament);
    cobbles
}

fn cobbles_of(world: World, who: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: world.account }.purse(who.into()).cobbles
}

// Parity with game-core: its keys in alphabetical order (`read_json`), arrays flattened

#[derive(Drop, Serde)]
struct TournamentFixture {
    groups: Array<u32>,
    shuffles: Array<u32>,
    version: u32,
    weeks: Array<u32>,
}

fn fixture() -> TournamentFixture {
    FileParser::<TournamentFixture>::parse_json(@FileTrait::new("fixtures/tournament.json"))
        .unwrap()
}

fn poseidon_of(s: u32) -> felt252 {
    poseidon_hash_span(array![s.into()].span())
}

/// The width of a week's row: `[group, index, into, bracket, seat, (score + 1, offset) x 6,
/// reached, champion, cobbles]`.
const ROW: u32 = 20;

#[test]
fn test_parity_groups_and_shuffles() {
    let fixture = fixture();
    let cases = fixture.groups.span();
    let mut at = 0;
    while at < cases.len() {
        let mut expected: Array<u8> = array![];
        let mut g = 9;
        while g < 18 {
            expected.append((*cases.at(at + g)).try_into().unwrap());
            g += 1;
        }
        assert_eq!(groups(cases.slice(at, 9)), expected);
        at += 18;
    }
    let shuffles = fixture.shuffles.span();
    let mut at = 0;
    while at < shuffles.len() {
        let players = *shuffles.at(at);
        let (a, c) = shuffle(players, poseidon_of(*shuffles.at(at + 1)));
        assert_eq!((a, c), (*shuffles.at(at + 2), *shuffles.at(at + 3)));
        at += 4;
    }
}

/// Plays the `case`-th week of the fixture through the contract.
fn play_week(case: u32) {
    let fixture = fixture();
    let weeks = fixture.weeks.span();
    // The case's header
    let mut at = 0;
    let mut skip = case;
    while skip > 0 {
        at += 11 + ROW * *weeks.at(at + 1);
        skip -= 1;
    }
    let s = *weeks.at(at);
    let n = *weeks.at(at + 1);
    let counts = weeks.slice(at + 2, 9);
    let rows = weeks.slice(at + 11, ROW * n);
    let world = world(poseidon_of(s));
    // Monday: every player registers, in their group
    let mut k = 0;
    while k < n {
        register(world, player(k), (*rows.at(ROW * k)).try_into().unwrap());
        k += 1;
    }
    let mut g: u8 = 0;
    while g < 9 {
        assert_eq!(tournament(world).count(WEEK, g), *counts.at(g.into()));
        g += 1;
    }
    // Tuesday: the draw; every seat is the fixture's
    start_cheat_block_timestamp_global(on_day(1, 10));
    draw(world);
    let mut k = 0;
    while k < n {
        let row = rows.slice(ROW * k, ROW);
        let (into, bracket, seat, _) = tournament(world).place_of(player(k), WEEK);
        assert_eq!(Into::<u8, u32>::into(into), *row.at(2));
        assert_eq!((bracket, Into::<u8, u32>::into(seat)), (*row.at(3), *row.at(4)));
        k += 1;
    }
    // Each round: the games the fixture played, entered and recorded in the round
    let mut game_id: u32 = 0;
    let mut round: u8 = 1;
    while round <= 6 {
        start_cheat_block_timestamp_global(on_day(round, 10));
        let mut k = 0;
        while k < n {
            let column: u32 = 5 + 2 * (round.into() - 1);
            let score = *rows.at(ROW * k + column);
            if score != 0 {
                game_id += 1;
                let ends = enter(world, player(k), round, game_id);
                assert_eq!(ends, on_day(round + 1, 0));
                // An offset of 0: unfinished at the round's end, never recorded (it counts 0)
                let offset = *rows.at(ROW * k + column + 1);
                if offset != 0 {
                    let time = on_day(round, offset.into());
                    record(world, player(k), round, game_id, score - 1, time);
                }
            }
            k += 1;
        }
        round += 1;
    }
    // The next Monday: every claim pays the fixture's Cobbles
    start_cheat_block_timestamp_global(on_day(7, 10));
    let mut k = 0;
    while k < n {
        let cobbles = *rows.at(ROW * k + 19);
        if cobbles != 0 {
            assert_eq!(claim(world, player(k)), cobbles);
            assert_eq!(cobbles_of(world, player(k)), cobbles.into());
        } else {
            assert_eq!(tournament(world).entrant(player(k), WEEK).last, 0);
        }
        k += 1;
    }
}

/// 85 players: Wood's 3 alone, Iron's 70 with Bronze's 10 and Silver's 2 carried into it, two
/// brackets of 41.
#[test]
fn test_parity_week_of_two_brackets_and_a_carry() {
    play_week(0);
}

/// 18 players: Grand Master's 1 carried through three empty groups into Gold's 17.
#[test]
fn test_parity_week_carried_through_empty_groups() {
    play_week(1);
}

/// 2 players carried down to Wood: byes until the final.
#[test]
fn test_parity_week_of_a_final_only() {
    play_week(2);
}

// The rules

/// Two players of Wood, seats 0 and 32: a match in the final only.
fn two_players() -> World {
    let world = world('WORD');
    register(world, player(0), 0);
    register(world, player(1), 0);
    start_cheat_block_timestamp_global(on_day(1, 10));
    draw(world);
    world
}

#[test]
#[should_panic(expected: 'Tournament: registered')]
fn test_register_once_a_week() {
    let world = world('WORD');
    register(world, player(0), 0);
    register(world, player(0), 0);
}

#[test]
#[should_panic(expected: 'Tournament: registration closed')]
fn test_register_on_day_0_only() {
    let world = world('WORD');
    start_cheat_block_timestamp_global(on_day(1, 0));
    register(world, player(0), 0);
}

#[test]
#[should_panic(expected: 'Tournament: registration open')]
fn test_draw_after_registration() {
    let world = world('WORD');
    register(world, player(0), 0);
    draw(world);
}

#[test]
#[should_panic(expected: 'Tournament: already drawn')]
fn test_draw_once() {
    let world = two_players();
    draw(world);
}

#[test]
#[should_panic(expected: 'Tournament: not Trial')]
fn test_enter_from_trial_only() {
    let world = two_players();
    start_cheat_block_timestamp_global(on_day(6, 10));
    start_cheat_caller_address(world.tournament, player(0));
    organiser(world).enter(player(0), pack_entry(context(6), 1));
}

#[test]
#[should_panic(expected: 'Tournament: a bye')]
fn test_enter_refused_on_a_bye() {
    let world = two_players();
    start_cheat_block_timestamp_global(on_day(1, 10));
    enter(world, player(0), 1, 1);
}

#[test]
#[should_panic(expected: 'Tournament: not the round day')]
fn test_enter_on_the_round_day_only() {
    let world = two_players();
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, player(0), 6, 1);
}

#[test]
#[should_panic(expected: 'Tournament: round played')]
fn test_one_game_a_round() {
    let world = two_players();
    start_cheat_block_timestamp_global(on_day(6, 10));
    enter(world, player(0), 6, 1);
    enter(world, player(0), 6, 2);
}

#[test]
#[should_panic(expected: 'Tournament: not registered')]
fn test_enter_registered_only() {
    let world = two_players();
    start_cheat_block_timestamp_global(on_day(6, 10));
    enter(world, player(9), 6, 1);
}

/// Four players: seats 0, 32, 16, 48; 0 meets 16 and 32 meets 48 in round 5, the final in 6.
fn four_players() -> World {
    let world = world('WORD');
    let mut k = 0;
    while k < 4 {
        register(world, player(k), 0);
        k += 1;
    }
    start_cheat_block_timestamp_global(on_day(1, 10));
    draw(world);
    world
}

/// The player of `seat` among four.
fn at_seat(world: World, seat: u8) -> ContractAddress {
    let mut k = 0;
    loop {
        let (_, _, s, _) = tournament(world).place_of(player(k), WEEK);
        if s == seat {
            break player(k);
        }
        k += 1;
    }
}

#[test]
#[should_panic(expected: 'Tournament: knocked out')]
fn test_a_lost_match_ends_the_run() {
    let world = four_players();
    let (a, b) = (at_seat(world, 0), at_seat(world, 16));
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, a, 5, 1);
    record(world, a, 5, 1, 100, on_day(5, 20));
    enter(world, b, 5, 2);
    record(world, b, 5, 2, 200, on_day(5, 30));
    start_cheat_block_timestamp_global(on_day(6, 10));
    enter(world, a, 6, 3);
}

#[test]
fn test_a_record_that_matches_no_entry_changes_nothing() {
    let world = four_players();
    let a = at_seat(world, 0);
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, a, 5, 1);
    // Another game id, another round, an unregistered player: ignored, no revert
    record(world, a, 5, 2, 900, on_day(5, 20));
    record(world, a, 4, 1, 900, on_day(5, 20));
    record(world, player(9), 5, 1, 900, on_day(5, 20));
    let duel = tournament(world).duel(WEEK, 0, 0, 5, 0);
    assert_eq!((duel.game_id, duel.score, duel.time), (1, 0, 0));
    // The game's own result, once
    let mut spy = spy_events();
    record(world, a, 5, 1, 300, on_day(5, 30));
    record(world, a, 5, 1, 999, on_day(5, 40));
    assert_eq!(tournament(world).duel(WEEK, 0, 0, 5, 0).score, 300);
    let recorded = TournamentRecorded {
        week: WEEK, player: a, round: 5, game_id: 1, score: 300, time: on_day(5, 30),
    };
    spy
        .assert_emitted(
            @array![
                (
                    world.tournament,
                    Tournament::Event::TournamentEvent(
                        TournamentEvent::TournamentRecorded(recorded),
                    ),
                ),
            ],
        );
}

/// An entered game never recorded counts 0, at the latest: it beats no game, loses to a 0.
#[test]
fn test_an_unrecorded_game_counts_zero() {
    let world = four_players();
    let (a, c, d) = (at_seat(world, 0), at_seat(world, 32), at_seat(world, 48));
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, a, 5, 1);
    enter(world, c, 5, 2);
    enter(world, d, 5, 3);
    record(world, d, 5, 3, 0, on_day(5, 20));
    // a (unrecorded) beats seat 16 (absent); d (0, recorded) beats c (unrecorded)
    start_cheat_block_timestamp_global(on_day(6, 10));
    enter(world, a, 6, 4);
    enter(world, d, 6, 5);
    start_cheat_block_timestamp_global(on_day(7, 10));
    assert_eq!(claim(world, a), 300);
    assert_eq!(claim(world, d), 150);
    assert_eq!(claim(world, c), 80);
}

/// A weekly schedule of the Tournament from week `since`, as the default one numbers it.
fn weekly_from(since: u32) -> Schedule {
    Schedule {
        origin: FIRST_MONDAY_S + since.into() * WEEK_S.into(),
        since,
        period: WEEK_S,
        window_days: 0,
        phase_day_1: 1,
        phase_day_2: 0,
        phase_day_3: 0,
        phase_day_4: 0,
        every: 1,
        phase_of_cycle: 0,
    }
}

/// The owner changes the calendar twice after a week: the stored felt keeps no schedule that
/// numbers that week any more, and its run is still claimed (from the start its draw kept).
#[test]
fn test_a_claim_outlives_two_calendar_changes() {
    let world = four_players();
    let a = at_seat(world, 0);
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, a, 5, 1);
    let admin = ISchedulableAdminDispatcher { contract_address: world.tournament };
    start_cheat_caller_address(world.tournament, OWNER());
    start_cheat_block_timestamp_global(on_day(7, 10));
    admin.set_schedule(SCHEDULE_TOURNAMENT, weekly_from(WEEK + 2));
    start_cheat_block_timestamp_global(on_day(14, 10));
    admin.set_schedule(SCHEDULE_TOURNAMENT, weekly_from(WEEK + 3));
    stop_cheat_caller_address(world.tournament);
    // a won round 5 against an empty seat and did not play the final: 150
    assert_eq!(claim(world, a), 150);
}

#[test]
#[should_panic(expected: 'Tournament: run not over')]
fn test_claim_after_the_run() {
    let world = four_players();
    let a = at_seat(world, 0);
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, a, 5, 1);
    record(world, a, 5, 1, 100, on_day(5, 20));
    // a won round 5 and may play the final: not over before its end
    start_cheat_block_timestamp_global(on_day(6, 10));
    claim(world, a);
}

#[test]
#[should_panic(expected: 'Tournament: claimed')]
fn test_claim_once() {
    let world = four_players();
    let a = at_seat(world, 0);
    start_cheat_block_timestamp_global(on_day(5, 10));
    enter(world, a, 5, 1);
    start_cheat_block_timestamp_global(on_day(7, 10));
    claim(world, a);
    claim(world, a);
}

#[test]
#[should_panic(expected: 'Tournament: no game played')]
fn test_no_cobbles_without_a_game() {
    let world = four_players();
    start_cheat_block_timestamp_global(on_day(7, 10));
    claim(world, player(0));
}

// The calls, with the real `Trial` and `Matchmaker`

#[test]
fn test_a_week_through_trial_and_matchmaker() {
    let world = world('WORD');
    // `Matchmaker`'s league: the player of 10 (group 4) joined and given its crowns
    let account = world.account;
    let missions = deploy("Missions", array![OWNER().into()]);
    wire(missions, account);
    let provider = deploy("MockVrfProvider", array![]);
    let matchmaker = deploy(
        "Matchmaker", array![OWNER().into(), missions.into(), account.into(), provider.into()],
    );
    start_cheat_caller_address(matchmaker, OWNER());
    IMatchmakerAdminDispatcher { contract_address: matchmaker }.set_operator(OPERATOR(), true);
    stop_cheat_caller_address(matchmaker);
    // As `Matchmaker`'s own tests wire it: it reports to `Missions` and spends and credits on
    // `Account`
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(missions);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_spender(matchmaker, true);
    IAccountDispatcher { contract_address: account }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(account);
    start_cheat_caller_address(matchmaker, OPERATOR());
    let mm = IMatchmakerDispatcher { contract_address: matchmaker };
    mm.join(player(0));
    mm.join(player(1));
    mm.set_crowns(player(0), floor_of(10));
    mm.set_crowns(player(1), floor_of(10));
    stop_cheat_caller_address(matchmaker);
    // `Trial` on `Engine`, the Tournament the organiser of its kind
    let trial = deploy("Trial", array![OWNER().into(), engine_class()]);
    set_mock_vrf(trial);
    start_cheat_caller_address(trial, OWNER());
    ITrialWiringDispatcher { contract_address: trial }
        .set_organiser(KIND_TOURNAMENT, world.tournament);
    stop_cheat_caller_address(trial);
    start_cheat_caller_address(world.tournament, OWNER());
    let wiring = ITournamentWiringDispatcher { contract_address: world.tournament };
    wiring.set_trial(trial);
    wiring.set_matchmaker(matchmaker);
    stop_cheat_caller_address(world.tournament);
    // Monday: both register in Gold (group 4), read from `Matchmaker`
    start_cheat_caller_address(world.tournament, player(0));
    tournament(world).register();
    start_cheat_caller_address(world.tournament, player(1));
    tournament(world).register();
    stop_cheat_caller_address(world.tournament);
    assert_eq!(tournament(world).entrant(player(0), WEEK).group, 4);
    assert_eq!(tournament(world).count(WEEK, 4), 2);
    // Tuesday: the draw; two players meet in the final only
    start_cheat_block_timestamp_global(on_day(1, 10));
    draw(world);
    // Sunday: each starts the final's game and surrenders it, the first earlier (0 each: the
    // earlier game goes through)
    let play = ITrialDispatcher { contract_address: trial };
    let mut k = 0;
    while k < 2 {
        start_cheat_block_timestamp_global(on_day(6, 100 + k.into() * 100));
        next_tx();
        start_cheat_caller_address(trial, player(k));
        let game_id = play.start(context(6));
        next_tx();
        play.surrender(game_id);
        stop_cheat_caller_address(trial);
        next_tx();
        k += 1;
    }
    assert_eq!(tournament(world).entrant(player(1), WEEK).last, 6);
    // Gold's two are carried down to Wood (under 16, nobody below): the group played in is 0
    let (into, bracket, seat, _) = tournament(world).place_of(player(0), WEEK);
    assert_eq!(into, 0);
    // Both games recorded by `Trial`'s surrender, each on its side of the final
    let side = seat / 32;
    let mine = tournament(world).duel(WEEK, into, bracket, 6, side);
    let theirs = tournament(world).duel(WEEK, into, bracket, 6, side ^ 1);
    assert(mine.time == on_day(6, 100), 'player 0 recorded');
    assert(theirs.time == on_day(6, 200), 'player 1 recorded');
    // The next Monday: the final's winner (`rules::beats`: the higher score, then the earlier
    // game, player 0's) is the champion, 300 on `Account`, the other the finalist, 150
    start_cheat_block_timestamp_global(on_day(7, 10));
    let (first, second) = if beats(mine, theirs, side == 0) {
        (player(0), player(1))
    } else {
        (player(1), player(0))
    };
    if mine.score == theirs.score {
        assert(first == player(0), 'the earlier game');
    }
    assert_eq!(claim(world, first), 300);
    assert_eq!(claim(world, second), 150);
    assert_eq!(cobbles_of(world, first), 300);
    assert_eq!(cobbles_of(world, second), 150);
}
