//! `Masterpiece` (#1198, C6): its boards (`MasterpieceComponent`), the days' cards
//! (`RationComponent`) and the ranking's histogram.
//!
//! - Parity with game-core (`contracts/fixtures/masterpiece.json`, `packages/game-core/scripts/
//!   masterpiece-fixture.ts`): a week of each kind replayed from given words (the opens and the
//!   card in hand, the moves' plans, the masterpiece, the score and the bucket after each, then the
//!   claim); the buckets round their bounds; places by the histogram and their tiers; the tiers.
//! - The rules: a day opened once, a move only on a day opened and with a card in hand, the
//!   period's checks, the histogram moved with the bucket, the claim once, after the week, for a
//!   counted board, by its place.
//! - The calls: an open and a move call nothing but the VRF and the `Engine` class (they play with
//!   no `Account` set); a claim makes one call, to `Account`.

use core::poseidon::poseidon_hash_span;
use paved::components::schedulable::{ISchedulableAdminDispatcher, ISchedulableAdminDispatcherTrait};
use paved::masterpiece::histogram::{FELTS, above_and_total, moved, slot_of};
use paved::masterpiece::packing::{Board, BoardPacking};
use paved::masterpiece::rules::{bucket_of, errors, tier_of};
use paved::ration::rules::plan_of;
use paved::schedule::clock::{
    DAY_S, FIRST_MONDAY_S, KIND_MASTERPIECE, Schedule, WEEK_S, default_of, starts_at,
};
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait};
use paved::systems::masterpiece::{
    IMasterpieceAdminDispatcher, IMasterpieceAdminDispatcherTrait, IMasterpieceDispatcher,
    IMasterpieceDispatcherTrait, IMasterpieceSafeDispatcher, IMasterpieceSafeDispatcherTrait,
};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, declare, load, map_entry_address,
    start_cheat_block_timestamp_global, start_cheat_caller_address,
    start_cheat_transaction_hash_global, stop_cheat_caller_address, store, test_address,
};
use starknet::ContractAddress;

/// The week of the rules' tests (a winter: the city).
const WEEK: u32 = 2976;

/// The storage key, in the test's own contract, of the last transaction hash `next_tx` gave.
const TX_KEY: felt252 = 'MASTERPIECE_TEST_TX';

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn ALICE() -> ContractAddress {
    'ALICE'.try_into().unwrap()
}

fn BOB() -> ContractAddress {
    'BOB'.try_into().unwrap()
}

/// Runs what follows in a transaction of its own (`DrawableComponent` draws once per
/// transaction); this module needs no other test module, so that it builds in a package of its
/// own modules (`scripts/measure.sh`).
fn next_tx() {
    let tx = *load(test_address(), TX_KEY, 1)[0] + 1;
    store(test_address(), TX_KEY, array![tx].span());
    start_cheat_transaction_hash_global(tx);
}

#[derive(Copy, Drop)]
struct World {
    masterpiece: ContractAddress,
    account: ContractAddress,
    vrf: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

fn at(week: u32, day: u32) {
    let time = FIRST_MONDAY_S + week.into() * WEEK_S.into() + day.into() * DAY_S + 100;
    start_cheat_block_timestamp_global(time);
}

/// `Masterpiece` on `Engine` and a VRF provider of one word (set by `set_word`), at `week`'s first
/// day; `wired`: its `Account` set, of which it is a reporter.
fn world(week: u32, wired: bool) -> World {
    at(week, 0);
    let account = deploy("Account", array![OWNER().into()]);
    let engine: felt252 = (*declare("Engine").unwrap().contract_class().class_hash).into();
    let masterpiece = deploy("Masterpiece", array![OWNER().into(), engine]);
    let vrf = deploy("FixedVrfProvider", array![0]);
    start_cheat_caller_address(masterpiece, OWNER());
    let admin = IMasterpieceAdminDispatcher { contract_address: masterpiece };
    admin.set_vrf_provider(vrf);
    if wired {
        admin.set_account(account);
    }
    stop_cheat_caller_address(masterpiece);
    if wired {
        start_cheat_caller_address(account, OWNER());
        IAccountDispatcher { contract_address: account }.set_reporter(masterpiece, true);
        stop_cheat_caller_address(account);
    }
    next_tx();
    World { masterpiece, account, vrf }
}

fn masterpiece(world: World) -> IMasterpieceDispatcher {
    IMasterpieceDispatcher { contract_address: world.masterpiece }
}

fn safe(world: World) -> IMasterpieceSafeDispatcher {
    IMasterpieceSafeDispatcher { contract_address: world.masterpiece }
}

/// The provider's next word.
fn set_word(world: World, word: felt252) {
    store(world.vrf, selector!("word"), array![word].span());
}

/// Day `day`'s word of a fixture's `trial`: `Poseidon(week, day, trial)`.
fn word_of(week: u32, day: u32, trial: u32) -> felt252 {
    poseidon_hash_span(array![week.into(), day.into(), trial.into()].span())
}

fn cobbles_of(world: World, who: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: world.account }.purse(who.into()).cobbles
}

fn open(world: World, who: ContractAddress, period: u32) -> u8 {
    next_tx();
    start_cheat_caller_address(world.masterpiece, who);
    let hand = masterpiece(world).open(period);
    stop_cheat_caller_address(world.masterpiece);
    next_tx();
    hand
}

fn play(world: World, who: ContractAddress, orientation: u8, x: u32, y: u32) -> u32 {
    start_cheat_caller_address(world.masterpiece, who);
    let score = masterpiece(world).play(orientation, x, y);
    stop_cheat_caller_address(world.masterpiece);
    score
}

fn claim(world: World, who: ContractAddress, period: u32) -> u32 {
    start_cheat_caller_address(world.masterpiece, who);
    let cobbles = masterpiece(world).claim(period);
    stop_cheat_caller_address(world.masterpiece);
    cobbles
}

fn board_of(world: World, who: ContractAddress, period: u32) -> Board {
    masterpiece(world).board(who, period)
}

/// Writes `who`'s board of `period` in `Masterpiece`'s storage.
fn write_board(world: World, who: ContractAddress, period: u32, board: Board) {
    let slot = map_entry_address(
        selector!("masterpieces"), array![who.into(), period.into()].span(),
    );
    store(world.masterpiece, slot, array![BoardPacking::pack(board)].span());
}

/// Adds `count` boards to bucket `bucket` of `period`'s histogram, in `Masterpiece`'s storage.
fn add_to_histogram(world: World, period: u32, bucket: u8, count: u32) {
    let (index, _, _) = slot_of(bucket);
    let slot = map_entry_address(
        selector!("histograms"), array![period.into(), index.into()].span(),
    );
    let mut felt = *load(world.masterpiece, slot, 1)[0];
    let mut n = 0;
    while n != count {
        felt = moved(felt, bucket, true);
        n += 1;
    }
    store(world.masterpiece, slot, array![felt].span());
}

fn panic_of(error: Array<felt252>) -> felt252 {
    *error.at(0)
}

fn total_of(counts: Span<u32>) -> u32 {
    let mut total = 0;
    for count in counts {
        total += *count;
    }
    total
}

// Parity with game-core: its keys in alphabetical order (`read_json`), arrays flattened

#[derive(Drop, Serde)]
struct MasterpieceFixture {
    buckets: Array<u32>,
    ranks: Array<u32>,
    tiers: Array<u32>,
    version: u32,
    weeks: Array<u64>,
}

fn fixture() -> MasterpieceFixture {
    FileParser::<MasterpieceFixture>::parse_json(@FileTrait::new("fixtures/masterpiece.json"))
        .unwrap()
}

fn u8_of(value: u64) -> u8 {
    value.try_into().unwrap()
}

fn u16_of(value: u64) -> u16 {
    value.try_into().unwrap()
}

fn u32_of(value: u64) -> u32 {
    value.try_into().unwrap()
}

#[test]
fn test_parity_buckets() {
    let buckets = fixture().buckets.span();
    let mut pos: u32 = 0;
    while pos < buckets.len() {
        assert_eq!(bucket_of(*buckets[pos]), (*buckets[pos + 1]).try_into().unwrap());
        pos += 2;
    }
    assert!(buckets.len() >= 30);
}

/// Each histogram of the fixture written felt by felt, a board's place and tier read from it as
/// the claim reads them.
#[test]
fn test_parity_ranks() {
    let ranks = fixture().ranks.span();
    let mut pos: u32 = 0;
    let mut count: u32 = 0;
    while pos < ranks.len() {
        let k = *ranks[pos];
        let mut felts: Array<felt252> = array![];
        let mut index: u8 = 0;
        while index != FELTS {
            let mut felt: felt252 = 0;
            let mut pair: u32 = 0;
            while pair != k {
                let bucket: u8 = (*ranks[pos + 1 + 2 * pair]).try_into().unwrap();
                let (at, _, _) = slot_of(bucket);
                if at == index {
                    let mut n = 0;
                    while n != *ranks[pos + 2 + 2 * pair] {
                        felt = moved(felt, bucket, true);
                        n += 1;
                    }
                }
                pair += 1;
            }
            felts.append(felt);
            index += 1;
        }
        let e = pos + 1 + 2 * k;
        let bucket: u8 = (*ranks[e]).try_into().unwrap();
        let (above, total) = above_and_total(felts.span(), bucket);
        assert_eq!(above + 1, *ranks[e + 1]);
        assert_eq!(total, *ranks[e + 2]);
        let (_, cobbles) = tier_of(above + 1, total);
        assert_eq!(cobbles, *ranks[e + 3]);
        pos = e + 4;
        count += 1;
    }
    assert_eq!(count, 8);
}

#[test]
fn test_parity_tiers() {
    let tiers = fixture().tiers.span();
    let mut pos: u32 = 0;
    while pos < tiers.len() {
        let (_, cobbles) = tier_of(*tiers[pos], *tiers[pos + 1]);
        assert_eq!(cobbles, *tiers[pos + 2]);
        pos += 3;
    }
    assert!(tiers.len() >= 150);
}

/// The fixture's week `which`: every open (the card in hand after it), every move (the plan of the
/// card in hand, the masterpiece, the score and the bucket after it, the histogram's counter),
/// then the week's tier claimed the next week: the only board, at the top.
fn replay_week(which: u32) {
    let weeks = fixture().weeks;
    let weeks = weeks.span();
    let mut pos: u32 = 0;
    let mut count: u32 = 0;
    while count != which {
        pos += 3 + 9 * u32_of(*weeks[pos + 2]);
        count += 1;
    }
    let week = u32_of(*weeks[pos]);
    let trial = u32_of(*weeks[pos + 1]);
    let n = u32_of(*weeks[pos + 2]);
    let world = world(week, true);
    let mut moves: u32 = 0;
    let mut bucket: u8 = 0;
    let mut index: u32 = 0;
    while index != n {
        let e = pos + 3 + 9 * index;
        if *weeks[e] == 0 {
            let day = u32_of(*weeks[e + 1]);
            at(week, day);
            set_word(world, word_of(week, day, trial));
            assert_eq!(open(world, ALICE(), week), u8_of(*weeks[e + 2]));
        } else {
            // [Check] The card in hand is the fixture's plan
            let hand = board_of(world, ALICE(), week).hand - 1;
            let cards = masterpiece(world).cards(week, hand / 12);
            assert_eq!(plan_of(cards, hand % 12), u8_of(*weeks[e + 4]));
            let score = play(
                world, ALICE(), u8_of(*weeks[e + 1]), u32_of(*weeks[e + 2]), u32_of(*weeks[e + 3]),
            );
            let board = board_of(world, ALICE(), week);
            assert_eq!(board.points, u32_of(*weeks[e + 5]));
            assert_eq!(board.size, u16_of(*weeks[e + 6]));
            assert_eq!(score, u32_of(*weeks[e + 7]));
            assert_eq!(board.bucket, u8_of(*weeks[e + 8]));
            bucket = board.bucket;
            moves += 1;
        }
        index += 1;
    }
    assert_eq!(moves, 84);
    // [Check] The histogram holds the one board, in its bucket
    let counts = masterpiece(world).histogram(week);
    assert_eq!(total_of(counts.span()), 1);
    assert_eq!(*counts[(bucket - 1).into()], 1);
    // [Check] Claimed the next week: the only counted board holds the top 1 %
    at(week + 1, 0);
    assert_eq!(claim(world, ALICE(), week), 300);
    assert_eq!(cobbles_of(world, ALICE()), 300);
}

#[test]
fn test_parity_week_city() {
    replay_week(0);
}

#[test]
fn test_parity_week_road() {
    replay_week(1);
}

#[test]
fn test_parity_week_wonder() {
    replay_week(2);
}

#[test]
fn test_parity_week_forest() {
    replay_week(3);
}

// The rules

#[test]
fn test_open_makes_the_board_and_draws_the_day() {
    let world = world(WEEK, false);
    set_word(world, 'WORD');
    let hand = open(world, ALICE(), WEEK);
    assert!(hand >= 1 && hand <= 12);
    let board = board_of(world, ALICE(), WEEK);
    assert!(board.game_id != 0);
    assert_eq!(board.last, 1);
    assert_eq!(board.hand, hand);
    let cards = masterpiece(world).cards(WEEK, 0);
    assert!(cards != 0);
    assert_eq!(masterpiece(world).cards(WEEK, 1), 0);
    // [Check] Bob's board is his own; the day's cards are the same
    set_word(world, 'OTHER');
    open(world, BOB(), WEEK);
    assert!(board_of(world, BOB(), WEEK).game_id != board.game_id);
    assert_eq!(masterpiece(world).cards(WEEK, 0), cards);
}

#[test]
#[feature("safe_dispatcher")]
fn test_open_once_a_day_of_this_week() {
    let world = world(WEEK, false);
    open(world, ALICE(), WEEK);
    next_tx();
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).open(WEEK).unwrap_err()), errors::OPENED);
    assert_eq!(panic_of(safe(world).open(WEEK + 1).unwrap_err()), errors::WRONG_PERIOD);
    stop_cheat_caller_address(world.masterpiece);
    // [Check] Three days later, the cards of the three days are drawn; Monday's card waits in hand
    let hand = board_of(world, ALICE(), WEEK).hand;
    at(WEEK, 3);
    assert_eq!(open(world, ALICE(), WEEK), hand);
    assert_eq!(board_of(world, ALICE(), WEEK).last, 4);
    assert!(masterpiece(world).cards(WEEK, 3) != 0);
}

#[test]
#[feature("safe_dispatcher")]
fn test_play_only_today_opened() {
    let world = world(WEEK, false);
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).play(0, 0, 0).unwrap_err()), errors::NO_BOARD);
    stop_cheat_caller_address(world.masterpiece);
    open(world, ALICE(), WEEK);
    // [Check] A new day takes no move before its open
    at(WEEK, 1);
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).play(0, 0, 0).unwrap_err()), errors::OPEN_FIRST);
    stop_cheat_caller_address(world.masterpiece);
    // [Check] Discarded with no masterpiece: the score stays 0, a new card comes
    open(world, ALICE(), WEEK);
    let hand = board_of(world, ALICE(), WEEK).hand;
    assert_eq!(play(world, ALICE(), 0, 0, 0), 0);
    let board = board_of(world, ALICE(), WEEK);
    assert_eq!((board.discards, board.moves), (1, 1));
    assert!(board.hand != hand && board.hand != 0);
}

#[test]
#[feature("safe_dispatcher")]
fn test_the_days_opened_run_out() {
    let world = world(WEEK, false);
    open(world, ALICE(), WEEK);
    let mut n = 0;
    while n != 12 {
        play(world, ALICE(), 0, 0, 0);
        n += 1;
    }
    let board = board_of(world, ALICE(), WEEK);
    assert_eq!((board.hand, board.gone, board.discards), (0, 0xfff, 12));
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).play(0, 0, 0).unwrap_err()), errors::NO_TILE);
    stop_cheat_caller_address(world.masterpiece);
    // [Check] Tuesday's open brings Tuesday's first card
    at(WEEK, 1);
    let hand = open(world, ALICE(), WEEK);
    assert!(hand >= 13 && hand <= 24);
}

/// A board of `points` and `size` after `discards` discards, written in storage after an open,
/// and its bucket counted in the histogram if it is counted.
fn scored(world: World, who: ContractAddress, points: u32, size: u16, discards: u8) -> Board {
    open(world, who, WEEK);
    let mut board = board_of(world, who, WEEK);
    board.points = points;
    board.size = size;
    board.discards = discards;
    if size >= 8 {
        board.bucket = 1 + bucket_of(paved::masterpiece::rules::score_of(points, discards));
        add_to_histogram(world, WEEK, board.bucket - 1, 1);
    }
    write_board(world, who, WEEK, board);
    board
}

/// A discard that takes the score under its bucket's bound moves the board's counter: one less in
/// its bucket, one more below.
#[test]
fn test_a_discard_moves_the_bucket() {
    let world = world(WEEK, false);
    let board = scored(world, ALICE(), 420, 9, 0);
    assert_eq!(board.bucket, 3);
    play(world, ALICE(), 0, 0, 0);
    let after = board_of(world, ALICE(), WEEK);
    assert_eq!(after.bucket, 1);
    let counts = masterpiece(world).histogram(WEEK);
    assert_eq!((*counts[2], *counts[0], total_of(counts.span())), (0, 1, 1));
}

#[test]
#[feature("safe_dispatcher")]
fn test_claim_by_place_after_the_week_once() {
    let world = world(WEEK, true);
    scored(world, ALICE(), 5_000, 12, 0);
    scored(world, BOB(), 2_000, 10, 0);
    add_to_histogram(world, WEEK, bucket_of(1_000), 98);
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), errors::NOT_OVER);
    stop_cheat_caller_address(world.masterpiece);
    at(WEEK + 1, 0);
    // [Check] Alice first of 100 (the top 1 %), Bob second (the top 5 %)
    assert_eq!(claim(world, ALICE(), WEEK), 300);
    assert_eq!(claim(world, BOB(), WEEK), 150);
    assert_eq!(cobbles_of(world, ALICE()), 300);
    assert!(board_of(world, ALICE(), WEEK).claimed);
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), errors::CLAIMED);
    // [Check] No board
    assert_eq!(panic_of(safe(world).claim(WEEK - 1).unwrap_err()), errors::NO_BOARD);
    stop_cheat_caller_address(world.masterpiece);
}

/// The default weekly calendar from period `since`.
fn weekly_from(since: u32) -> Schedule {
    let weekly = default_of(KIND_MASTERPIECE);
    Schedule { origin: starts_at(weekly, since), since, ..weekly }
}

/// A week claimed after two changes of the calendar queued one after the other: the schedule of
/// that week is gone from the calendar, the claim still sees it is over.
#[test]
fn test_claim_after_the_calendar_changed_twice() {
    let world = world(WEEK, true);
    scored(world, ALICE(), 5_000, 12, 0);
    let admin = ISchedulableAdminDispatcher { contract_address: world.masterpiece };
    start_cheat_caller_address(world.masterpiece, OWNER());
    admin.set_schedule(KIND_MASTERPIECE, weekly_from(WEEK + 1));
    at(WEEK + 1, 0);
    admin.set_schedule(KIND_MASTERPIECE, weekly_from(WEEK + 2));
    stop_cheat_caller_address(world.masterpiece);
    at(WEEK + 2, 3);
    assert_eq!(claim(world, ALICE(), WEEK), 300);
}

#[test]
#[feature("safe_dispatcher")]
fn test_claim_needs_a_counted_board() {
    let world = world(WEEK, true);
    scored(world, ALICE(), 5_000, 7, 0);
    at(WEEK + 1, 0);
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), errors::NOT_COUNTED);
    stop_cheat_caller_address(world.masterpiece);
}

/// An open and a move call no contract (they play with no `Account` set); a claim calls
/// `Account` once (it reverts there with none set).
#[test]
#[feature("safe_dispatcher")]
fn test_calls_open_and_play_none_claim_one() {
    let world = world(WEEK, false);
    scored(world, ALICE(), 1_000, 8, 0);
    play(world, ALICE(), 0, 0, 0);
    at(WEEK + 1, 0);
    start_cheat_caller_address(world.masterpiece, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), 'Masterpiece: account not set');
    stop_cheat_caller_address(world.masterpiece);
}
