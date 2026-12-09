//! The inventory, the Town Hall and the layout slots (#1186, B2,
//! `docs/architecture/village-v2.md`):
//! the rules against game-core's (`contracts/fixtures/estate.json`, read by both sides), the
//! inventory's packing, and `Account`'s entry points. `Account` is deployed alone, with no wiring:
//! a founding, an upgrade and a slot's purchase that called another contract would fail here.

use paved::components::hall::HallComponent::{
    Event as HallEvent, Founded, LayoutSlotBought, TownHallUpgraded,
};
use paved::components::purse::PurseComponent::{CobblesSpent, Event as PurseEvent};
use paved::estate::inventory::{
    COUNT_MAX, PAGES, PER_PAGE, add, copies, count_at, has_all, locate, plans_in_page,
};
use paved::estate::rules::{
    LAYOUT_SLOTS, TOWN_HALL_LEVELS, hall_byte, layout_slot_price, layout_slot_refusal, slot_bit,
    town_hall_player_level, town_hall_price, town_hall_refusal, town_hall_slots,
};
use paved::estate::starters::{STARTER_LAYOUTS, STARTER_TILES, starter_index, starter_plans};
use paved::ports::estate::{IEstateDispatcher, IEstateDispatcherTrait};
use paved::structure::tables::PLAN_COUNT;
use paved::systems::account::{
    Account, IAccountDispatcher, IAccountDispatcherTrait, IAccountEstateDispatcher,
    IAccountEstateDispatcherTrait, IAccountEstateSafeDispatcher, IAccountEstateSafeDispatcherTrait,
    Purse, PursePacking,
};
use paved::tests::setup::setup::{OWNER, PLAYER};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, map_entry_address,
    spy_events, start_cheat_caller_address, store,
};
use starknet::ContractAddress;

// Fixture: `contracts/fixtures/estate.json`, its keys in alphabetical order (`read_json`), an array
// of arrays flattened (no inner length)

#[derive(Drop, Serde)]
struct LayoutSlotsFixture {
    prices: Array<u32>,
    /// `[bought bitmap, slot, confirmed price, cobbles, refusal]` per case.
    refusals: Array<u32>,
}

#[derive(Drop, Serde)]
struct StartersFixture {
    indexes: Array<u8>,
    /// `STARTER_TILES` plans per layout.
    plans: Array<u8>,
    players: Array<felt252>,
    tiles: u8,
}

#[derive(Drop, Serde)]
struct TownHallFixture {
    levels: u8,
    player_levels: Array<u16>,
    prices: Array<u32>,
    /// `[level, player level, confirmed price, cobbles, refusal]` per case.
    refusals: Array<u32>,
    slots: Array<u8>,
}

#[derive(Drop, Serde)]
struct EstateFixture {
    layout_slots: LayoutSlotsFixture,
    starters: StartersFixture,
    town_hall: TownHallFixture,
    version: u8,
}

fn fixture() -> EstateFixture {
    FileParser::<EstateFixture>::parse_json(@FileTrait::new("fixtures/estate.json")).unwrap()
}

fn narrow(value: u32) -> u8 {
    value.try_into().unwrap()
}

// Parity with game-core

#[test]
fn test_town_hall_tables_match_game_core() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    let hall = fixture.town_hall;
    assert_eq!(hall.levels, TOWN_HALL_LEVELS);
    assert_eq!(hall.prices.len(), TOWN_HALL_LEVELS.into());
    let mut level: u8 = 1;
    while level <= TOWN_HALL_LEVELS {
        let index: u32 = (level - 1).into();
        // game-core's tables are by level, index `level - 1`; the price and the player level of
        // the upgrade from `level` are those of `level + 1` (0 at the last)
        assert_eq!(town_hall_slots(level), *hall.slots.at(index));
        if level < TOWN_HALL_LEVELS {
            assert_eq!(town_hall_price(level), *hall.prices.at(index + 1));
            assert_eq!(town_hall_player_level(level), *hall.player_levels.at(index + 1));
        } else {
            assert_eq!(town_hall_price(level), 0);
            assert_eq!(town_hall_player_level(level), 0);
        }
        level += 1;
    }
    assert_eq!(town_hall_slots(0), 0);
}

/// The fixture's cases of 5 values, one span each.
fn cases(values: Array<u32>) -> Array<Span<u32>> {
    let values = values.span();
    assert_eq!(values.len() % 5, 0);
    let mut cases = array![];
    let mut at = 0;
    while at != values.len() {
        cases.append(values.slice(at, 5));
        at += 5;
    }
    cases
}

#[test]
fn test_town_hall_refusals_match_game_core() {
    for case in cases(fixture().town_hall.refusals) {
        let refusal = town_hall_refusal(
            narrow(*case.at(0)),
            (*case.at(1)).try_into().unwrap(),
            *case.at(2),
            (*case.at(3)).into(),
        );
        assert_eq!(refusal, narrow(*case.at(4)), "case {:?}", case);
    }
}

#[test]
fn test_layout_slots_match_game_core() {
    let slots = fixture().layout_slots;
    assert_eq!(slots.prices.len(), LAYOUT_SLOTS.into());
    let mut slot: u8 = 0;
    while slot != LAYOUT_SLOTS {
        assert_eq!(layout_slot_price(slot), Some(*slots.prices.at(slot.into())));
        slot += 1;
    }
    assert_eq!(layout_slot_price(LAYOUT_SLOTS), None);
    for case in cases(slots.refusals) {
        let refusal = layout_slot_refusal(
            narrow(*case.at(0)), narrow(*case.at(1)), *case.at(2), (*case.at(3)).into(),
        );
        assert_eq!(refusal, narrow(*case.at(4)), "case {:?}", case);
    }
}

#[test]
fn test_starter_layouts_match_game_core() {
    let starters = fixture().starters;
    assert_eq!(starters.tiles, STARTER_TILES);
    let tiles: u32 = STARTER_TILES.into();
    assert_eq!(starters.plans.len(), tiles * STARTER_LAYOUTS.into());
    let plans = starters.plans.span();
    let mut index: u8 = 0;
    while index != STARTER_LAYOUTS {
        let mut packed = starter_plans(index);
        for plan in plans.slice(index.into() * tiles, tiles) {
            assert_eq!(*plan, (packed % 0x100).try_into().unwrap(), "layout {}", index);
            packed /= 0x100;
        }
        assert_eq!(packed, 0);
        index += 1;
    }
    let mut i = 0;
    while i != starters.players.len() {
        assert_eq!(starter_index(*starters.players.at(i)), *starters.indexes.at(i));
        i += 1;
    }
}

// The inventory's packing

#[test]
fn test_inventory_pages_come_from_the_tables() {
    assert_eq!(PAGES, (PLAN_COUNT + PER_PAGE - 1) / PER_PAGE);
    assert_eq!(locate(0), None);
    assert_eq!(locate(PLAN_COUNT + 1), None);
    assert_eq!(locate(1), Some((0, 0)));
    assert_eq!(
        locate(PLAN_COUNT), Some(((PLAN_COUNT - 1) / PER_PAGE, (PLAN_COUNT - 1) % PER_PAGE)),
    );
    let (_, field) = locate(PLAN_COUNT).unwrap();
    assert_eq!(count_at(add(0, copies(7, field)), field), 7);
}

#[test]
fn test_inventory_fields_sit_in_two_halves() {
    // Field f at bit 12 x (f % 10) + 128 x (f / 10)
    let word: u256 = copies(1, 9).into();
    assert_eq!(word, u256 { low: 0x1000000000000000000000000000, high: 0 });
    let word: u256 = copies(5, 10).into();
    assert_eq!(word, u256 { low: 0, high: 5 });
    let word: u256 = copies(4095, 19).into();
    assert_eq!(word, u256 { low: 0, high: 0xfff000000000000000000000000000 });
}

#[test]
fn test_inventory_add_cuts_each_counter_alone() {
    // Every field at 4,000 (the page's last, field 19, past the plans of today, too), then 100
    // more of each: each stops at 4,095, none spills on another, across the halves too
    let mut full: felt252 = 0;
    let mut hundred: felt252 = 0;
    let mut field: u8 = 0;
    while field != PER_PAGE {
        full += copies(4000, field);
        hundred += copies(100, field);
        field += 1;
    }
    let page = add(full, hundred);
    let mut field: u8 = 0;
    while field != PER_PAGE {
        assert_eq!(count_at(page, field), COUNT_MAX);
        field += 1;
    }
    // An add of more than 4,095 is cut before it is added
    assert_eq!(count_at(add(0, copies(60000, 4)), 4), COUNT_MAX);
    // Neighbours untouched, within a half and across the halves
    let page = add(add(0, copies(3, 3)), copies(4095, 4));
    assert_eq!(count_at(page, 3), 3);
    assert_eq!(count_at(page, 5), 0);
    let page = add(add(0, copies(4095, 9)), copies(4095, 9));
    assert_eq!(count_at(page, 9), COUNT_MAX);
    assert_eq!(count_at(page, 10), 0);
}

#[test]
fn test_inventory_has_all_field_by_field() {
    let (_, one) = locate(1).unwrap();
    let (_, two) = locate(2).unwrap();
    let (_, last) = locate(PLAN_COUNT).unwrap();
    let held = add(0, copies(3, one) + copies(1, two) + copies(4095, last));
    assert!(has_all(held, 0));
    assert!(has_all(held, held));
    assert!(has_all(held, copies(3, one) + copies(4095, last)));
    assert!(!has_all(held, copies(4, one)));
    assert!(!has_all(held, copies(2, two)));
    // A field short beside fields in excess is still short
    assert!(!has_all(held, copies(1, one) + copies(2, two)));
    // A plan not held at all, in either half
    let (_, three) = locate(3).unwrap();
    assert!(!has_all(held, copies(1, three)));
    assert!(!has_all(held, copies(1, 12)));
    // The top field of the high half
    let top = add(0, copies(2, 19));
    assert!(has_all(top, copies(2, 19)));
    assert!(!has_all(top, copies(3, 19)));
}

#[test]
fn test_inventory_plans_in_page() {
    // Plans 11, 5, 11 and a byte that is no plan (0); 11 is field 10, the high half's first
    let plans: u64 = 0x0b050b;
    let page = add(0, plans_in_page(plans, 4, 0));
    assert_eq!(count_at(page, locate(11).unwrap().1), 2);
    assert_eq!(count_at(page, locate(5).unwrap().1), 1);
    assert_eq!(plans_in_page(plans, 4, 1), 0);
}

// `Account`

fn deploy_account() -> ContractAddress {
    let class = declare("Account").unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into()]).unwrap();
    address
}

/// Writes `PLAYER`'s purse.
fn set_purse(account: ContractAddress, purse: Purse) {
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    store(account, slot, array![PursePacking::pack(purse)].span());
}

fn purse(account: ContractAddress) -> Purse {
    IAccountDispatcher { contract_address: account }.purse(PLAYER().into())
}

fn as_player(account: ContractAddress) -> IAccountEstateDispatcher {
    start_cheat_caller_address(account, PLAYER());
    IAccountEstateDispatcher { contract_address: account }
}

fn safe_as_player(account: ContractAddress) -> IAccountEstateSafeDispatcher {
    start_cheat_caller_address(account, PLAYER());
    IAccountEstateSafeDispatcher { contract_address: account }
}

fn estate(account: ContractAddress) -> paved::ports::estate::Estate {
    IEstateDispatcher { contract_address: account }.estate(PLAYER().into())
}

#[test]
fn test_found_credits_the_starter_layout_once() {
    let account = deploy_account();
    // A village not founded: level 0, no slot
    let before = estate(account);
    assert_eq!((before.level, before.slots, before.bought), (0, 0, 0));
    assert_eq!(before.inventory, array![0].span());
    let mut spy = spy_events();
    as_player(account).found();
    let starter = starter_index(PLAYER().into());
    spy
        .assert_emitted(
            @array![
                (
                    account,
                    Account::Event::HallEvent(
                        HallEvent::Founded(Founded { player_id: PLAYER().into(), starter }),
                    ),
                ),
            ],
        );
    // The Town Hall at 1, the 8 plans of the layout in the inventory
    let after = estate(account);
    assert_eq!((after.level, after.slots, after.bought), (1, 9, 1));
    let page = *after.inventory.at(0);
    let mut plans = starter_plans(starter);
    let mut total = 0;
    let mut plan: u8 = 1;
    while plan <= PLAN_COUNT {
        total += count_at(page, locate(plan).unwrap().1);
        plan += 1;
    }
    assert_eq!(total, STARTER_TILES.into());
    let mut left = STARTER_TILES;
    while left != 0 {
        let plan: u8 = (plans % 0x100).try_into().unwrap();
        assert!(count_at(page, locate(plan).unwrap().1) > 0);
        plans /= 0x100;
        left -= 1;
    }
    // Once only
    #[feature("safe_dispatcher")]
    let again = safe_as_player(account).found();
    assert_eq!(*again.unwrap_err().at(0), 'Estate: founded');
}

#[test]
fn test_found_adds_to_tiles_held_before() {
    let account = deploy_account();
    let starter = starter_index(PLAYER().into());
    let first: u8 = (starter_plans(starter) % 0x100).try_into().unwrap();
    let (_, field) = locate(first).unwrap();
    let slot = map_entry_address(selector!("stock"), array![PLAYER().into(), 0].span());
    store(account, slot, array![add(0, copies(4094, field))].span());
    as_player(account).found();
    // Cut at 4,095, never wrapped
    assert_eq!(count_at(*estate(account).inventory.at(0), field), COUNT_MAX);
}

#[test]
fn test_upgrade_town_hall_refusals_in_order() {
    let account = deploy_account();
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).upgrade_town_hall(40);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: not founded');
    // Level 1, player level 1 (0 XP), 1,000 cobbles: level too low before the price
    set_purse(account, Purse { cobbles: 1000, xp: 0, estate: hall_byte(1, 0), shop: 0 });
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).upgrade_town_hall(41);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: level too low');
    // Player level 2 (100 XP): the price
    set_purse(account, Purse { cobbles: 39, xp: 100, estate: hall_byte(1, 0), shop: 0 });
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).upgrade_town_hall(41);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: price changed');
    // The balance
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).upgrade_town_hall(40);
    assert_eq!(*refused.unwrap_err().at(0), 'Setup: not enough cobbles');
    // The last level
    set_purse(account, Purse { cobbles: 5000, xp: 19000, estate: hall_byte(10, 0), shop: 0 });
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).upgrade_town_hall(0);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: max level');
}

#[test]
fn test_upgrade_town_hall_spends_and_raises() {
    let account = deploy_account();
    set_purse(account, Purse { cobbles: 100, xp: 100, estate: hall_byte(1, 4), shop: 0 });
    let mut spy = spy_events();
    as_player(account).upgrade_town_hall(40);
    let player_id: felt252 = PLAYER().into();
    spy
        .assert_emitted(
            @array![
                (
                    account,
                    Account::Event::PurseEvent(
                        PurseEvent::CobblesSpent(
                            CobblesSpent {
                                player_id,
                                spender: account,
                                reason: 'TOWN_HALL',
                                cobbles: 40,
                                balance: 60,
                            },
                        ),
                    ),
                ),
                (
                    account,
                    Account::Event::HallEvent(
                        HallEvent::TownHallUpgraded(
                            TownHallUpgraded { player_id, level: 2, slots: 11 },
                        ),
                    ),
                ),
            ],
        );
    // One slot: the cobbles, the level, the XP and the slots bought together
    assert_eq!(purse(account), Purse { cobbles: 60, xp: 100, estate: hall_byte(2, 4), shop: 0 });
    assert_eq!(estate(account).slots, 11);
}

#[test]
fn test_upgrade_town_hall_to_the_last_level() {
    let account = deploy_account();
    set_purse(account, Purse { cobbles: 4720, xp: 19000, estate: hall_byte(1, 0), shop: 0 });
    let hall = as_player(account);
    let mut level: u8 = 1;
    while level != TOWN_HALL_LEVELS {
        hall.upgrade_town_hall(town_hall_price(level));
        level += 1;
    }
    // 40 + 80 + 150 + 250 + 400 + 600 + 800 + 1,000 + 1,200 = 4,520
    assert_eq!(
        purse(account), Purse { cobbles: 200, xp: 19000, estate: hall_byte(10, 0), shop: 0 },
    );
    assert_eq!(estate(account).slots, 27);
}

#[test]
fn test_buy_layout_slot_refusals_in_order() {
    let account = deploy_account();
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).buy_layout_slot(1, 100);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: not founded');
    set_purse(account, Purse { cobbles: 99, xp: 0, estate: hall_byte(1, 0), shop: 0 });
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).buy_layout_slot(3, 100);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: not a slot');
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).buy_layout_slot(0, 0);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: slot open');
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).buy_layout_slot(1, 250);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: price changed');
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).buy_layout_slot(1, 100);
    assert_eq!(*refused.unwrap_err().at(0), 'Setup: not enough cobbles');
    set_purse(account, Purse { cobbles: 999, xp: 0, estate: hall_byte(1, 2), shop: 0 });
    #[feature("safe_dispatcher")]
    let refused = safe_as_player(account).buy_layout_slot(1, 100);
    assert_eq!(*refused.unwrap_err().at(0), 'Estate: slot open');
}

#[test]
fn test_buy_layout_slots_in_any_order() {
    let account = deploy_account();
    set_purse(account, Purse { cobbles: 400, xp: 7, estate: hall_byte(3, 0), shop: 0 });
    let mut spy = spy_events();
    let hall = as_player(account);
    hall.buy_layout_slot(2, 250);
    let player_id: felt252 = PLAYER().into();
    spy
        .assert_emitted(
            @array![
                (
                    account,
                    Account::Event::PurseEvent(
                        PurseEvent::CobblesSpent(
                            CobblesSpent {
                                player_id,
                                spender: account,
                                reason: 'LAYOUT_SLOT',
                                cobbles: 250,
                                balance: 150,
                            },
                        ),
                    ),
                ),
                (
                    account,
                    Account::Event::HallEvent(
                        HallEvent::LayoutSlotBought(LayoutSlotBought { player_id, slot: 2 }),
                    ),
                ),
            ],
        );
    assert_eq!(estate(account).bought, 1 | slot_bit(2));
    hall.buy_layout_slot(1, 100);
    assert_eq!(purse(account), Purse { cobbles: 50, xp: 7, estate: hall_byte(3, 6), shop: 0 });
    assert_eq!(estate(account).bought, 7);
}

#[test]
fn test_purse_slot_layout() {
    // `estate` [128, 136): the cobbles and the XP keep their bits
    let purse = Purse {
        cobbles: 0xffffffffffffffff, xp: 0xffffffff, estate: hall_byte(10, 6), shop: 0,
    };
    let word: u256 = PursePacking::pack(purse).into();
    assert_eq!(word, u256 { low: 0xffffffffffffffffffffffff, high: 10 + 6 * 0x10 });
    assert_eq!(PursePacking::unpack(word.try_into().unwrap()), purse);
}

// `StockComponent`, on its test host

use paved::mocks::stock_host::{
    IStockProbeDispatcher, IStockProbeDispatcherTrait, IStockProbeSafeDispatcher,
    IStockProbeSafeDispatcherTrait,
};

fn stock() -> IStockProbeDispatcher {
    let class = declare("StockHost").unwrap().contract_class();
    let (address, _) = class.deploy(@array![]).unwrap();
    IStockProbeDispatcher { contract_address: address }
}

#[test]
fn test_stock_add_and_has_all() {
    let stock = stock();
    let player: felt252 = PLAYER().into();
    assert_eq!(stock.add(player, 3, 2), 2);
    assert_eq!(stock.add(player, 3, 5000), COUNT_MAX);
    assert_eq!(stock.add(player, PLAN_COUNT, 1), 1);
    // Plans 3 and 19 held; another player holds nothing
    let (_, three) = locate(3).unwrap();
    let (_, last) = locate(PLAN_COUNT).unwrap();
    let asked = copies(4095, three) + copies(1, last);
    assert!(stock.has_all(player, array![asked].span()));
    assert!(!stock.has_all('other', array![asked].span()));
    let more = copies(2, last);
    assert!(!stock.has_all(player, array![more].span()));
    // No page asks nothing; a page past the plans asks plans that do not exist
    assert!(stock.has_all(player, array![].span()));
    assert!(stock.has_all(player, array![asked, 0].span()));
    assert!(!stock.has_all(player, array![asked, 1].span()));
    // The founding's add: one copy of each byte
    stock.add_plans(player, 0x0303, 2);
    assert_eq!(count_at(*stock.inventory(player).at(0), three), COUNT_MAX);
    assert_eq!(stock.inventory(player).len(), PAGES.into());
}

#[test]
#[feature("safe_dispatcher")]
fn test_stock_add_refuses_a_code_that_is_not_a_plan() {
    let stock = IStockProbeSafeDispatcher { contract_address: stock().contract_address };
    assert_eq!(*stock.add(1, 0, 1).unwrap_err().at(0), 'Estate: invalid plan');
    assert_eq!(*stock.add(1, PLAN_COUNT + 1, 1).unwrap_err().at(0), 'Estate: invalid plan');
}
