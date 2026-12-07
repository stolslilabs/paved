//! `Colossus` (#1199, C7): the shared site (`ColossusComponent`) and its calendar.
//!
//! - Parity with game-core (`contracts/fixtures/colossus.json`, `packages/game-core/scripts/
//!   colossus-fixture.ts`): the site's boards once raised and board 1 of the three other seasons;
//!   a week played by 30 builders (each tile laid or refused with the client's reason, its stones,
//!   the gauge after it, the holes sealed), the boards and the site at its end, the top ten and
//!   every builder's claim. The week runs in 42 parts, each from the fixture's checkpoint before
//!   it written in storage (`load_checkpoint`): the whole week does not fit one test's steps.
//! - The rules: an open once a week, a raise once a board, a place only on a raised board of the
//!   current week's opened site, the heart at half the gauge, a complete site, the claim's tiers
//!   during the week and the top ten after it, once each.
//! - The calls: an open calls the VRF only, a raise and a place call nothing (they run with no
//!   `Account` set), a claim calls `Account` once.

use core::poseidon::poseidon_hash_span;
use paved::colossus::grid::GridTrait;
use paved::colossus::packing::{
    Board as BoardState, BoardPacking, Builder, BuilderPacking, Site, SitePacking, score_word,
};
use paved::colossus::rules::errors;
use paved::schedule::clock::{DAY_S, FIRST_MONDAY_S, WEEK_S};
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait};
use paved::systems::colossus::{
    IColossusAdminDispatcher, IColossusAdminDispatcherTrait, IColossusDispatcher,
    IColossusDispatcherTrait, IColossusSafeDispatcher, IColossusSafeDispatcherTrait,
};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, declare, load, map_entry_address,
    start_cheat_block_timestamp_global, start_cheat_caller_address,
    start_cheat_transaction_hash_global, stop_cheat_caller_address, store, test_address,
};
use starknet::ContractAddress;

/// The week of the rules' tests (a winter: the city), the fixture's.
const WEEK: u32 = 2980;

/// The storage key, in the test's own contract, of the last transaction hash `next_tx` gave.
const TX_KEY: felt252 = 'COLOSSUS_TEST_TX';

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

/// Builder `i` of the fixture: `0x1000 + i`.
fn builder(i: u64) -> ContractAddress {
    let felt: felt252 = (0x1000 + i).into();
    felt.try_into().unwrap()
}

/// Runs what follows in a transaction of its own (`DrawableComponent` draws once per
/// transaction).
fn next_tx() {
    let tx = *load(test_address(), TX_KEY, 1)[0] + 1;
    store(test_address(), TX_KEY, array![tx].span());
    start_cheat_transaction_hash_global(tx);
}

#[derive(Copy, Drop)]
struct World {
    colossus: ContractAddress,
    account: ContractAddress,
    vrf: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

fn start_of(week: u32) -> u64 {
    FIRST_MONDAY_S + week.into() * WEEK_S.into()
}

/// The time `seconds` into `week`.
fn at(week: u32, seconds: u64) {
    start_cheat_block_timestamp_global(start_of(week) + seconds);
}

/// The seed of a week's open in the fixture: `Poseidon(week, 'COLOSSUS')`.
fn seed_of(week: u32) -> felt252 {
    poseidon_hash_span(array![week.into(), 'COLOSSUS'].span())
}

/// `Colossus` and a VRF provider of one word, at `week`'s first day; `wired`: its `Account` set,
/// of which it is a reporter.
fn world(week: u32, wired: bool) -> World {
    at(week, 100);
    let account = deploy("Account", array![OWNER().into()]);
    let colossus = deploy("Colossus", array![OWNER().into()]);
    let vrf = deploy("FixedVrfProvider", array![seed_of(week)]);
    start_cheat_caller_address(colossus, OWNER());
    let admin = IColossusAdminDispatcher { contract_address: colossus };
    admin.set_vrf_provider(vrf);
    if wired {
        admin.set_account(account);
    }
    stop_cheat_caller_address(colossus);
    if wired {
        start_cheat_caller_address(account, OWNER());
        IAccountDispatcher { contract_address: account }.set_reporter(colossus, true);
        stop_cheat_caller_address(account);
    }
    next_tx();
    World { colossus, account, vrf }
}

fn colossus(world: World) -> IColossusDispatcher {
    IColossusDispatcher { contract_address: world.colossus }
}

fn safe(world: World) -> IColossusSafeDispatcher {
    IColossusSafeDispatcher { contract_address: world.colossus }
}

/// The first felt of a call's panic (the error, before `ENTRYPOINT_FAILED`).
fn panic_of(data: Array<felt252>) -> felt252 {
    *data.at(0)
}

fn set_word(world: World, word: felt252) {
    store(world.vrf, selector!("word"), array![word].span());
}

fn open(world: World, period: u32) -> u8 {
    next_tx();
    let rings = colossus(world).open(period);
    next_tx();
    rings
}

/// Raises the 13 boards of a site of one ring.
/// The index of the fixture's first tile laid.
fn first_laid(attempts: Span<u64>) -> u32 {
    let mut i: u32 = 0;
    while *attempts.at(i + 7) != 0 {
        i += 11 + u32_of(*attempts.at(i + 10));
    }
    i
}

fn place(world: World, who: ContractAddress, board: u32, card: u8, o: u8, x: u32, y: u32) -> u32 {
    start_cheat_caller_address(world.colossus, who);
    let stones = colossus(world).place(board, card, o, x, y);
    stop_cheat_caller_address(world.colossus);
    stones
}

#[feature("safe_dispatcher")]
fn try_place(
    world: World, who: ContractAddress, board: u32, card: u8, o: u8, x: u32, y: u32,
) -> Result<u32, felt252> {
    start_cheat_caller_address(world.colossus, who);
    let result = safe(world).place(board, card, o, x, y);
    stop_cheat_caller_address(world.colossus);
    match result {
        Result::Ok(stones) => Result::Ok(stones),
        Result::Err(data) => Result::Err(*data.at(0)),
    }
}

fn claim(world: World, who: ContractAddress, periods: Array<u32>) -> u32 {
    start_cheat_caller_address(world.colossus, who);
    let cobbles = colossus(world).claim(periods);
    stop_cheat_caller_address(world.colossus);
    cobbles
}

#[feature("safe_dispatcher")]
fn try_claim(world: World, who: ContractAddress, periods: Array<u32>) -> Result<u32, felt252> {
    start_cheat_caller_address(world.colossus, who);
    let result = safe(world).claim(periods);
    stop_cheat_caller_address(world.colossus);
    match result {
        Result::Ok(cobbles) => Result::Ok(cobbles),
        Result::Err(data) => Result::Err(*data.at(0)),
    }
}

fn cobbles_of(world: World, who: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: world.account }.purse(who.into()).cobbles
}

/// Writes a week's site in `Colossus`'s storage.
fn write_site(world: World, period: u32, site: Site) {
    let slot = map_entry_address(selector!("col_sites"), array![period.into()].span());
    store(world.colossus, slot, array![SitePacking::pack(site)].span());
}

/// Marks every board of `WEEK`'s site raised: stands for the raises of the boards a test does not
/// play (each raise is checked by the start tests; thirteen do not fit one test's steps).
fn raised_all(world: World) {
    let site = colossus(world).site(WEEK);
    write_site(world, WEEK, Site { raised: 13, ..site });
}

/// A card of `who`'s hand on `day` whose plan is `plan` (`3 day + s`), if any.
fn card_of(world: World, who: ContractAddress, period: u32, day: u8, plan: u8) -> Option<u8> {
    let plans = colossus(world).hand(who, period, day);
    let mut slot: u8 = 0;
    let mut found = Option::None;
    for p in plans {
        if p == plan {
            found = Option::Some(day * 3 + slot);
            break;
        }
        slot += 1;
    }
    found
}

// Parity with game-core: its keys in alphabetical order (`read_json`), arrays flattened

#[derive(Drop, Serde)]
struct ColossusFixture {
    attempts: Array<u64>,
    checkpoints: Array<u64>,
    claims: Array<u32>,
    ends: Array<u32>,
    starts: Array<u32>,
    top: Array<u64>,
    version: u32,
    week: u32,
}

fn fixture() -> ColossusFixture {
    FileParser::<ColossusFixture>::parse_json(@FileTrait::new("fixtures/colossus.json")).unwrap()
}

fn u8_of(value: u64) -> u8 {
    value.try_into().unwrap()
}

fn u32_of(value: u64) -> u32 {
    value.try_into().unwrap()
}

/// The contracts' error of a refusal's code in the fixture.
fn refusal_of(code: u64) -> felt252 {
    match code {
        1 => errors::NOT_IN_HAND,
        2 => errors::NO_BOARD,
        3 => errors::HEART_CLOSED,
        4 => errors::NOT_A_HOLE,
        5 => errors::NO_NEIGHBORS,
        6 => errors::CANNOT_PLACE,
        7 => errors::DEAD_HOLE,
        8 => errors::DEAD_PAIR,
        _ => errors::COMPLETE,
    }
}

/// Checks the cells of boards `first` to `last` against `expected` from index `at`; returns the
/// index after them.
fn check_boards(
    world: World, period: u32, first: u32, last: u32, expected: Span<u32>, at: u32,
) -> u32 {
    let mut index = at;
    let mut board = first;
    while board <= last {
        let cells = colossus(world).cells(period, board);
        for cell in cells {
            assert_eq!(cell.into(), *expected.at(index), "board {} cell {}", board, index - at);
            index += 1;
        }
        board += 1;
    }
    index
}

/// The words of a checkpoint (`colossus-fixture.ts`, `checkpoints`): the attempt's index and the
/// site's three counters, the 13 boards' 1,024 cells six a word, 30 builders' four words, the top
/// ten's three.
const CHECKPOINT_WORDS: u32 = 4 + 171 + 30 * 4 + 10 * 3;

/// Cells packed six a word, 8 bits each from the low bits (`packCells`).
fn unpack_cells(words: Span<u64>) -> Array<u8> {
    let mut cells = array![];
    for word in words {
        let mut w = *word;
        let mut j: u32 = 0;
        while j < 6 {
            cells.append((w % 0x100).try_into().unwrap());
            w = w / 0x100;
            j += 1;
        }
    }
    cells
}
/// The parts of the fixture's week, one a checkpoint.
const PARTS: u32 = 42;

/// The storage slots of checkpoint `checkpoint` of the fixture and their values, as the contract
/// stores them: the site (every board raised), the boards (their cells and counters), the top ten
/// (an empty place 0), and the builders (whether each is in the top ten).
fn checkpoint_slots(checkpoint: Span<u64>) -> Array<(felt252, felt252)> {
    let words = |at: u32| -> u32 {
        u32_of(*checkpoint.at(at))
    };
    let mut slots: Array<(felt252, felt252)> = array![];
    let site = Site {
        opened: true,
        rings: 1,
        stones: words(1),
        builders: words(2),
        tiers: words(3).try_into().unwrap(),
        raised: 13,
    };
    slots
        .append(
            (
                map_entry_address(selector!("col_sites"), array![WEEK.into()].span()),
                SitePacking::pack(site),
            ),
        );
    // The boards
    let cells = unpack_cells(checkpoint.slice(4, 171));
    let mut index: u32 = 0;
    let mut board: u32 = 0;
    while board <= 12 {
        let size: u32 = if board == 0 {
            16
        } else {
            8
        };
        let mut grid = GridTrait::new(size);
        let mut holes: u16 = 0;
        let mut stones: u16 = 0;
        let mut cell: u32 = 0;
        while cell < size * size {
            let code = *cells.at(index);
            grid.set(cell, code);
            if code == 0 {
                holes += 1;
            }
            if code & 0x80 != 0 {
                stones += 1;
            }
            index += 1;
            cell += 1;
        }
        let mut i: u8 = 0;
        for felt in grid.felts() {
            let keys = array![WEEK.into(), board.into(), i.into()];
            slots.append((map_entry_address(selector!("col_cells"), keys.span()), felt));
            i += 1;
        }
        let state = BoardState { raised: true, holes, stones };
        let keys = array![WEEK.into(), board.into()];
        slots
            .append(
                (
                    map_entry_address(selector!("col_boards"), keys.span()),
                    BoardPacking::pack(state),
                ),
            );
        board += 1;
    }
    // The top ten, then the builders (whether each is in it)
    let index: u32 = 4 + 171;
    let top_at = index + 30 * 4;
    let mut in_top: u64 = 0;
    let mut place: u32 = 0;
    while place < 10 {
        let who = *checkpoint.at(top_at + 3 * place);
        let (player, score) = if who == 255 {
            (0, 0)
        } else {
            in_top = in_top | pow2(who);
            let score = score_word(
                words(top_at + 3 * place + 1),
                start_of(WEEK) + *checkpoint.at(top_at + 3 * place + 2),
            );
            let player: felt252 = builder(who).into();
            (player, score)
        };
        let keys = array![WEEK.into(), place.into()];
        slots.append((map_entry_address(selector!("col_top_players"), keys.span()), player));
        slots.append((map_entry_address(selector!("col_top_scores"), keys.span()), score));
        place += 1;
    }
    let mut b: u64 = 0;
    while b < 30 {
        let at = index + 4 * u32_of(b);
        let tiles: u32 = words(at + 1);
        let state = Builder {
            used: words(at),
            tiles: tiles.try_into().unwrap(),
            stones: words(at + 2),
            at: if tiles == 0 {
                0
            } else {
                start_of(WEEK) + *checkpoint.at(at + 3)
            },
            claimed: 0,
            top_claimed: false,
            in_top: in_top & pow2(b) != 0,
        };
        let keys = array![builder(b).into(), WEEK.into()];
        slots
            .append(
                (
                    map_entry_address(selector!("col_builders"), keys.span()),
                    BuilderPacking::pack(state),
                ),
            );
        b += 1;
    }
    slots
}

/// Writes checkpoint `checkpoint` of the fixture in `Colossus`'s storage.
fn load_checkpoint(world: World, checkpoint: Span<u64>) {
    for (slot, value) in checkpoint_slots(checkpoint) {
        store(world.colossus, slot, array![value].span());
    }
}

/// `Colossus`'s storage is checkpoint `checkpoint` of the fixture, slot by slot: the end of a
/// part is the start of the next (the site, the boards, the builders, the top ten).
fn check_checkpoint(world: World, checkpoint: Span<u64>) {
    let mut i: u32 = 0;
    for (slot, value) in checkpoint_slots(checkpoint) {
        assert_eq!(*load(world.colossus, slot, 1).at(0), value, "checkpoint slot {}", i);
        i += 1;
    }
}

fn pow2(k: u64) -> u64 {
    let mut result: u64 = 1;
    let mut i: u64 = 0;
    while i < k {
        result *= 2;
        i += 1;
    }
    result
}

/// The heart and districts 1 to 6 raised from the fixture's seed are game-core's.
#[test]
fn test_colossus_parity_starts_heart() {
    let world = world(WEEK, false);
    assert_eq!(open(world, WEEK), 1);
    let mut board: u32 = 0;
    while board <= 6 {
        colossus(world).raise(WEEK, board);
        board += 1;
    }
    check_boards(world, WEEK, 0, 6, fixture().starts.span(), 0);
}

/// Districts 7 to 12 too, and board 1 of the three next weeks (the road, the wonder, the forest).
#[test]
fn test_colossus_parity_starts_districts() {
    let world = world(WEEK, false);
    open(world, WEEK);
    let mut board: u32 = 7;
    while board <= 12 {
        colossus(world).raise(WEEK, board);
        board += 1;
    }
    let starts = fixture().starts.span();
    let mut index = check_boards(world, WEEK, 7, 12, starts, 256 + 6 * 64);
    let mut week = WEEK + 1;
    while week <= WEEK + 3 {
        at(week, 100);
        set_word(world, seed_of(week));
        open(world, week);
        colossus(world).raise(week, 1);
        index = check_boards(world, week, 1, 1, starts, index);
        week += 1;
    }
    assert_eq!(index, starts.len());
}

/// Part `part` of the fixture's week, from its checkpoint, attempt by attempt: each tile laid with
/// the stones it set, the gauge after it and the holes it sealed, each refusal with the client's
/// reason. The last part then checks the boards and the site at the end, the top ten, and every
/// builder's claim after the week. Returns the tiles laid.
fn parity_part(part: u32) -> u32 {
    let world = world(WEEK, true);
    open(world, WEEK);
    let fixture = fixture();
    let checkpoints = fixture.checkpoints.span();
    assert_eq!(checkpoints.len(), PARTS * CHECKPOINT_WORDS);
    load_checkpoint(world, checkpoints.slice(part * CHECKPOINT_WORDS, CHECKPOINT_WORDS));
    let attempts = fixture.attempts.span();
    let mut i = u32_of(*checkpoints.at(part * CHECKPOINT_WORDS));
    let end = if part + 1 < PARTS {
        u32_of(*checkpoints.at((part + 1) * CHECKPOINT_WORDS))
    } else {
        attempts.len()
    };
    let mut laid: u32 = 0;
    while i < end {
        let time = *attempts.at(i);
        let who = builder(*attempts.at(i + 1));
        let card = u8_of(*attempts.at(i + 2));
        let board = u32_of(*attempts.at(i + 3));
        let o = u8_of(*attempts.at(i + 4));
        let x = u32_of(*attempts.at(i + 5));
        let y = u32_of(*attempts.at(i + 6));
        let outcome = *attempts.at(i + 7);
        let k = u32_of(*attempts.at(i + 10));
        at(WEEK, time);
        let result = try_place(world, who, board, card, o, x, y);
        if outcome == 0 {
            assert_eq!(result, Result::Ok(u32_of(*attempts.at(i + 8))), "attempt at {}", i);
            assert_eq!(colossus(world).site(WEEK).stones.into(), *attempts.at(i + 9));
            if k != 0 {
                let cells = colossus(world).cells(WEEK, board);
                let mut s: u32 = 0;
                while s < k {
                    assert_eq!(*cells.at(u32_of(*attempts.at(i + 11 + s))), 0xff);
                    s += 1;
                }
            }
            laid += 1;
        } else {
            assert_eq!(result, Result::Err(refusal_of(outcome)), "attempt at {}", i);
        }
        i += 11 + k;
    }
    if part + 1 < PARTS {
        // [Check] The part's end is the next part's start
        check_checkpoint(world, checkpoints.slice((part + 1) * CHECKPOINT_WORDS, CHECKPOINT_WORDS));
        return laid;
    }
    // [Check] The boards and the site at the end
    let ends = fixture.ends.span();
    let index = check_boards(world, WEEK, 0, 12, ends, 0);
    let site = colossus(world).site(WEEK);
    assert_eq!(site.stones, *ends.at(index));
    assert_eq!(site.builders, *ends.at(index + 1));
    assert_eq!(site.tiers.into(), *ends.at(index + 2));
    // [Check] The top ten
    let top = fixture.top.span();
    let places = colossus(world).top(WEEK);
    assert_eq!(places.len() * 3, top.len());
    let mut p: u32 = 0;
    for place in places {
        assert_eq!(place.player, builder(*top.at(3 * p)).into());
        assert_eq!(place.stones.into(), *top.at(3 * p + 1));
        assert_eq!(place.at, start_of(WEEK) + *top.at(3 * p + 2));
        p += 1;
    }
    // [Check] The claims after the week
    at(WEEK + 1, 100);
    let claims = fixture.claims.span();
    let mut b: u64 = 0;
    for cobbles in claims {
        let who = builder(b);
        if *cobbles == 0 {
            assert_eq!(try_claim(world, who, array![WEEK]), Result::Err(errors::NOTHING));
        } else {
            assert_eq!(claim(world, who, array![WEEK]), *cobbles);
            assert_eq!(cobbles_of(world, who), (*cobbles).into());
        }
        b += 1;
    }
    laid
}

#[test]
fn test_colossus_parity_week_00() {
    parity_part(0);
}

#[test]
fn test_colossus_parity_week_01() {
    parity_part(1);
}

#[test]
fn test_colossus_parity_week_02() {
    parity_part(2);
}

#[test]
fn test_colossus_parity_week_03() {
    parity_part(3);
}

#[test]
fn test_colossus_parity_week_04() {
    parity_part(4);
}

#[test]
fn test_colossus_parity_week_05() {
    parity_part(5);
}

#[test]
fn test_colossus_parity_week_06() {
    parity_part(6);
}

#[test]
fn test_colossus_parity_week_07() {
    parity_part(7);
}

#[test]
fn test_colossus_parity_week_08() {
    parity_part(8);
}

#[test]
fn test_colossus_parity_week_09() {
    parity_part(9);
}

#[test]
fn test_colossus_parity_week_10() {
    parity_part(10);
}

#[test]
fn test_colossus_parity_week_11() {
    parity_part(11);
}

#[test]
fn test_colossus_parity_week_12() {
    parity_part(12);
}

#[test]
fn test_colossus_parity_week_13() {
    parity_part(13);
}

#[test]
fn test_colossus_parity_week_14() {
    parity_part(14);
}

#[test]
fn test_colossus_parity_week_15() {
    parity_part(15);
}

#[test]
fn test_colossus_parity_week_16() {
    parity_part(16);
}

#[test]
fn test_colossus_parity_week_17() {
    parity_part(17);
}

#[test]
fn test_colossus_parity_week_18() {
    parity_part(18);
}

#[test]
fn test_colossus_parity_week_19() {
    parity_part(19);
}

#[test]
fn test_colossus_parity_week_20() {
    parity_part(20);
}

#[test]
fn test_colossus_parity_week_21() {
    parity_part(21);
}

#[test]
fn test_colossus_parity_week_22() {
    parity_part(22);
}

#[test]
fn test_colossus_parity_week_23() {
    parity_part(23);
}

#[test]
fn test_colossus_parity_week_24() {
    parity_part(24);
}

#[test]
fn test_colossus_parity_week_25() {
    parity_part(25);
}

#[test]
fn test_colossus_parity_week_26() {
    parity_part(26);
}

#[test]
fn test_colossus_parity_week_27() {
    parity_part(27);
}

#[test]
fn test_colossus_parity_week_28() {
    parity_part(28);
}

#[test]
fn test_colossus_parity_week_29() {
    parity_part(29);
}

#[test]
fn test_colossus_parity_week_30() {
    parity_part(30);
}

#[test]
fn test_colossus_parity_week_31() {
    parity_part(31);
}

#[test]
fn test_colossus_parity_week_32() {
    parity_part(32);
}

#[test]
fn test_colossus_parity_week_33() {
    parity_part(33);
}

#[test]
fn test_colossus_parity_week_34() {
    parity_part(34);
}

#[test]
fn test_colossus_parity_week_35() {
    parity_part(35);
}

#[test]
fn test_colossus_parity_week_36() {
    parity_part(36);
}

#[test]
fn test_colossus_parity_week_37() {
    parity_part(37);
}

#[test]
fn test_colossus_parity_week_38() {
    parity_part(38);
}

#[test]
fn test_colossus_parity_week_39() {
    parity_part(39);
}

#[test]
fn test_colossus_parity_week_40() {
    parity_part(40);
}

#[test]
fn test_colossus_parity_week_41() {
    parity_part(41);
}

/// An open once a week, from anyone; a raise once a board, of the site's; a place only on a raised
/// board of an opened site.
#[test]
#[feature("safe_dispatcher")]
fn test_colossus_open_and_raise_once() {
    let world = world(WEEK, false);
    assert_eq!(panic_of(safe(world).raise(WEEK, 1).unwrap_err()), errors::NOT_OPENED);
    assert_eq!(try_place(world, builder(0), 1, 0, 1, 0, 0), Result::Err(errors::NOT_OPENED));
    assert_eq!(panic_of(safe(world).open(WEEK + 1).unwrap_err()), errors::WRONG_PERIOD);
    open(world, WEEK);
    assert_eq!(panic_of(safe(world).open(WEEK).unwrap_err()), errors::OPENED);
    assert_eq!(colossus(world).seed(WEEK), seed_of(WEEK));
    assert_eq!(panic_of(safe(world).raise(WEEK, 13).unwrap_err()), errors::NO_BOARD);
    let stones = colossus(world).raise(WEEK, 1);
    assert_eq!(colossus(world).board(WEEK, 1).stones.into(), stones);
    assert_eq!(colossus(world).board(WEEK, 1).holes, 36);
    assert_eq!(colossus(world).site(WEEK).stones, stones);
    assert_eq!(panic_of(safe(world).raise(WEEK, 1).unwrap_err()), errors::RAISED);
    // [Check] No tile before every board is raised (the gauge counts every board's start)
    assert_eq!(try_place(world, builder(0), 1, 0, 1, 0, 0), Result::Err(errors::NOT_RAISED));
    assert_eq!(try_place(world, builder(0), 2, 0, 1, 0, 0), Result::Err(errors::NOT_RAISED));
    assert_eq!(colossus(world).site(WEEK).raised, 1);
    assert_eq!(try_place(world, builder(0), 13, 0, 1, 0, 0), Result::Err(errors::NO_BOARD));
    assert_eq!(try_place(world, builder(0), 0, 0, 1, 0, 0), Result::Err(errors::HEART_CLOSED));
    assert_eq!(try_place(world, builder(0), 1, 3, 1, 0, 0), Result::Err(errors::NOT_IN_HAND));
    // [Check] The week after: the old site is closed to tiles
    at(WEEK + 1, 100);
    assert_eq!(try_place(world, builder(0), 1, 0, 1, 0, 0), Result::Err(errors::NOT_OPENED));
    assert_eq!(panic_of(safe(world).raise(WEEK, 2).unwrap_err()), errors::WRONG_PERIOD);
}

/// The site's size follows the builders of the last Colossus opened: 58 builders need two rings.
#[test]
fn test_colossus_size_from_the_last_builders() {
    let world = world(WEEK, false);
    open(world, WEEK);
    write_site(
        world, WEEK, Site { opened: true, rings: 1, stones: 0, builders: 58, tiers: 0, raised: 0 },
    );
    // Two weeks later: the last opened is still `WEEK`
    at(WEEK + 2, 100);
    assert_eq!(open(world, WEEK + 2), 2);
    assert_eq!(colossus(world).site(WEEK + 2).rings, 2);
    colossus(world).raise(WEEK + 2, 32);
}

/// Two builders aim at the same hole: the second is refused (`'Colossus: not a hole'`).
#[test]
fn test_colossus_same_hole_twice() {
    let world = world(WEEK, false);
    open(world, WEEK);
    // The fixture's first tile laid, by its builder; then the same cell by another builder's
    // card of the same plan
    let attempts = fixture().attempts.span();
    let i = first_laid(attempts);
    colossus(world).raise(WEEK, u32_of(*attempts.at(i + 3)));
    raised_all(world);
    let board = u32_of(*attempts.at(i + 3));
    let card = u8_of(*attempts.at(i + 2));
    let o = u8_of(*attempts.at(i + 4));
    let x = u32_of(*attempts.at(i + 5));
    let y = u32_of(*attempts.at(i + 6));
    at(WEEK, *attempts.at(i));
    let first = builder(*attempts.at(i + 1));
    let plan = *colossus(world).hand(first, WEEK, card / 3).at((card % 3).into());
    place(world, first, board, card, o, x, y);
    let mut b: u64 = 0;
    let mut tried = false;
    while b < 30 && !tried {
        let other = builder(b);
        if other != first {
            if let Option::Some(c) = card_of(world, other, WEEK, 0, plan) {
                assert_eq!(
                    try_place(world, other, board, c, o, x, y), Result::Err(errors::NOT_A_HOLE),
                );
                tried = true;
            }
        }
        b += 1;
    }
    assert!(tried);
}

/// A complete site takes no tile; the heart opens at half the gauge.
#[test]
fn test_colossus_complete_and_heart() {
    let world = world(WEEK, false);
    open(world, WEEK);
    colossus(world).raise(WEEK, 0);
    let stones = colossus(world).site(WEEK).stones;
    write_site(
        world,
        WEEK,
        Site { opened: true, rings: 1, stones: 1024, builders: 0, tiers: 0, raised: 13 },
    );
    assert_eq!(try_place(world, builder(0), 0, 0, 1, 0, 0), Result::Err(errors::COMPLETE));
    write_site(
        world,
        WEEK,
        Site { opened: true, rings: 1, stones: 511, builders: 0, tiers: 0, raised: 13 },
    );
    assert_eq!(try_place(world, builder(0), 0, 0, 1, 0, 0), Result::Err(errors::HEART_CLOSED));
    write_site(
        world,
        WEEK,
        Site { opened: true, rings: 1, stones: 512, builders: 0, tiers: 0, raised: 13 },
    );
    // Open: the cell (0, 0) of the heart is then judged by the board's rules
    let result = try_place(world, builder(0), 0, 0, 1, 0, 0);
    assert!(result != Result::Err(errors::HEART_CLOSED));
    assert!(stones < 512);
}

/// The tiers are claimed during the week, each once, the top ten's Cobbles only after it; claims
/// of several weeks in one call; a builder who laid nothing claims nothing.
#[test]
fn test_colossus_claims() {
    let world = world(WEEK, true);
    open(world, WEEK);
    let attempts = fixture().attempts.span();
    // The fixture's first tile laid
    let i = first_laid(attempts);
    colossus(world).raise(WEEK, u32_of(*attempts.at(i + 3)));
    raised_all(world);
    at(WEEK, *attempts.at(i));
    let who = builder(*attempts.at(i + 1));
    place(
        world,
        who,
        u32_of(*attempts.at(i + 3)),
        u8_of(*attempts.at(i + 2)),
        u8_of(*attempts.at(i + 4)),
        u32_of(*attempts.at(i + 5)),
        u32_of(*attempts.at(i + 6)),
    );
    // Nothing reached yet
    assert_eq!(try_claim(world, who, array![WEEK]), Result::Err(errors::NOTHING));
    // The gauge at 50 %: the first two tiers
    let site = colossus(world).site(WEEK);
    write_site(world, WEEK, Site { tiers: 0x3, ..site });
    assert_eq!(claim(world, who, array![WEEK]), 25);
    assert_eq!(try_claim(world, who, array![WEEK]), Result::Err(errors::NOTHING));
    assert_eq!(try_claim(world, builder(29), array![WEEK]), Result::Err(errors::NOTHING));
    // After the week: the top ten's first place (the only builder) and the next week's tiers
    at(WEEK + 1, 100);
    set_word(world, seed_of(WEEK + 1));
    open(world, WEEK + 1);
    write_site(world, WEEK, Site { tiers: 0x7, ..site });
    let expected = if colossus(world).builder(who, WEEK).in_top {
        150 + 20
    } else {
        20
    };
    assert_eq!(claim(world, who, array![WEEK, WEEK + 1]), expected);
    assert_eq!(cobbles_of(world, who), 25 + expected.into());
}

/// A builder ranks from their first tile, with no stone (the client's ranking): alone in the
/// week, a tile that closes nothing takes the first place and its 150 Cobbles.
#[test]
fn test_colossus_top_ten_without_stones() {
    let world = world(WEEK, true);
    open(world, WEEK);
    colossus(world).raise(WEEK, 1);
    raised_all(world);
    at(WEEK, 600);
    let who = builder(0);
    assert_eq!(place(world, who, 1, 0, 3, 5, 1), 0);
    let state = colossus(world).builder(who, WEEK);
    assert!(state.in_top);
    assert_eq!(state.at, start_of(WEEK) + 600);
    let top = colossus(world).top(WEEK);
    assert_eq!(*top.at(0).player, who.into());
    assert_eq!(*top.at(0).stones, 0);
    at(WEEK + 1, 100);
    assert_eq!(claim(world, who, array![WEEK]), 150);
}

/// An open, a raise and a place call nothing but the VRF (no `Account` set); a claim then reverts
/// on the missing `Account`.
#[test]
fn test_colossus_calls() {
    let world = world(WEEK, false);
    open(world, WEEK);
    let attempts = fixture().attempts.span();
    let i = first_laid(attempts);
    colossus(world).raise(WEEK, u32_of(*attempts.at(i + 3)));
    raised_all(world);
    at(WEEK, *attempts.at(i));
    let who = builder(*attempts.at(i + 1));
    place(
        world,
        who,
        u32_of(*attempts.at(i + 3)),
        u8_of(*attempts.at(i + 2)),
        u8_of(*attempts.at(i + 4)),
        u32_of(*attempts.at(i + 5)),
        u32_of(*attempts.at(i + 6)),
    );
    let site = colossus(world).site(WEEK);
    write_site(world, WEEK, Site { tiers: 0x1, ..site });
    assert_eq!(try_claim(world, who, array![WEEK]), Result::Err('Colossus: account not set'));
}
