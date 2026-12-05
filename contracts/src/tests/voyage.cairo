//! `Voyage` (#1197, C5): the Expedition's boards (`ExpeditionComponent`) and their bags
//! (`RationComponent`).
//!
//! - Parity with game-core (`contracts/fixtures/expedition.json`, `packages/game-core/scripts/
//!   expedition-fixture.ts`): a week's bag from its first word; a week of each season replayed from
//!   given words (the draws, their losses and hands, the moves' totals and objectives, the refused
//!   cells); scripted boards that complete each season's landmark, the villages and the ruin; the
//!   tiers.
//! - The rules: a day drawn once, a move only on a day drawn, a card held, the period's checks, the
//!   claim once, after the week, at level 3, with a tier.
//! - The calls: an open and a move call nothing but the VRF and the `Engine` class (they play with
//!   no `Account` set); a claim makes one call, to `Account`.

use core::poseidon::poseidon_hash_span;
use paved::expedition::maps::{map_of, season_of};
use paved::expedition::packing::{Board, BoardPacking};
use paved::expedition::rules::{errors, tier_of};
use paved::purse::packing::PursePacking;
use paved::ration::rules::{Hand, bag, pack, plan_of};
use paved::schedule::clock::{DAY_S, FIRST_MONDAY_S, KIND_EXPEDITION, WEEK_S};
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait, Purse};
use paved::systems::voyage::{
    IVoyageAdminDispatcher, IVoyageAdminDispatcherTrait, IVoyageDispatcher, IVoyageDispatcherTrait,
    IVoyageSafeDispatcher, IVoyageSafeDispatcherTrait,
};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, declare, load, map_entry_address,
    start_cheat_block_timestamp_global, start_cheat_caller_address,
    start_cheat_transaction_hash_global, stop_cheat_caller_address, store, test_address,
};
use starknet::ContractAddress;

/// The week of the rules' tests (a winter).
const WEEK: u32 = 2976;
/// The plan `WFFFFFFFF`, a bag's filler in the scripted boards.
const WILD: u8 = 18;

/// The storage key, in the test's own contract, of the last transaction hash `next_tx` gave.
const TX_KEY: felt252 = 'VOYAGE_TEST_TX';

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

/// Runs what follows in a transaction of its own (`DrawableComponent` draws once per
/// transaction), as `tests::setup::next_tx`; this module needs no other test module, so that it
/// builds in a package of its own modules (`scripts/measure.sh`).
fn next_tx() {
    let tx = *load(test_address(), TX_KEY, 1)[0] + 1;
    store(test_address(), TX_KEY, array![tx].span());
    start_cheat_transaction_hash_global(tx);
}

fn engine_class() -> felt252 {
    (*declare("Engine").unwrap().contract_class().class_hash).into()
}

fn ALICE() -> ContractAddress {
    'ALICE'.try_into().unwrap()
}

fn BOB() -> ContractAddress {
    'BOB'.try_into().unwrap()
}

#[derive(Copy, Drop)]
struct World {
    voyage: ContractAddress,
    account: ContractAddress,
    vrf: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

/// Second `second` of day `day` of `week` (the default calendar: Mondays from 1970-01-05).
fn time_of(week: u32, day: u32, second: u64) -> u64 {
    FIRST_MONDAY_S + week.into() * WEEK_S.into() + day.into() * DAY_S + second
}

fn at(week: u32, day: u32) {
    start_cheat_block_timestamp_global(time_of(week, day, 100));
}

/// `Voyage` on `Engine` and a VRF provider of one word (set by `set_word`), at `week`'s first
/// day; `wired`: its `Account` set, of which it is a reporter.
fn world(week: u32, wired: bool) -> World {
    at(week, 0);
    let account = deploy("Account", array![OWNER().into()]);
    let voyage = deploy("Voyage", array![OWNER().into(), engine_class()]);
    let vrf = deploy("FixedVrfProvider", array![0]);
    start_cheat_caller_address(voyage, OWNER());
    let admin = IVoyageAdminDispatcher { contract_address: voyage };
    admin.set_vrf_provider(vrf);
    if wired {
        admin.set_account(account);
    }
    stop_cheat_caller_address(voyage);
    if wired {
        start_cheat_caller_address(account, OWNER());
        IAccountDispatcher { contract_address: account }.set_reporter(voyage, true);
        stop_cheat_caller_address(account);
    }
    next_tx();
    World { voyage, account, vrf }
}

fn voyage(world: World) -> IVoyageDispatcher {
    IVoyageDispatcher { contract_address: world.voyage }
}

fn safe(world: World) -> IVoyageSafeDispatcher {
    IVoyageSafeDispatcher { contract_address: world.voyage }
}

/// The provider's next word.
fn set_word(world: World, word: felt252) {
    store(world.vrf, selector!("word"), array![word].span());
}

/// Day `day`'s word of a fixture's `trial`: `Poseidon(week, day, trial)`.
fn word_of(week: u32, day: u32, trial: u32) -> felt252 {
    poseidon_hash_span(array![week.into(), day.into(), trial.into()].span())
}

/// Gives `who` the XP of level `level` (1 to 3), in `Account`'s storage.
fn level(world: World, who: ContractAddress, level: u32) {
    let xp: u32 = if level >= 3 {
        300
    } else if level == 2 {
        100
    } else {
        0
    };
    let purse = Purse { cobbles: 0, xp, estate: 0, shop: 0 };
    let slot = map_entry_address(selector!("accounts"), array![who.into()].span());
    store(world.account, slot, array![PursePacking::pack(purse)].span());
}

fn cobbles_of(world: World, who: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: world.account }.purse(who.into()).cobbles
}

fn open(world: World, who: ContractAddress, period: u32) -> (u8, u8) {
    next_tx();
    start_cheat_caller_address(world.voyage, who);
    let drawn = voyage(world).open(period);
    stop_cheat_caller_address(world.voyage);
    next_tx();
    drawn
}

fn play(world: World, who: ContractAddress, card: u8, orientation: u8, x: u32, y: u32) -> u32 {
    start_cheat_caller_address(world.voyage, who);
    let total = voyage(world).play(card, orientation, x, y);
    stop_cheat_caller_address(world.voyage);
    total
}

fn claim(world: World, who: ContractAddress, period: u32) -> u32 {
    start_cheat_caller_address(world.voyage, who);
    let cobbles = voyage(world).claim(period);
    stop_cheat_caller_address(world.voyage);
    cobbles
}

fn board_of(world: World, who: ContractAddress, period: u32) -> Board {
    voyage(world).board(who, period)
}

/// Writes `who`'s board of `period` in `Voyage`'s storage.
fn write_board(world: World, who: ContractAddress, period: u32, board: Board) {
    let slot = map_entry_address(
        selector!("boards"), array![KIND_EXPEDITION.into(), who.into(), period.into()].span(),
    );
    store(world.voyage, slot, array![BoardPacking::pack(board)].span());
}

/// Writes the bag of `period` in `Voyage`'s storage, before its first draw.
fn write_bag(world: World, period: u32, bag: felt252) {
    let slot = map_entry_address(
        selector!("bags"), array![KIND_EXPEDITION.into(), period.into()].span(),
    );
    store(world.voyage, slot, array![bag].span());
}

fn panic_of(error: Array<felt252>) -> felt252 {
    *error.at(0)
}

// Parity with game-core: its keys in alphabetical order (`read_json`), arrays flattened

#[derive(Drop, Serde)]
struct ExpeditionFixture {
    bags: Array<u32>,
    scripts: Array<u32>,
    tiers: Array<u32>,
    version: u32,
    weeks: Array<u64>,
}

fn fixture() -> ExpeditionFixture {
    FileParser::<ExpeditionFixture>::parse_json(@FileTrait::new("fixtures/expedition.json"))
        .unwrap()
}

fn u8_of(value: u64) -> u8 {
    value.try_into().unwrap()
}

fn u32_of(value: u64) -> u32 {
    value.try_into().unwrap()
}

#[test]
fn test_parity_bags() {
    let fixture = fixture();
    let bags = fixture.bags.span();
    let mut pos: u32 = 0;
    let mut count: u32 = 0;
    while pos < bags.len() {
        let week = *bags[pos];
        let trial = *bags[pos + 1];
        let word = word_of(week, 0, trial);
        let seed = poseidon_hash_span(array![KIND_EXPEDITION.into(), week.into(), word].span());
        let packed = bag(seed, map_of(season_of(week)).needs, 42);
        let mut card: u8 = 0;
        while card != 42 {
            let expected: u8 = (*bags[pos + 2 + card.into()]).try_into().unwrap();
            assert_eq!(plan_of(packed, card), expected);
            card += 1;
        }
        pos += 44;
        count += 1;
    }
    assert_eq!(count, 4);
}

#[test]
fn test_parity_tiers() {
    let fixture = fixture();
    let tiers = fixture.tiers.span();
    let mut pos: u32 = 0;
    while pos < tiers.len() {
        let (_, cobbles) = tier_of(*tiers[pos]);
        assert_eq!(cobbles, *tiers[pos + 1]);
        pos += 2;
    }
    assert!(tiers.len() >= 20);
}

/// The fixture's weeks, one of each season: every draw (its cards, its losses, the hand after it),
/// every move (the week's total, the objectives done), every refused cell (its reason), then the
/// week's tier claimed the next week.
#[feature("safe_dispatcher")]
fn replay_week(which: u32) {
    let fixture = fixture();
    let weeks = fixture.weeks.span();
    let mut pos: u32 = 0;
    let mut played: u32 = 0;
    let mut count: u32 = 0;
    while pos < weeks.len() {
        if count != which {
            count += 1;
            pos += 3 + 8 * u32_of(*weeks[pos + 2]);
            continue;
        }
        let week = u32_of(*weeks[pos]);
        let trial = u32_of(*weeks[pos + 1]);
        let n = u32_of(*weeks[pos + 2]);
        let world = world(week, true);
        level(world, ALICE(), 3);
        let mut total: u32 = 0;
        let mut index: u32 = 0;
        while index != n {
            let e = pos + 3 + 8 * index;
            let kind = *weeks[e];
            if kind == 0 {
                let day = u32_of(*weeks[e + 1]);
                at(week, day);
                set_word(world, word_of(week, day, trial));
                let (drawn, lost) = open(world, ALICE(), week);
                assert_eq!((drawn, lost), (u8_of(*weeks[e + 2]), u8_of(*weeks[e + 3])));
                assert_eq!(board_of(world, ALICE(), week).hand.hand, *weeks[e + 4]);
            } else if kind == 1 {
                let card = u8_of(*weeks[e + 1]);
                let orientation = u8_of(*weeks[e + 2]);
                let (x, y) = (u32_of(*weeks[e + 3]), u32_of(*weeks[e + 4]));
                let plan = u8_of(*weeks[e + 5]);
                assert_eq!(plan_of(voyage(world).bag(week), card), plan);
                total = play(world, ALICE(), card, orientation, x, y);
                assert_eq!(total, u32_of(*weeks[e + 6]));
                assert_eq!(board_of(world, ALICE(), week).done, u8_of(*weeks[e + 7]));
                played += 1;
            } else {
                let card = u8_of(*weeks[e + 1]);
                let orientation = u8_of(*weeks[e + 2]);
                let (x, y) = (u32_of(*weeks[e + 3]), u32_of(*weeks[e + 4]));
                start_cheat_caller_address(world.voyage, ALICE());
                let result = safe(world).play(card, orientation, x, y);
                stop_cheat_caller_address(world.voyage);
                let error = panic_of(result.unwrap_err());
                let reason = *weeks[e + 5];
                if reason == 1 {
                    assert_eq!(error, errors::OFF_MAP);
                } else if reason == 2 {
                    assert_eq!(error, errors::OFF_TRAIL);
                } else {
                    assert!(error != errors::OFF_MAP && error != errors::OFF_TRAIL);
                }
            }
            index += 1;
        }
        // [Check] The tier, claimed the next week
        let (tier, cobbles) = tier_of(total);
        at(week + 1, 0);
        if tier != 0 {
            assert_eq!(claim(world, ALICE(), week), cobbles);
            assert_eq!(cobbles_of(world, ALICE()), cobbles.into());
        }
        pos += 3 + 8 * n;
        count += 1;
    }
    assert!(played > 30);
}

#[test]
fn test_parity_week_winter() {
    replay_week(0);
}

#[test]
fn test_parity_week_spring() {
    replay_week(1);
}

#[test]
fn test_parity_week_summer() {
    replay_week(2);
}

#[test]
fn test_parity_week_autumn() {
    replay_week(3);
}

/// The fixture's scripted boards: the week's bag written with the script's plans (card `i` its
/// step `i`, the rest plain), the board opened, its hand given every card, each step laid with
/// the week's total and the objectives done after it.
#[test]
fn test_parity_scripts() {
    let fixture = fixture();
    let scripts = fixture.scripts.span();
    let mut pos: u32 = 0;
    let mut boards: u32 = 0;
    while pos < scripts.len() {
        let week = *scripts[pos];
        let n = *scripts[pos + 1];
        let world = world(week, false);
        let mut codes: Array<u8> = array![];
        let mut index: u32 = 0;
        while index != 42 {
            codes
                .append(
                    if index < n {
                        (*scripts[pos + 2 + 6 * index]).try_into().unwrap()
                    } else {
                        WILD
                    },
                );
            index += 1;
        }
        write_bag(world, week, pack(codes.span()));
        set_word(world, 'SCRIPT');
        open(world, ALICE(), week);
        let mut board = board_of(world, ALICE(), week);
        let all: u64 = 0x3ffffffffff;
        board.hand = Hand { last: 1, hand: all, gone: all };
        write_board(world, ALICE(), week, board);
        let mut index: u32 = 0;
        while index != n {
            let s = pos + 2 + 6 * index;
            let card: u8 = index.try_into().unwrap();
            let orientation: u8 = (*scripts[s + 1]).try_into().unwrap();
            let total = play(world, ALICE(), card, orientation, *scripts[s + 2], *scripts[s + 3]);
            assert_eq!(total, *scripts[s + 4]);
            let done: u8 = (*scripts[s + 5]).try_into().unwrap();
            assert_eq!(board_of(world, ALICE(), week).done, done);
            index += 1;
        }
        pos += 2 + 6 * n;
        boards += 1;
    }
    assert_eq!(boards, 5);
}

// The rules

#[test]
fn test_open_makes_the_board_and_draws_the_day() {
    let world = world(WEEK, false);
    set_word(world, 'WORD');
    assert_eq!(open(world, ALICE(), WEEK), (6, 0));
    let board = board_of(world, ALICE(), WEEK);
    assert!(board.game_id != 0);
    assert_eq!(board.hand.last, 1);
    assert_eq!(board.hand.hand, board.hand.gone);
    assert!(voyage(world).bag(WEEK) != 0);
    // [Check] Bob's board is his own; the week's bag is the same
    let bag = voyage(world).bag(WEEK);
    set_word(world, 'OTHER');
    open(world, BOB(), WEEK);
    assert!(board_of(world, BOB(), WEEK).game_id != board.game_id);
    assert_eq!(voyage(world).bag(WEEK), bag);
}

#[test]
#[feature("safe_dispatcher")]
fn test_open_once_a_day_of_this_week() {
    let world = world(WEEK, false);
    open(world, ALICE(), WEEK);
    next_tx();
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).open(WEEK).unwrap_err()), errors::DRAWN);
    assert_eq!(panic_of(safe(world).open(WEEK + 1).unwrap_err()), errors::WRONG_PERIOD);
    stop_cheat_caller_address(world.voyage);
    // [Check] Three days later the rations of three days come, up to the hand's cap
    at(WEEK, 3);
    assert_eq!(open(world, ALICE(), WEEK), (6, 12));
    assert_eq!(board_of(world, ALICE(), WEEK).hand.last, 4);
}

#[test]
#[feature("safe_dispatcher")]
fn test_play_only_today_drawn_and_a_card_held() {
    let world = world(WEEK, false);
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).play(0, 0, 0, 0).unwrap_err()), errors::NO_BOARD);
    stop_cheat_caller_address(world.voyage);
    open(world, ALICE(), WEEK);
    let board = board_of(world, ALICE(), WEEK);
    let mut missing: u8 = 0;
    while board.hand.hand & pow2(missing) != 0 {
        missing += 1;
    }
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).play(missing, 0, 0, 0).unwrap_err()), 'Ration: not in hand');
    stop_cheat_caller_address(world.voyage);
    // [Check] A new day takes no move before its draw
    at(WEEK, 1);
    let mut held: u8 = 0;
    while board.hand.hand & pow2(held) == 0 {
        held += 1;
    }
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).play(held, 0, 0, 0).unwrap_err()), errors::DRAW_FIRST);
    stop_cheat_caller_address(world.voyage);
    // [Check] Discarded at no cost (the total is 0), then gone from the hand
    open(world, ALICE(), WEEK);
    assert_eq!(play(world, ALICE(), held, 0, 0, 0), 0);
    assert_eq!(board_of(world, ALICE(), WEEK).hand.hand & pow2(held), 0);
}

fn pow2(bit: u8) -> u64 {
    let mut value: u64 = 1;
    let mut n = bit;
    while n != 0 {
        value *= 2;
        n -= 1;
    }
    value
}

/// A board of `total` in `WEEK`, written in storage after an open.
fn scored(world: World, who: ContractAddress, total: u32) {
    open(world, who, WEEK);
    let mut board = board_of(world, who, WEEK);
    board.total = total;
    write_board(world, who, WEEK, board);
}

#[test]
#[feature("safe_dispatcher")]
fn test_claim_after_the_week_once_at_level_three() {
    let world = world(WEEK, true);
    scored(world, ALICE(), 8_000);
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), errors::NOT_OVER);
    stop_cheat_caller_address(world.voyage);
    at(WEEK + 1, 0);
    // [Check] Level 2 is refused by `Account`, in the same call
    level(world, ALICE(), 2);
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), 'Purse: level too low');
    stop_cheat_caller_address(world.voyage);
    level(world, ALICE(), 3);
    assert_eq!(claim(world, ALICE(), WEEK), 70);
    assert_eq!(cobbles_of(world, ALICE()), 70);
    assert!(board_of(world, ALICE(), WEEK).claimed);
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), errors::CLAIMED);
    // [Check] No board, no tier
    assert_eq!(panic_of(safe(world).claim(WEEK - 1).unwrap_err()), errors::NO_BOARD);
    stop_cheat_caller_address(world.voyage);
}

#[test]
#[feature("safe_dispatcher")]
fn test_claim_needs_a_tier() {
    let world = world(WEEK, true);
    scored(world, ALICE(), 3_999);
    at(WEEK + 1, 0);
    level(world, ALICE(), 3);
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), errors::NO_TIER);
    stop_cheat_caller_address(world.voyage);
}

/// An open and a move call no contract (they play with no `Account` set); a claim calls
/// `Account` once (it reverts there with none set).
#[test]
#[feature("safe_dispatcher")]
fn test_calls_open_and_play_none_claim_one() {
    let world = world(WEEK, false);
    open(world, ALICE(), WEEK);
    let board = board_of(world, ALICE(), WEEK);
    let mut held: u8 = 0;
    while board.hand.hand & pow2(held) == 0 {
        held += 1;
    }
    play(world, ALICE(), held, 0, 0, 0);
    let mut written = board_of(world, ALICE(), WEEK);
    written.total = 4_000;
    write_board(world, ALICE(), WEEK, written);
    at(WEEK + 1, 0);
    start_cheat_caller_address(world.voyage, ALICE());
    assert_eq!(panic_of(safe(world).claim(WEEK).unwrap_err()), 'Voyage: account not set');
    stop_cheat_caller_address(world.voyage);
}
