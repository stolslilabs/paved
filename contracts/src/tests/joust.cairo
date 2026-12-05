//! The Joust in `Guild` (#1196, C4; `docs/architecture/joust.md`, "On chain").
//!
//! - Parity with game-core (`contracts/fixtures/joust.json`, `packages/game-core/scripts/
//!   joust-fixture.ts`): the bands, every win's rating change from -1,000 to 1,000 and the three
//!   outcomes at ratings of every band, the top ten kept as games end against `joustScore`, the
//!   outcomes, the pairings (each guild's opponent from its index, against `joustDraw`); and two
//!   whole weeks of seven guilds played through the contract, `Trial`'s side cheated: each guild
//!   registers, the week is paired with the fixture's word, each game is entered and recorded,
//!   each joust settled and each Cobble claimed as game-core plays them, the ratings carried from
//!   the first week to the second.
//! - The rules: registration in its phase, by an Officer or the Leader, once, the last joust
//!   settled; the pairing once, after it; an entry from `Trial` only, on its day, for a member
//!   since before the draw of a registered guild, one game open, three a week; a `record` that
//!   matches no open game changes nothing; the settlement once a pair, after the week; the claim
//!   once, settled, with a game finished.
//! - The calls, with the real `Trial`: a game's start and end each make one call to `Guild`.

use core::dict::{Felt252Dict, Felt252DictTrait};
use core::poseidon::poseidon_hash_span;
use paved::components::guild::{IGuildDispatcher, IGuildDispatcherTrait};
use paved::components::joust::{
    IJoustDispatcher, IJoustDispatcherTrait, IJoustSafeDispatcher, IJoustSafeDispatcherTrait,
};
use paved::components::schedulable::{ISchedulableAdminDispatcher, ISchedulableAdminDispatcherTrait};
use paved::guild::rules::OFFICER;
use paved::joust::rules::{
    BANDS, BYE, BandDraw, DRAW, LOSS, Place, Score, WIN, band_of, cobbles, draw_bands, opponent,
    outcome, rank, rating_change, total_of, win_change,
};
use paved::mocks::level::{ILevelMockDispatcher, ILevelMockDispatcherTrait};
use paved::ports::organiser::{
    IOrganiserDispatcher, IOrganiserDispatcherTrait, IOrganiserSafeDispatcher,
    IOrganiserSafeDispatcherTrait, pack_entry, pack_result,
};
use paved::ports::purse::{IPurseDispatcher, IPurseDispatcherTrait};
use paved::schedule::clock::{DAY_S, FIRST_MONDAY_S, KIND_JOUST as SCHEDULE_JOUST, Schedule, WEEK_S};
use paved::systems::guild::{IGuildWiringDispatcher, IGuildWiringDispatcherTrait};
use paved::systems::trial::{
    ITrialDispatcher, ITrialDispatcherTrait, ITrialWiringDispatcher, ITrialWiringDispatcherTrait,
};
use paved::tests::setup::setup::{engine_class, next_tx, set_mock_vrf};
use paved::trial::context::{Context, KIND_JOUST, KIND_TOURNAMENT, pack};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, declare, start_cheat_block_timestamp_global,
    start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

/// The first week of the tests and its first second (Monday 00:00 UTC on the default calendar).
const WEEK: u32 = 3_000;
/// Signed numbers in the fixture are written plus this.
const OFFSET: u32 = 100_000;

fn week_start(week: u32) -> u64 {
    FIRST_MONDAY_S + week.into() * WEEK_S.into()
}

/// A second of `week`'s day `day` (0 Monday, 4 Friday: the joust opens).
fn on_day(week: u32, day: u8, second: u64) -> u64 {
    week_start(week) + day.into() * DAY_S + second
}

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn TRIAL() -> ContractAddress {
    'TRIAL'.try_into().unwrap()
}

/// Member `k` of the `g`-th guild of a test (its leader is member 0).
fn member(g: u32, k: u32) -> ContractAddress {
    ('JOUSTER' + (g * 100 + k).into()).try_into().unwrap()
}

/// The names of the guilds of a test.
fn name_of(g: u32) -> felt252 {
    let names = array!['Alpha', 'Bravo', 'Charlie', 'Delta', 'Echo', 'Foxtrot', 'Golf', 'Hotel'];
    *names.at(g)
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

#[derive(Copy, Drop)]
struct World {
    guild: ContractAddress,
    level: ContractAddress,
    purse: ContractAddress,
}

/// `Guild` with its levels from a stand-in, `TRIAL` its `Trial`; Monday of `WEEK`.
fn world() -> World {
    start_cheat_block_timestamp_global(on_day(WEEK, 0, 100));
    let level = deploy("LevelMock", array![]);
    let standing = deploy("StandingMock", array![]);
    let purse = deploy("PurseMock", array![]);
    let guild = deploy("Guild", array![OWNER().into()]);
    let wiring = IGuildWiringDispatcher { contract_address: guild };
    start_cheat_caller_address(guild, OWNER());
    wiring.set_account(level);
    wiring.set_matchmaker(standing);
    wiring.set_trial(TRIAL());
    stop_cheat_caller_address(guild);
    next_tx();
    World { guild, level, purse }
}

fn joust(w: World) -> IJoustDispatcher {
    IJoustDispatcher { contract_address: w.guild }
}

fn safe(w: World) -> IJoustSafeDispatcher {
    IJoustSafeDispatcher { contract_address: w.guild }
}

/// The Cobbles are credited on the purse stand-in from now on (the levels were read for the
/// creations).
fn pay_on_purse(w: World) {
    start_cheat_caller_address(w.guild, OWNER());
    IGuildWiringDispatcher { contract_address: w.guild }.set_account(w.purse);
    stop_cheat_caller_address(w.guild);
}

/// The VRF provider of the next pairing answers `word`.
fn set_word(w: World, word: felt252) {
    let vrf = deploy("FixedVrfProvider", array![word]);
    start_cheat_caller_address(w.guild, OWNER());
    IGuildWiringDispatcher { contract_address: w.guild }.set_vrf_provider(vrf);
    stop_cheat_caller_address(w.guild);
}

/// Guild `g` (id `g + 1` when founded in order), led by its member 0, with `members` in all.
fn found(w: World, g: u32, members: u32) -> u32 {
    let leader = member(g, 0);
    ILevelMockDispatcher { contract_address: w.level }.set_level(leader.into(), 2);
    let guilds = IGuildDispatcher { contract_address: w.guild };
    start_cheat_caller_address(w.guild, leader);
    let id = guilds.create(name_of(g), 0x08000000, 1, 0, 0);
    let mut k = 1;
    while k < members {
        start_cheat_caller_address(w.guild, member(g, k));
        guilds.join(id);
        k += 1;
    }
    stop_cheat_caller_address(w.guild);
    id
}

fn register(w: World, who: ContractAddress, guild_id: u32) -> u32 {
    start_cheat_caller_address(w.guild, who);
    let week = joust(w).register(guild_id);
    stop_cheat_caller_address(w.guild);
    week
}

fn pair(w: World, week: u32) {
    next_tx();
    joust(w).pair(week);
    next_tx();
}

fn context(week: u32, day: u8) -> u64 {
    pack(Context { kind: KIND_JOUST, period: week, sub: day })
}

fn organiser(w: World) -> IOrganiserDispatcher {
    IOrganiserDispatcher { contract_address: w.guild }
}

/// `Trial` admits `who` to `game_id` on `day` of `week`; returns the week's end.
fn enter(w: World, who: ContractAddress, week: u32, day: u8, game_id: u32) -> u64 {
    start_cheat_caller_address(w.guild, TRIAL());
    let ends = organiser(w).enter(who, pack_entry(context(week, day), game_id));
    stop_cheat_caller_address(w.guild);
    ends
}

/// `Trial` records `game_id` of `who` with `score`.
fn record(w: World, who: ContractAddress, week: u32, day: u8, game_id: u32, score: u32) {
    start_cheat_caller_address(w.guild, TRIAL());
    organiser(w).record(who, pack_result(context(week, day), game_id, score, 0));
    stop_cheat_caller_address(w.guild);
}

fn claim(w: World, who: ContractAddress, week: u32) -> u32 {
    start_cheat_caller_address(w.guild, who);
    let cobbles = joust(w).claim(week);
    stop_cheat_caller_address(w.guild);
    cobbles
}

fn cobbles_of(w: World, who: ContractAddress) -> u64 {
    IPurseDispatcher { contract_address: w.purse }.credit(who.into(), 0)
}

fn expect<T, +Drop<T>>(result: Result<T, Array<felt252>>, err: felt252) {
    match result {
        Result::Ok(_) => panic!("expected {}", err),
        Result::Err(data) => assert_eq!(*data.at(0), err),
    }
}

// Parity with game-core: its keys in alphabetical order (`read_json`), arrays flattened

#[derive(Drop, Serde)]
struct JoustFixture {
    bands: Array<u32>,
    elo: Array<u32>,
    outcomes: Array<u32>,
    pairings: Array<u32>,
    scores: Array<u32>,
    version: u32,
    weeks: Array<u32>,
    wins: Array<u32>,
}

fn fixture() -> JoustFixture {
    FileParser::<JoustFixture>::parse_json(@FileTrait::new("fixtures/joust.json")).unwrap()
}

fn signed(value: u32) -> i32 {
    let value: felt252 = value.into() - OFFSET.into();
    value.try_into().unwrap()
}

fn poseidon_of(s: u32) -> felt252 {
    poseidon_hash_span(array![s.into()].span())
}

/// A cursor over a fixture's array.
#[derive(Copy, Drop)]
struct Cursor {
    values: Span<u32>,
    at: u32,
}

#[generate_trait]
impl CursorImpl of CursorTrait {
    fn next(ref self: Cursor) -> u32 {
        let value = *self.values.at(self.at);
        self.at += 1;
        value
    }

    fn done(self: @Cursor) -> bool {
        *self.at >= (*self.values).len()
    }
}

#[test]
fn test_parity_bands_and_ratings() {
    let fixture = fixture();
    let bands = fixture.bands.span();
    let mut at = 0;
    while at < bands.len() {
        assert_eq!(band_of(signed(*bands.at(at))).into(), *bands.at(at + 1));
        at += 2;
    }
    let wins = fixture.wins.span();
    assert_eq!(wins.len(), 2 * 2_001);
    let mut at = 0;
    while at < wins.len() {
        let change: felt252 = win_change(signed(*wins.at(at))).into();
        assert_eq!(change, (*wins.at(at + 1)).into());
        at += 2;
    }
    let elo = fixture.elo.span();
    let mut at = 0;
    while at < elo.len() {
        let (own, theirs) = (signed(*elo.at(at)), signed(*elo.at(at + 1)));
        let result: u8 = (*elo.at(at + 2)).try_into().unwrap();
        assert_eq!(rating_change(own, theirs, result), signed(*elo.at(at + 3)));
        at += 4;
    }
}

#[test]
fn test_parity_scores_and_outcomes() {
    let fixture = fixture();
    let mut cursor = Cursor { values: fixture.scores.span(), at: 0 };
    let mut cases = 0;
    while !cursor.done() {
        // Each game as it ends: the member's best, then the top ten
        let games = cursor.next();
        let mut bests: Felt252Dict<u32> = Default::default();
        let mut scored: Felt252Dict<u8> = Default::default();
        let mut top: Array<Place> = array![];
        let mut eleventh: u32 = 0;
        let mut played: u32 = 0;
        let mut g = 0;
        while g < games {
            let member: u8 = cursor.next().try_into().unwrap();
            let score = cursor.next();
            let first = scored.get(member.into()) == 0;
            if first || score > bests.get(member.into()) {
                if first {
                    played += 1;
                }
                scored.insert(member.into(), 1);
                bests.insert(member.into(), score);
                let (next, e) = rank(top.span(), member, score, eleventh);
                top = next;
                eleventh = e;
            }
            g += 1;
        }
        assert_eq!(total_of(top.span()), cursor.next().into());
        assert_eq!(eleventh, cursor.next());
        assert_eq!(played, cursor.next());
        cases += 1;
    }
    assert_eq!(cases, 8);
    let rows = fixture.outcomes.span();
    let mut at = 0;
    while at < rows.len() {
        let row = rows.slice(at, 7);
        assert_eq!(outcome(score_at(row, 0), score_at(row, 3)).into(), *row.at(6));
        at += 7;
    }
    assert_eq!(cobbles(WIN), 50);
    assert_eq!(cobbles(BYE), 50);
    assert_eq!(cobbles(LOSS), 15);
    assert_eq!(cobbles(DRAW), 15);
}

/// The score of a row of `outcomes` from its field `i`: the total, the 11th, the players.
fn score_at(row: Span<u32>, i: u32) -> Score {
    Score {
        total: (*row.at(i)).into(),
        eleventh: *row.at(i + 1),
        played: (*row.at(i + 2)).try_into().unwrap(),
    }
}

#[test]
fn test_parity_pairings() {
    let fixture = fixture();
    let mut cursor = Cursor { values: fixture.pairings.span(), at: 0 };
    let mut weeks = 0;
    while !cursor.done() {
        let s = cursor.next();
        let guilds = cursor.next();
        // Each guild's band and index, in registration order
        let mut counts: Felt252Dict<u32> = Default::default();
        let mut places: Array<(u8, u32)> = array![];
        let mut g = 0;
        while g < guilds {
            let band: u8 = cursor.next().try_into().unwrap();
            let index = counts.get(band.into());
            counts.insert(band.into(), index + 1);
            places.append((band, index));
            g += 1;
        }
        let mut count_list: Array<u32> = array![];
        let mut b: u8 = 0;
        while b < BANDS {
            count_list.append(counts.get(b.into()));
            b += 1;
        }
        let draws = draw_bands(count_list.span(), poseidon_of(s));
        let mut g = 0;
        while g < guilds {
            let expected = cursor.next();
            let (band, index) = *places.at(g);
            let draw = draw_of(draws.span(), band);
            let found = match opponent(band, @draw, index) {
                Option::None => 0,
                Option::Some(theirs) => 1 + position_of(places.span(), theirs),
            };
            assert_eq!(found, expected);
            g += 1;
        }
        weeks += 1;
    }
    assert_eq!(weeks, 7);
}

fn draw_of(draws: Span<(u8, BandDraw)>, band: u8) -> BandDraw {
    for entry in draws {
        let (b, draw) = *entry;
        if b == band {
            return draw;
        }
    }
    core::panic_with_felt252('no draw')
}

fn position_of(places: Span<(u8, u32)>, place: (u8, u32)) -> u32 {
    let mut i = 0;
    while i < places.len() {
        if *places.at(i) == place {
            return i;
        }
        i += 1;
    }
    core::panic_with_felt252('no place')
}

/// A guild of a fixture's week: its index in the fixture, its members' games (score + 1, 0
/// unfinished).
#[derive(Drop)]
struct Side {
    guild: u32,
    games: Array<Span<u32>>,
}

/// Plays the next week of the fixture's `cursor` through the contract, `week` its number.
fn play_week(w: World, ref cursor: Cursor, week: u32) {
    let s = cursor.next();
    let count = cursor.next();
    let mut sides: Array<Side> = array![];
    let mut g = 0;
    while g < count {
        let guild = cursor.next();
        let members = cursor.next();
        let mut games: Array<Span<u32>> = array![];
        let mut k = 0;
        while k < members {
            let n = cursor.next();
            let mut list: Array<u32> = array![];
            let mut j = 0;
            while j < n {
                list.append(cursor.next());
                j += 1;
            }
            games.append(list.span());
            k += 1;
        }
        sides.append(Side { guild, games });
        g += 1;
    }
    // Monday: each guild registered by its leader, in the fixture's order
    start_cheat_block_timestamp_global(on_day(week, 0, 100));
    for side in sides.span() {
        assert_eq!(register(w, member(*side.guild, 0), *side.guild + 1), week);
    }
    // Friday: the pairing with the week's word
    start_cheat_block_timestamp_global(on_day(week, 4, 10));
    set_word(w, poseidon_of(s));
    pair(w, week);
    // Friday to Sunday: game `j` of each member on day `4 + j`
    let mut game_id: u32 = week * 1_000;
    let mut day: u8 = 4;
    while day < 7 {
        start_cheat_block_timestamp_global(on_day(week, day, 3_600));
        for side in sides.span() {
            let mut k = 0;
            while k < side.games.len() {
                let games = *side.games.at(k);
                let j: u32 = (day - 4).into();
                if j < games.len() {
                    let who = member(*side.guild, k);
                    game_id += 1;
                    let ends = enter(w, who, week, day, game_id);
                    assert_eq!(ends, week_start(week + 1));
                    let result = *games.at(j);
                    if result != 0 {
                        record(w, who, week, day, game_id, result - 1);
                    }
                }
                k += 1;
            }
        }
        day += 1;
    }
    // The next Monday: each joust settled (once a pair), as game-core played it
    start_cheat_block_timestamp_global(on_day(week + 1, 0, 50));
    for side in sides.span() {
        let id = *side.guild + 1;
        if joust(w).team(week, id).outcome == 0 {
            joust(w).settle(week, id);
        }
    }
    for side in sides.span() {
        let id = *side.guild + 1;
        // The opponent's guild id (its index in the fixture + 1), 0 a bye
        assert_eq!(joust(w).opponent_of(week, id), cursor.next());
        let team = joust(w).team(week, id);
        assert_eq!(team.total, cursor.next().into());
        assert_eq!(team.eleventh, cursor.next());
        assert_eq!(team.played.into(), cursor.next());
        assert_eq!(team.outcome.into(), cursor.next());
        assert_eq!(joust(w).rating(id), signed(cursor.next()));
    }
    // Each member's Cobbles: claimed once, none for a member with no game finished
    for side in sides.span() {
        let mut k = 0;
        while k < side.games.len() {
            let who = member(*side.guild, k);
            let expected = cursor.next();
            if expected == 0 {
                assert(!joust(w).jouster(who, week).scored, 'nothing to claim');
            } else {
                let before = cobbles_of(w, who);
                assert_eq!(claim(w, who, week), expected);
                assert_eq!(cobbles_of(w, who), before + expected.into());
            }
            k += 1;
        }
    }
}

#[test]
fn test_parity_two_weeks_through_the_contract() {
    let w = world();
    // Seven guilds of 12, 3, 4, 4, 2, 5 and 1 members, founded on the first Monday
    let sizes = array![12, 3, 4, 4, 2, 5, 1];
    let mut g = 0;
    while g < sizes.len() {
        assert_eq!(found(w, g, *sizes.at(g)), g + 1);
        g += 1;
    }
    pay_on_purse(w);
    let fixture = fixture();
    let mut cursor = Cursor { values: fixture.weeks.span(), at: 0 };
    play_week(w, ref cursor, WEEK);
    // The second week pairs in two bands: the ratings moved by the first
    play_week(w, ref cursor, WEEK + 1);
    assert(cursor.done(), 'two weeks');
}

// The rules

/// A world with guild 1 (`members` members) registered for `WEEK`, on Friday, paired.
fn paired(members: u32) -> World {
    let w = world();
    found(w, 0, members);
    pay_on_purse(w);
    register(w, member(0, 0), 1);
    start_cheat_block_timestamp_global(on_day(WEEK, 4, 10));
    set_word(w, 'WORD');
    pair(w, WEEK);
    w
}

#[test]
#[feature("safe_dispatcher")]
fn test_registration_refusals() {
    let w = world();
    found(w, 0, 3);
    found(w, 1, 1);
    // A Recruit, a member of another guild
    start_cheat_caller_address(w.guild, member(0, 1));
    expect(safe(w).register(1), 'Joust: officer or leader');
    start_cheat_caller_address(w.guild, member(1, 0));
    expect(safe(w).register(1), 'Joust: not in the guild');
    // An Officer registers; once a week
    start_cheat_caller_address(w.guild, member(0, 0));
    IGuildDispatcher { contract_address: w.guild }.promote(member(0, 1));
    IGuildDispatcher { contract_address: w.guild }.promote(member(0, 1));
    IGuildDispatcher { contract_address: w.guild }.promote(member(0, 1));
    stop_cheat_caller_address(w.guild);
    assert_eq!(
        IGuildDispatcher { contract_address: w.guild }.membership(member(0, 1)).rank, OFFICER,
    );
    assert_eq!(register(w, member(0, 1), 1), WEEK);
    start_cheat_caller_address(w.guild, member(0, 0));
    expect(safe(w).register(1), 'Joust: registered');
    let team = joust(w).team(WEEK, 1);
    assert(team.registered, 'registered');
    assert_eq!(team.band, 10);
    assert_eq!(joust(w).band_count(WEEK, 10), 1);
    // Friday: closed; the week paired
    start_cheat_block_timestamp_global(on_day(WEEK, 4, 0));
    start_cheat_caller_address(w.guild, member(1, 0));
    expect(safe(w).register(2), 'Joust: registration closed');
    stop_cheat_caller_address(w.guild);
    set_word(w, 'WORD');
    pair(w, WEEK);
    // The next week: the last joust not settled; settled, the guild registers again
    start_cheat_block_timestamp_global(on_day(WEEK + 1, 1, 0));
    start_cheat_caller_address(w.guild, member(0, 0));
    expect(safe(w).register(1), 'Joust: last joust not settled');
    stop_cheat_caller_address(w.guild);
    // Alone: a bye, a win that moves no rating
    assert_eq!(joust(w).settle(WEEK, 1), BYE);
    assert_eq!(joust(w).rating(1), 1_000);
    expect(safe(w).settle(WEEK, 1), 'Joust: settled');
    assert_eq!(register(w, member(0, 0), 1), WEEK + 1);
}

/// A week nobody paired before its end never happened: it can no longer be paired, and its guilds
/// register again with their rating unmoved.
#[test]
#[feature("safe_dispatcher")]
fn test_a_week_never_paired_never_happened() {
    let w = world();
    found(w, 0, 1);
    register(w, member(0, 0), 1);
    set_word(w, 'WORD');
    start_cheat_block_timestamp_global(on_day(WEEK + 1, 0, 10));
    next_tx();
    expect(safe(w).pair(WEEK), 'Joust: joust not open');
    expect(safe(w).settle(WEEK, 1), 'Joust: not paired');
    assert_eq!(register(w, member(0, 0), 1), WEEK + 1);
    assert_eq!(joust(w).rating(1), 1_000);
}

#[test]
#[feature("safe_dispatcher")]
fn test_pairing_refusals() {
    let w = world();
    found(w, 0, 1);
    register(w, member(0, 0), 1);
    set_word(w, 'WORD');
    next_tx();
    // Before Friday: registration is open
    start_cheat_block_timestamp_global(on_day(WEEK, 3, 86_399));
    expect(safe(w).pair(WEEK), 'Joust: registration open');
    start_cheat_block_timestamp_global(on_day(WEEK, 4, 0));
    pair(w, WEEK);
    expect(safe(w).pair(WEEK), 'Joust: already paired');
    let slot = joust(w).joust_week(WEEK);
    assert(slot.paired, 'paired');
    assert_eq!(slot.opens, on_day(WEEK, 4, 0));
    assert_eq!(slot.ends, week_start(WEEK + 1));
    assert_eq!(joust(w).opponent_of(WEEK, 1), 0);
    // Not over: no settlement
    expect(safe(w).settle(WEEK, 1), 'Joust: not over');
}

#[test]
#[feature("safe_dispatcher")]
fn test_entry_refusals() {
    let w = world();
    found(w, 0, 3);
    found(w, 1, 1);
    register(w, member(0, 0), 1);
    let organiser = IOrganiserSafeDispatcher { contract_address: w.guild };
    let entry = pack_entry(context(WEEK, 4), 1);
    // Friday, not paired
    start_cheat_block_timestamp_global(on_day(WEEK, 4, 10));
    start_cheat_caller_address(w.guild, TRIAL());
    expect(organiser.enter(member(0, 1), entry), 'Joust: not paired');
    stop_cheat_caller_address(w.guild);
    set_word(w, 'WORD');
    pair(w, WEEK);
    // Not `Trial`; not a Joust; not the day; in no guild; a guild not registered
    expect(organiser.enter(member(0, 1), entry), 'Joust: not Trial');
    start_cheat_caller_address(w.guild, TRIAL());
    let tournament = pack(Context { kind: KIND_TOURNAMENT, period: WEEK, sub: 4 });
    expect(organiser.enter(member(0, 1), pack_entry(tournament, 1)), 'Joust: wrong kind');
    expect(organiser.enter(member(0, 1), pack_entry(context(WEEK, 5), 1)), 'Joust: not the day');
    expect(organiser.enter('NOBODY'.try_into().unwrap(), entry), 'Joust: in no guild');
    expect(organiser.enter(member(1, 0), entry), 'Joust: not registered');
    stop_cheat_caller_address(w.guild);
    // Joined after Friday 00:00
    start_cheat_caller_address(w.guild, member(0, 9));
    IGuildDispatcher { contract_address: w.guild }.join(1);
    start_cheat_caller_address(w.guild, TRIAL());
    expect(organiser.enter(member(0, 9), entry), 'Joust: joined after the draw');
    // One game open at a time, three a week
    assert_eq!(enter(w, member(0, 1), WEEK, 4, 1), week_start(WEEK + 1));
    start_cheat_caller_address(w.guild, TRIAL());
    expect(organiser.enter(member(0, 1), pack_entry(context(WEEK, 4), 2)), 'Joust: a game is open');
    record(w, member(0, 1), WEEK, 4, 1, 300);
    enter(w, member(0, 1), WEEK, 4, 2);
    record(w, member(0, 1), WEEK, 4, 2, 200);
    enter(w, member(0, 1), WEEK, 4, 3);
    record(w, member(0, 1), WEEK, 4, 3, 400);
    start_cheat_caller_address(w.guild, TRIAL());
    expect(organiser.enter(member(0, 1), pack_entry(context(WEEK, 4), 4)), 'Joust: no game left');
    stop_cheat_caller_address(w.guild);
    let jouster = joust(w).jouster(member(0, 1), WEEK);
    assert_eq!(jouster.games, 3);
    assert_eq!(jouster.best, 400);
    assert_eq!(joust(w).top(WEEK, 1), array![Place { score: 400, member: 1 }]);
    // After the week's end: not open
    start_cheat_block_timestamp_global(week_start(WEEK + 1));
    start_cheat_caller_address(w.guild, TRIAL());
    expect(organiser.enter(member(0, 2), pack_entry(context(WEEK, 7), 9)), 'Joust: joust not open');
}

/// A calendar of a fortnight open 7 days, the joust from day 4: a game is refused once the window
/// closes, and `Trial` is told the window's end, not the period's.
#[test]
#[feature("safe_dispatcher")]
fn test_the_joust_ends_with_the_calendar_window() {
    let w = world();
    found(w, 0, 2);
    // From week `WEEK + 1` (period `WEEK + 1` of the new calendar): 14 days, 7 open
    let since = WEEK + 1;
    let start = week_start(since);
    let schedule = Schedule {
        origin: start,
        since,
        period: 2 * WEEK_S,
        window_days: 7,
        phase_day_1: 4,
        phase_day_2: 0,
        phase_day_3: 0,
        phase_day_4: 0,
        every: 1,
        phase_of_cycle: 0,
    };
    start_cheat_caller_address(w.guild, OWNER());
    ISchedulableAdminDispatcher { contract_address: w.guild }
        .set_schedule(SCHEDULE_JOUST, schedule);
    stop_cheat_caller_address(w.guild);
    start_cheat_block_timestamp_global(start + DAY_S);
    assert_eq!(register(w, member(0, 0), 1), since);
    start_cheat_block_timestamp_global(start + 4 * DAY_S + 10);
    set_word(w, 'WORD');
    pair(w, since);
    assert_eq!(joust(w).joust_week(since).ends, start + 7 * DAY_S);
    // Day 6: open, the game ends with the window
    start_cheat_block_timestamp_global(start + 6 * DAY_S + 10);
    assert_eq!(enter(w, member(0, 1), since, 6, 1), start + 7 * DAY_S);
    record(w, member(0, 1), since, 6, 1, 100);
    // Day 8: the window is closed, though the period goes on
    start_cheat_block_timestamp_global(start + 8 * DAY_S + 10);
    let organiser = IOrganiserSafeDispatcher { contract_address: w.guild };
    start_cheat_caller_address(w.guild, TRIAL());
    expect(
        organiser.enter(member(0, 1), pack_entry(context(since, 8), 2)), 'Joust: joust not open',
    );
    stop_cheat_caller_address(w.guild);
    // Settled once the window is over
    assert_eq!(joust(w).settle(since, 1), BYE);
}

#[test]
fn test_a_record_that_matches_no_open_game_changes_nothing() {
    let w = paired(2);
    let who = member(0, 1);
    // No game entered: nothing
    record(w, who, WEEK, 4, 7, 500);
    assert(!joust(w).jouster(who, WEEK).scored, 'no game');
    enter(w, who, WEEK, 4, 7);
    // Another game id, another kind: nothing; the game's own: recorded once
    record(w, who, WEEK, 4, 8, 500);
    start_cheat_caller_address(w.guild, TRIAL());
    let tournament = pack(Context { kind: KIND_TOURNAMENT, period: WEEK, sub: 4 });
    organiser(w).record(who, pack_result(tournament, 7, 500, 0));
    stop_cheat_caller_address(w.guild);
    assert(joust(w).jouster(who, WEEK).open, 'still open');
    record(w, who, WEEK, 4, 7, 120);
    record(w, who, WEEK, 4, 7, 900);
    let jouster = joust(w).jouster(who, WEEK);
    assert(!jouster.open && jouster.scored, 'recorded');
    assert_eq!(jouster.best, 120);
    let team = joust(w).team(WEEK, 1);
    assert_eq!(team.total, 120);
    assert_eq!(team.played, 1);
    // A lower score keeps the best
    enter(w, who, WEEK, 4, 9);
    record(w, who, WEEK, 4, 9, 50);
    assert_eq!(joust(w).jouster(who, WEEK).best, 120);
    assert_eq!(joust(w).team(WEEK, 1).total, 120);
}

#[test]
#[should_panic(expected: 'Joust: not Trial')]
fn test_record_from_anyone_else_reverts() {
    let w = paired(2);
    organiser(w).record(member(0, 1), pack_result(context(WEEK, 4), 1, 1, 0));
}

#[test]
#[feature("safe_dispatcher")]
fn test_settlement_and_claim_refusals() {
    let w = world();
    found(w, 0, 2);
    found(w, 1, 2);
    pay_on_purse(w);
    register(w, member(0, 0), 1);
    register(w, member(1, 0), 2);
    start_cheat_block_timestamp_global(on_day(WEEK, 4, 10));
    set_word(w, 'WORD');
    pair(w, WEEK);
    assert_eq!(joust(w).opponent_of(WEEK, 1), 2);
    assert_eq!(joust(w).opponent_of(WEEK, 2), 1);
    // Guild 1 plays 300, guild 2 nothing: a total of zero loses
    enter(w, member(0, 1), WEEK, 4, 1);
    record(w, member(0, 1), WEEK, 4, 1, 300);
    enter(w, member(1, 1), WEEK, 4, 2);
    start_cheat_caller_address(w.guild, member(0, 1));
    expect(safe(w).claim(WEEK), 'Joust: not settled');
    stop_cheat_caller_address(w.guild);
    expect(safe(w).settle(WEEK, 1), 'Joust: not over');
    start_cheat_block_timestamp_global(week_start(WEEK + 1));
    assert_eq!(joust(w).settle(WEEK, 2), LOSS);
    expect(safe(w).settle(WEEK, 1), 'Joust: settled');
    expect(safe(w).settle(WEEK, 3), 'Joust: not registered');
    assert_eq!(joust(w).team(WEEK, 1).outcome, WIN);
    assert_eq!(joust(w).rating(1), 1_016);
    assert_eq!(joust(w).rating(2), 984);
    // The winner's member claims 50 once; a member whose game never ended claims nothing
    assert_eq!(claim(w, member(0, 1), WEEK), 50);
    start_cheat_caller_address(w.guild, member(0, 1));
    expect(safe(w).claim(WEEK), 'Joust: claimed');
    start_cheat_caller_address(w.guild, member(1, 1));
    expect(safe(w).claim(WEEK), 'Joust: no game played');
    stop_cheat_caller_address(w.guild);
    assert_eq!(cobbles_of(w, member(0, 1)), 50);
}

#[test]
fn test_a_week_through_trial() {
    let w = world();
    found(w, 0, 2);
    pay_on_purse(w);
    // `Trial` on `Engine`, `Guild` the organiser of the Joust's kind
    let trial = deploy("Trial", array![OWNER().into(), engine_class()]);
    set_mock_vrf(trial);
    start_cheat_caller_address(trial, OWNER());
    ITrialWiringDispatcher { contract_address: trial }.set_organiser(KIND_JOUST, w.guild);
    stop_cheat_caller_address(trial);
    start_cheat_caller_address(w.guild, OWNER());
    IGuildWiringDispatcher { contract_address: w.guild }.set_trial(trial);
    stop_cheat_caller_address(w.guild);
    register(w, member(0, 0), 1);
    start_cheat_block_timestamp_global(on_day(WEEK, 5, 10));
    set_word(w, 'WORD');
    pair(w, WEEK);
    // Saturday: a member starts the day's game and surrenders it: entered, then recorded
    let play = ITrialDispatcher { contract_address: trial };
    start_cheat_caller_address(trial, member(0, 1));
    let game_id = play.start(context(WEEK, 5));
    next_tx();
    let jouster = joust(w).jouster(member(0, 1), WEEK);
    assert(jouster.open && jouster.game_id == game_id, 'entered');
    play.surrender(game_id);
    stop_cheat_caller_address(trial);
    next_tx();
    let jouster = joust(w).jouster(member(0, 1), WEEK);
    assert(!jouster.open && jouster.scored, 'recorded');
    assert_eq!(joust(w).team(WEEK, 1).played, 1);
    // Alone: a bye; the member claims a win's Cobbles
    start_cheat_block_timestamp_global(week_start(WEEK + 1));
    assert_eq!(joust(w).settle(WEEK, 1), BYE);
    assert_eq!(claim(w, member(0, 1), WEEK), 50);
}
