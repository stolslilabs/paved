//! The village v2 (#1189, B5; `docs/architecture/village-v2.md`): the layouts against game-core's
//! (`contracts/fixtures/village.json`, read by both sides: each case saved on `LayoutComponent`'s
//! test host, its refusal or its score the fixture's), the packing, the canonical order, the slots
//! and the activation, and `Village` on the `Engine` class with `Account`'s estate: one call per
//! save, none per activation.

use paved::components::layout::LayoutComponent::{
    Event as LayoutEvent, LayoutActivated, LayoutSaved,
};
use paved::estate::inventory::{add, copies, locate};
use paved::estate::starters::starter_index;
use paved::mocks::layout_host::{
    ILayoutHostMockDispatcher, ILayoutHostMockDispatcherTrait, ILayoutHostMockSafeDispatcher,
    ILayoutHostMockSafeDispatcherTrait, LayoutHostMock,
};
use paved::ports::estate::Estate;
use paved::ports::facts::FACT_LAYOUT_SAVED;
use paved::structure::tables::PLAN_COUNT;
use paved::systems::account::{IAccountEstateDispatcher, IAccountEstateDispatcherTrait};
use paved::systems::village::{
    IVillageAdminDispatcher, IVillageAdminDispatcherTrait, IVillageAdminSafeDispatcher,
    IVillageAdminSafeDispatcherTrait, IVillageDispatcher, IVillageDispatcherTrait,
    IVillageSafeDispatcher, IVillageSafeDispatcherTrait, Layout, Village,
};
use paved::tests::setup::setup::{OWNER, PLAYER, engine_class};
use paved::village::errors;
use paved::village::packing::{
    LayoutHead, LayoutTile, MAX_FELTS, ORIGIN, decode, encode, pack_head, tile_bits, unpack_head,
};
use paved::village::rules::{
    CANNOT_PLACE, NONE, NOT_CONNECTED, OUT_OF_ORDER, TOO_MANY_TILES, error_of, refusal, town_hall,
};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, mock_call, spy_events,
    start_cheat_caller_address,
};
use starknet::ContractAddress;

// Fixture: `contracts/fixtures/village.json` (`packages/game-core/scripts/village-fixture.ts`), its
// keys in alphabetical order (`read_json`), an array of arrays flattened (no inner length)

#[derive(Drop, Serde)]
struct VillageFixture {
    /// Per case: `[slots, refusal, score, n, (plan, orientation, x, y) x n, inventory x 19]`.
    cases: Array<u32>,
    origin: u8,
    /// `[plan, orientation, x, y]` per cell.
    town_hall: Array<u8>,
    version: u8,
}

#[derive(Drop, Debug)]
struct Case {
    slots: u8,
    refusal: u8,
    score: u32,
    tiles: Array<LayoutTile>,
    /// The inventory's page (19 plans: one page).
    page: felt252,
}

fn fixture() -> VillageFixture {
    FileParser::<VillageFixture>::parse_json(@FileTrait::new("fixtures/village.json")).unwrap()
}

fn narrow(value: u32) -> u8 {
    value.try_into().unwrap()
}

fn cases() -> Array<Case> {
    cases_in(0, 0xffffffff)
}

/// The fixture's cases `from` (included) to `to` (excluded); the others are skipped, not read.
fn cases_in(from: u32, to: u32) -> Array<Case> {
    let values = fixture().cases.span();
    let mut cases: Array<Case> = array![];
    let mut at: u32 = 0;
    let mut index: u32 = 0;
    while at != values.len() && index < to {
        let n = *values.at(at + 3);
        if index < from {
            at += 4 + 4 * n + PLAN_COUNT.into();
            index += 1;
            continue;
        }
        let mut tiles: Array<LayoutTile> = array![];
        let mut i: u32 = 0;
        while i != n {
            let base = at + 4 + 4 * i;
            tiles
                .append(
                    LayoutTile {
                        plan: narrow(*values.at(base)),
                        orientation: narrow(*values.at(base + 1)),
                        x: narrow(*values.at(base + 2)),
                        y: narrow(*values.at(base + 3)),
                    },
                );
            i += 1;
        }
        let mut page: felt252 = 0;
        let mut plan: u8 = 1;
        while plan <= PLAN_COUNT {
            let held = *values.at(at + 4 + 4 * n + plan.into() - 1);
            page = add(page, copies(held.try_into().unwrap(), locate(plan).unwrap().1));
            plan += 1;
        }
        cases
            .append(
                Case {
                    slots: narrow(*values.at(at)),
                    refusal: narrow(*values.at(at + 1)),
                    score: *values.at(at + 2),
                    tiles,
                    page,
                },
            );
        at += 4 + 4 * n + PLAN_COUNT.into();
        index += 1;
    }
    cases
}

/// A tile at `(x, y)` relative to the Town Hall's south-west cell.
fn tile(plan: u8, orientation: u8, x: i8, y: i8) -> LayoutTile {
    let origin: i16 = ORIGIN.into();
    let x: i16 = origin + x.into();
    let y: i16 = origin + y.into();
    LayoutTile { plan, orientation, x: x.try_into().unwrap(), y: y.try_into().unwrap() }
}

// Parity with game-core

#[test]
fn test_town_hall_matches_game_core() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    assert_eq!(fixture.origin, ORIGIN);
    let mut expected = fixture.town_hall.span();
    for cell in town_hall() {
        assert_eq!(*cell.plan, *expected.pop_front().unwrap());
        assert_eq!(*cell.orientation, *expected.pop_front().unwrap());
        assert_eq!(*cell.x, *expected.pop_front().unwrap());
        assert_eq!(*cell.y, *expected.pop_front().unwrap());
    }
    assert!(expected.is_empty());
}

/// `refusal` gives game-core's refusal on every case, but the edges (`cannot-place`: the
/// engine's, `refusal` passes it). Each case's tiles are in the order the client sends them.
#[test]
fn test_refusals_match_game_core() {
    let mut count: u32 = 0;
    for case in cases() {
        let expected = if case.refusal == CANNOT_PLACE {
            NONE
        } else {
            case.refusal
        };
        let got = refusal(case.tiles.span(), case.slots, array![case.page].span());
        assert_eq!(got, expected, "case {}", count);
        count += 1;
    }
    // The chunks of `test_cases_save_as_game_core_*` save cases 0 to 179
    assert!(count > 150 && count <= 180);
}

fn host() -> ContractAddress {
    let class = declare("LayoutHostMock").unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into()]).unwrap();
    address
}

/// The fixture's cases `from` to `to`, each saved on the host by a player of its own, into slot
/// 0, against its slots and inventory: refused with the refusal's error, or saved with the score.
fn save_cases(from: u32, to: u32) {
    let host = host();
    let safe = ILayoutHostMockSafeDispatcher { contract_address: host };
    let view = ILayoutHostMockDispatcher { contract_address: host };
    let cases = cases_in(from, to);
    let mut index = from;
    for case in cases.span() {
        view.set_estate_of(1, *case.slots, 1, *case.page);
        let player: felt252 = 0x1000 + index.into();
        let player: ContractAddress = player.try_into().unwrap();
        start_cheat_caller_address(host, player);
        let packed = encode(case.tiles.span());
        #[feature("safe_dispatcher")]
        let saved = safe.save_layout(0, packed.span());
        match saved {
            Ok(score) => {
                assert_eq!(*case.refusal, NONE, "case {} saved", index);
                assert_eq!(score, *case.score, "case {} score", index);
                let layout = view.layout(player.into(), 0);
                assert_eq!(layout.score, *case.score);
                let tiles: u32 = layout.tiles.into();
                assert_eq!(tiles, case.tiles.len());
                assert_eq!(layout.slots, *case.slots);
                assert_eq!(layout.packed, packed.span());
            },
            Err(error) => {
                assert_eq!(*error.at(0), error_of(*case.refusal), "case {} refused", index);
            },
        }
        index += 1;
    }
    assert!(index > from);
}

/// `Village`'s fact for the tutorial (#1191): a layout saved with a tile placed, kept when the
/// slot is emptied later.
#[test]
fn test_facts_a_layout_saved() {
    let host = host();
    let view = ILayoutHostMockDispatcher { contract_address: host };
    let mut saved = false;
    let mut index = 0;
    for case in cases().span() {
        if saved || *case.refusal != NONE || case.tiles.len() == 0 {
            continue;
        }
        view.set_estate_of(1, *case.slots, 0x7, *case.page);
        let player: ContractAddress = (0x2000 + index).try_into().unwrap();
        assert_eq!(view.facts(player.into()), 0);
        start_cheat_caller_address(host, player);
        view.save_layout(2, encode(case.tiles.span()).span());
        assert_eq!(view.facts(player.into()), FACT_LAYOUT_SAVED);
        // The slot emptied (the Town Hall alone): the fact stays
        let empty: Array<LayoutTile> = array![];
        view.save_layout(2, encode(empty.span()).span());
        assert_eq!(view.layout(player.into(), 2).tiles, 0);
        assert_eq!(view.facts(player.into()), FACT_LAYOUT_SAVED);
        saved = true;
        index += 1;
    }
    assert!(saved);
}

#[test]
fn test_cases_save_as_game_core_00() {
    save_cases(0, 5);
}

#[test]
fn test_cases_save_as_game_core_01() {
    save_cases(5, 10);
}

#[test]
fn test_cases_save_as_game_core_02() {
    save_cases(10, 15);
}

#[test]
fn test_cases_save_as_game_core_03() {
    save_cases(15, 20);
}

#[test]
fn test_cases_save_as_game_core_04() {
    save_cases(20, 25);
}

#[test]
fn test_cases_save_as_game_core_05() {
    save_cases(25, 30);
}

#[test]
fn test_cases_save_as_game_core_06() {
    save_cases(30, 35);
}

#[test]
fn test_cases_save_as_game_core_07() {
    save_cases(35, 40);
}

#[test]
fn test_cases_save_as_game_core_08() {
    save_cases(40, 45);
}

#[test]
fn test_cases_save_as_game_core_09() {
    save_cases(45, 50);
}

#[test]
fn test_cases_save_as_game_core_10() {
    save_cases(50, 55);
}

#[test]
fn test_cases_save_as_game_core_11() {
    save_cases(55, 60);
}

#[test]
fn test_cases_save_as_game_core_12() {
    save_cases(60, 65);
}

#[test]
fn test_cases_save_as_game_core_13() {
    save_cases(65, 70);
}

#[test]
fn test_cases_save_as_game_core_14() {
    save_cases(70, 75);
}

#[test]
fn test_cases_save_as_game_core_15() {
    save_cases(75, 80);
}

#[test]
fn test_cases_save_as_game_core_16() {
    save_cases(80, 85);
}

#[test]
fn test_cases_save_as_game_core_17() {
    save_cases(85, 90);
}

#[test]
fn test_cases_save_as_game_core_18() {
    save_cases(90, 95);
}

#[test]
fn test_cases_save_as_game_core_19() {
    save_cases(95, 100);
}

#[test]
fn test_cases_save_as_game_core_20() {
    save_cases(100, 105);
}

#[test]
fn test_cases_save_as_game_core_21() {
    save_cases(105, 110);
}

#[test]
fn test_cases_save_as_game_core_22() {
    save_cases(110, 115);
}

#[test]
fn test_cases_save_as_game_core_23() {
    save_cases(115, 120);
}

#[test]
fn test_cases_save_as_game_core_24() {
    save_cases(120, 125);
}

#[test]
fn test_cases_save_as_game_core_25() {
    save_cases(125, 130);
}

#[test]
fn test_cases_save_as_game_core_26() {
    save_cases(130, 135);
}

#[test]
fn test_cases_save_as_game_core_27() {
    save_cases(135, 140);
}

#[test]
fn test_cases_save_as_game_core_28() {
    save_cases(140, 145);
}

#[test]
fn test_cases_save_as_game_core_29() {
    save_cases(145, 150);
}

#[test]
fn test_cases_save_as_game_core_30() {
    save_cases(150, 155);
}

#[test]
fn test_cases_save_as_game_core_31() {
    save_cases(155, 160);
}

#[test]
fn test_cases_save_as_game_core_32() {
    save_cases(160, 165);
}

#[test]
fn test_cases_save_as_game_core_33() {
    save_cases(165, 170);
}

#[test]
fn test_cases_save_as_game_core_34() {
    save_cases(170, 175);
}

#[test]
fn test_cases_save_as_game_core_35() {
    save_cases(175, 180);
}

// The packing

#[test]
fn test_packing_round_trips() {
    for case in cases() {
        let packed = encode(case.tiles.span());
        assert_eq!(packed.len(), (case.tiles.len() + 8) / 9);
        assert_eq!(decode(packed.span()), case.tiles);
    }
    assert_eq!(decode(array![].span()), array![]);
}

#[test]
fn test_packing_a_tile_is_25_bits() {
    let t = LayoutTile { plan: 0xff, orientation: 7, x: 0x7f, y: 0x7f };
    assert_eq!(tile_bits(t), 0x1ffffff);
    let one = tile(17, 2, -1, 3);
    assert_eq!(tile_bits(one), 17 + 2 * 0x100 + 63 * 0x800 + 67 * 0x40000);
    assert_eq!(encode(array![one].span()), array![tile_bits(one).into()]);
}

#[test]
#[should_panic(expected: 'Village: bad packing')]
fn test_packing_refuses_a_tile_after_a_gap() {
    // Tile 0, nothing, then tile 2
    let bits = tile_bits(tile(17, 1, 1, -1));
    let gap: felt252 = (bits + bits * 0x4000000000000).into();
    decode(array![gap].span());
}

#[test]
#[should_panic(expected: 'Village: bad packing')]
fn test_packing_refuses_a_felt_not_full_before_the_last() {
    let one = tile(17, 1, 1, -1);
    let first = encode(array![one].span());
    decode(array![*first.at(0), *first.at(0)].span());
}

#[test]
#[should_panic(expected: 'Village: bad packing')]
fn test_packing_refuses_an_empty_felt() {
    decode(array![0].span());
}

#[test]
#[should_panic(expected: 'Village: bad packing')]
fn test_packing_refuses_the_high_half_before_the_low_is_full() {
    let bits: felt252 = tile_bits(tile(17, 1, 1, -1)).into();
    decode(array![bits * 0x100000000000000000000000000000000].span());
}

#[test]
#[should_panic(expected: 'Village: bad packing')]
fn test_packing_refuses_bits_above_the_tiles() {
    let mut tiles: Array<LayoutTile> = array![];
    let mut i: i8 = 0;
    while i != 5 {
        tiles.append(tile(17, 1, i, -1));
        i += 1;
    }
    let packed = *encode(tiles.span()).at(0);
    // Bit 125 of the low half
    decode(array![packed + 0x20000000000000000000000000000000].span());
}

#[test]
#[should_panic(expected: 'Village: too many tiles')]
fn test_packing_refuses_a_fourth_felt() {
    decode(array![1, 1, 1, 1].span());
}

#[test]
fn test_packing_head_round_trips() {
    let head = LayoutHead { tiles: 26, slots: 27, score: 0xffffffff };
    assert_eq!(unpack_head(pack_head(head)), head);
    assert_eq!(unpack_head(0), Default::default());
    assert_eq!(MAX_FELTS, 3);
}

// The canonical order

/// Two stops, one south of the Town Hall's south-east cell, one west of its north-west cell: the
/// walk reaches the south one first (from the south-east cell, the second of the queue).
fn two_stops() -> Array<LayoutTile> {
    array![tile(17, 1, 1, -1), tile(17, 1, -1, 1)]
}

#[test]
fn test_order_the_walks_is_taken_any_other_refused() {
    let page = add(copies(2, locate(17).unwrap().1), 0);
    assert_eq!(refusal(two_stops().span(), 9, array![page].span()), NONE);
    let swapped = array![tile(17, 1, -1, 1), tile(17, 1, 1, -1)];
    assert_eq!(refusal(swapped.span(), 9, array![page].span()), OUT_OF_ORDER);
    // A tile next to the second only: after it
    let chain = array![tile(17, 1, 1, -1), tile(17, 1, -1, 1), tile(17, 1, 1, -2)];
    let page = add(copies(3, locate(17).unwrap().1), 0);
    assert_eq!(refusal(chain.span(), 9, array![page].span()), NONE);
    let early = array![tile(17, 1, 1, -1), tile(17, 1, 1, -2), tile(17, 1, -1, 1)];
    assert_eq!(refusal(early.span(), 9, array![page].span()), OUT_OF_ORDER);
    // Not reached at all: not connected, after the tiles the walk reaches
    let far = array![tile(17, 1, 1, -1), tile(17, 1, -1, 1), tile(17, 1, 5, 5)];
    assert_eq!(refusal(far.span(), 9, array![page].span()), NOT_CONNECTED);
    assert_eq!(refusal(far.span(), 3, array![page].span()), TOO_MANY_TILES);
}

// `LayoutComponent` on its host

fn founded_host(slots: u8, bought: u8) -> (ContractAddress, ILayoutHostMockDispatcher) {
    let host = host();
    let view = ILayoutHostMockDispatcher { contract_address: host };
    let page = add(copies(30, locate(17).unwrap().1), copies(30, locate(10).unwrap().1));
    view.set_estate_of(1, slots, bought, page);
    start_cheat_caller_address(host, PLAYER());
    (host, view)
}

#[test]
#[feature("safe_dispatcher")]
fn test_save_refuses_the_slot_and_the_founding_first() {
    let (host, view) = founded_host(9, 1);
    let safe = ILayoutHostMockSafeDispatcher { contract_address: host };
    let packed = encode(two_stops().span());
    let refused = safe.save_layout(3, packed.span());
    assert_eq!(*refused.unwrap_err().at(0), errors::NOT_A_SLOT);
    let refused = safe.save_layout(1, packed.span());
    assert_eq!(*refused.unwrap_err().at(0), errors::SLOT_LOCKED);
    view.set_estate_of(0, 0, 0, 0);
    let refused = safe.save_layout(0, packed.span());
    assert_eq!(*refused.unwrap_err().at(0), errors::NOT_FOUNDED);
    let refused = safe.save_layout(0, array![0].span());
    assert_eq!(*refused.unwrap_err().at(0), errors::BAD_PACKING);
}

#[test]
fn test_save_the_town_hall_alone_scores_0() {
    let (_, view) = founded_host(9, 1);
    assert_eq!(view.save_layout(0, array![].span()), 0);
    let layout = view.layout(PLAYER().into(), 0);
    assert_eq!(layout, Layout { slot: 0, tiles: 0, slots: 9, score: 0, packed: array![].span() });
    assert_eq!(view.active_layout(PLAYER().into()), layout);
}

#[test]
fn test_save_writes_the_slot_and_emits() {
    let (host, view) = founded_host(11, 0b101);
    let packed = encode(two_stops().span());
    let mut spy = spy_events();
    let score = view.save_layout(2, packed.span());
    assert!(score > 0);
    let saved = Layout { slot: 2, tiles: 2, slots: 11, score, packed: packed.span() };
    assert_eq!(view.layout(PLAYER().into(), 2), saved);
    spy
        .assert_emitted(
            @array![
                (
                    host,
                    LayoutHostMock::Event::LayoutEvent(
                        LayoutEvent::LayoutSaved(
                            LayoutSaved {
                                player_id: PLAYER().into(),
                                slot: 2,
                                tiles: 2,
                                slots: 11,
                                score,
                                active: false,
                                packed: packed.span(),
                            },
                        ),
                    ),
                ),
            ],
        );
    // Slot 0 untouched and active, empty; another player has nothing
    assert_eq!(view.active_layout(PLAYER().into()).slots, 0);
    assert_eq!(view.layout('OTHER', 2).slots, 0);
    assert_eq!(view.layout(PLAYER().into(), 3).slots, 0);
}

#[test]
#[feature("safe_dispatcher")]
fn test_activate_a_saved_slot_only() {
    let (host, view) = founded_host(11, 0b111);
    let safe = ILayoutHostMockSafeDispatcher { contract_address: host };
    let refused = safe.activate_layout(1);
    assert_eq!(*refused.unwrap_err().at(0), errors::SLOT_EMPTY);
    let refused = safe.activate_layout(3);
    assert_eq!(*refused.unwrap_err().at(0), errors::NOT_A_SLOT);
    let score = view.save_layout(1, encode(two_stops().span()).span());
    let mut spy = spy_events();
    view.activate_layout(1);
    spy
        .assert_emitted(
            @array![
                (
                    host,
                    LayoutHostMock::Event::LayoutEvent(
                        LayoutEvent::LayoutActivated(
                            LayoutActivated { player_id: PLAYER().into(), slot: 1 },
                        ),
                    ),
                ),
            ],
        );
    let active = view.active_layout(PLAYER().into());
    assert_eq!((active.slot, active.tiles, active.score), (1, 2, score));
    // The Town Hall's level or the inventory may have changed since: nothing is read
    view.set_estate_of(0, 0, 0, 0);
    view.activate_layout(1);
}

/// Open point 1 (the default): saving the active slot changes what attackers face at once.
#[test]
fn test_save_over_the_active_slot_changes_it_at_once() {
    let (_, view) = founded_host(9, 1);
    let three = array![tile(17, 1, 1, -1), tile(17, 1, -1, 1), tile(17, 1, 1, -2)];
    view.save_layout(0, encode(three.span()).span());
    assert_eq!(view.active_layout(PLAYER().into()).tiles, 3);
    // A shorter layout over it: the head counts its tiles
    let one = array![tile(17, 1, 1, -1)];
    let score = view.save_layout(0, encode(one.span()).span());
    let active = view.active_layout(PLAYER().into());
    assert_eq!((active.tiles, active.score), (1, score));
    assert_eq!(active.packed, encode(one.span()).span());
}

#[test]
#[should_panic(expected: 'Tile: cannot place')]
fn test_save_refuses_an_edge_that_does_not_match() {
    let (_, view) = founded_host(9, 1);
    // A straight road (plan 10) facing North is a west-east road: its north edge is forest
    // against the south-east cell's road south
    view.save_layout(0, encode(array![tile(10, 1, 1, -1)].span()).span());
}

// `Village` on the `Engine` class, with `Account`'s estate

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

fn village(estate: ContractAddress) -> ContractAddress {
    deploy("Village", array![OWNER().into(), estate.into(), engine_class()])
}

/// The case of the starter layout `PLAYER`'s address picks: the fixture's starters follow the
/// Town Hall alone (case 0), in their index order.
fn starter_case() -> Case {
    let mut cases = cases();
    let index: u32 = starter_index(PLAYER().into()).into();
    let mut i = 0;
    while i != index + 1 {
        cases.pop_front().unwrap();
        i += 1;
    }
    cases.pop_front().unwrap()
}

#[test]
fn test_found_then_save_the_starter_layout() {
    let account = deploy("Account", array![OWNER().into()]);
    let village = village(account);
    start_cheat_caller_address(account, PLAYER());
    IAccountEstateDispatcher { contract_address: account }.found();
    start_cheat_caller_address(village, PLAYER());
    let case = starter_case();
    assert_eq!(case.slots, 9);
    let packed = encode(case.tiles.span());
    let score = IVillageDispatcher { contract_address: village }.save_layout(0, packed.span());
    assert_eq!(score, case.score);
    let active = IVillageDispatcher { contract_address: village }.active_layout(PLAYER().into());
    assert_eq!(active, Layout { slot: 0, tiles: 8, slots: 9, score, packed: packed.span() });
}

#[test]
#[feature("safe_dispatcher")]
fn test_save_refused_before_the_founding() {
    let account = deploy("Account", array![OWNER().into()]);
    let village = village(account);
    start_cheat_caller_address(village, PLAYER());
    let refused = IVillageSafeDispatcher { contract_address: village }
        .save_layout(0, array![].span());
    assert_eq!(*refused.unwrap_err().at(0), errors::NOT_FOUNDED);
}

/// A save makes one call (the estate, mocked once at an address with no contract: a second call
/// would fail); the first activation one (`Matchmaker.join`, mocked once the same way, #1330),
/// a later one none.
#[test]
fn test_one_call_per_save_one_at_the_first_activation() {
    let nowhere: ContractAddress = 'NO ACCOUNT'.try_into().unwrap();
    let pool: ContractAddress = 'NO MATCHMAKER'.try_into().unwrap();
    let village = village(nowhere);
    start_cheat_caller_address(village, OWNER());
    IVillageAdminDispatcher { contract_address: village }.set_matchmaker(pool);
    let page = copies(2, locate(17).unwrap().1);
    let estate = Estate { level: 1, slots: 9, bought: 1, inventory: array![page].span() };
    mock_call(nowhere, selector!("estate"), estate, 1);
    mock_call(pool, selector!("join"), (), 1);
    start_cheat_caller_address(village, PLAYER());
    let dispatcher = IVillageDispatcher { contract_address: village };
    let admin = IVillageAdminDispatcher { contract_address: village };
    let score = dispatcher.save_layout(0, encode(two_stops().span()).span());
    assert!(!admin.joined(PLAYER().into()));
    dispatcher.activate_layout(0);
    assert!(admin.joined(PLAYER().into()));
    dispatcher.activate_layout(0);
    assert_eq!(dispatcher.active_layout(PLAYER().into()).score, score);
}

/// The first activation joins the pool: refused while no `Matchmaker` is set, so no village is
/// left out of it.
#[test]
#[feature("safe_dispatcher")]
fn test_first_activation_refused_without_a_matchmaker() {
    let nowhere: ContractAddress = 'NO ACCOUNT'.try_into().unwrap();
    let village = village(nowhere);
    let page = copies(2, locate(17).unwrap().1);
    let estate = Estate { level: 1, slots: 9, bought: 1, inventory: array![page].span() };
    mock_call(nowhere, selector!("estate"), estate, 1);
    start_cheat_caller_address(village, PLAYER());
    IVillageDispatcher { contract_address: village }
        .save_layout(0, encode(two_stops().span()).span());
    let refused = IVillageSafeDispatcher { contract_address: village }.activate_layout(0);
    assert_eq!(*refused.unwrap_err().at(0), Village::NO_MATCHMAKER);
}

#[test]
#[feature("safe_dispatcher")]
fn test_set_matchmaker_by_the_owner_never_zero() {
    let village = village('NO ACCOUNT'.try_into().unwrap());
    let safe = IVillageAdminSafeDispatcher { contract_address: village };
    start_cheat_caller_address(village, PLAYER());
    assert!(safe.set_matchmaker(PLAYER()).is_err());
    start_cheat_caller_address(village, OWNER());
    let refused = safe.set_matchmaker(0.try_into().unwrap());
    assert_eq!(*refused.unwrap_err().at(0), Village::ZERO_MATCHMAKER);
    let mut spy = spy_events();
    IVillageAdminDispatcher { contract_address: village }.set_matchmaker(PLAYER());
    assert_eq!(IVillageAdminDispatcher { contract_address: village }.matchmaker(), PLAYER());
    spy
        .assert_emitted(
            @array![
                (
                    village,
                    Village::Event::MatchmakerSet(Village::MatchmakerSet { matchmaker: PLAYER() }),
                ),
            ],
        );
}

#[test]
#[feature("safe_dispatcher")]
fn test_set_estate_by_the_owner_never_zero() {
    let account = deploy("Account", array![OWNER().into()]);
    let village = village(account);
    let safe = IVillageAdminSafeDispatcher { contract_address: village };
    start_cheat_caller_address(village, PLAYER());
    assert!(safe.set_estate(PLAYER()).is_err());
    start_cheat_caller_address(village, OWNER());
    let refused = safe.set_estate(0.try_into().unwrap());
    assert_eq!(*refused.unwrap_err().at(0), errors::ZERO_ADDRESS);
    IVillageAdminDispatcher { contract_address: village }.set_estate(PLAYER());
    assert_eq!(IVillageAdminDispatcher { contract_address: village }.estate(), PLAYER());
}
