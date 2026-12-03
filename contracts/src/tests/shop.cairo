//! The daily tile shop (#1188, B4, `docs/architecture/village-rewards.md`, section 11): the rules
//! against game-core's `rules/shop.ts` (`contracts/fixtures/shop.json`, read by both sides: the
//! prices, the rarities and the offers of a list of days), the shop's field of the purse, and
//! `Account`'s `buy_tile`. `Account` is deployed alone, with no wiring: a purchase that called
//! another contract would fail here.

use paved::components::purse::PurseComponent::{CobblesSpent, Event as PurseEvent};
use paved::components::shop::ShopComponent::{Event as ShopEvent, TileBought};
use paved::estate::inventory::{count_at, locate};
use paved::estate::rules::hall_byte;
use paved::ports::estate::{IEstateDispatcher, IEstateDispatcherTrait};
use paved::shop::rules::{
    DAY, PRICE_COMMON, PRICE_MYTHIC, PRICE_UNCOMMON, SHOP_OFFERS, bought_on, day_offers, offer_at,
    offers, price, rarity, shop_field, stored_offers,
};
use paved::systems::account::{
    Account, IAccountDispatcher, IAccountDispatcherTrait, IAccountShopDispatcher,
    IAccountShopDispatcherTrait, IAccountShopSafeDispatcher, IAccountShopSafeDispatcherTrait, Purse,
    PursePacking,
};
use paved::tests::setup::setup::{OWNER, PLAYER};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, map_entry_address,
    spy_events, start_cheat_block_timestamp_global, start_cheat_caller_address, store,
};
use starknet::ContractAddress;

// Fixture: `contracts/fixtures/shop.json`, its keys in alphabetical order (`read_json`), an array
// of arrays flattened (no inner length)

#[derive(Drop, Serde)]
struct ShopFixture {
    /// `[day, plan 0, plan 1, plan 2, price 0, price 1, price 2]` per day.
    offers: Array<u32>,
    offers_per_day: u8,
    /// Common, uncommon, mythic.
    prices: Array<u32>,
    /// The rarity of plans 1 to 19: 1 common, 2 uncommon, 3 mythic.
    rarities: Array<u8>,
    version: u8,
}

fn fixture() -> ShopFixture {
    FileParser::<ShopFixture>::parse_json(@FileTrait::new("fixtures/shop.json")).unwrap()
}

// Parity with game-core

#[test]
fn test_shop_prices_and_rarities_match_game_core() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    assert_eq!(fixture.offers_per_day, SHOP_OFFERS);
    assert_eq!(fixture.prices, array![PRICE_COMMON, PRICE_UNCOMMON, PRICE_MYTHIC]);
    assert_eq!(fixture.rarities.len(), 19);
    let mut plan: u8 = 1;
    while plan <= 19 {
        let expected = *fixture.rarities.at((plan - 1).into());
        assert_eq!(rarity(plan), expected, "plan {}", plan);
        assert_eq!(price(plan), *fixture.prices.at((expected - 1).into()), "plan {}", plan);
        plan += 1;
    }
    assert_eq!((rarity(0), price(0), rarity(20), price(20)), (0, 0, 0, 0));
}

#[test]
fn test_shop_offers_match_game_core_for_each_day() {
    let rows = fixture().offers.span();
    assert_eq!(rows.len() % 7, 0);
    let mut mythic = 0;
    let mut i = 0;
    while i != rows.len() {
        let day = *rows.at(i);
        let drawn = offers(day);
        let mut slot: u8 = 0;
        while slot != SHOP_OFFERS {
            let plan = offer_at(drawn, slot);
            let at: u32 = slot.into();
            assert_eq!(plan.into(), *rows.at(i + 1 + at), "day {} slot {}", day, slot);
            assert_eq!(price(plan), *rows.at(i + 4 + at), "day {} slot {}", day, slot);
            if price(plan) == PRICE_MYTHIC {
                mythic += 1;
            }
            slot += 1;
        }
        // Three distinct plans
        let (a, b, c) = (offer_at(drawn, 0), offer_at(drawn, 1), offer_at(drawn, 2));
        assert(a != b && b != c && a != c, 'Shop: distinct offers');
        assert_eq!(offer_at(drawn, 3), 0);
        i += 7;
    }
    // The fixture holds mythic offers
    assert(mythic != 0, 'Shop: fixture has a mythic');
}

#[test]
fn test_shop_field_of_the_purse() {
    // The day's bitmap, read on its day only
    let field = shop_field(20_450, 0, 1);
    assert_eq!(field, 20_450 * 8 + 2);
    assert_eq!(bought_on(field, 20_450), 2);
    assert_eq!(bought_on(field, 20_451), 0);
    assert_eq!(bought_on(shop_field(20_450, 2, 2), 20_450), 6);
    // A new day starts from an empty bitmap
    assert_eq!(shop_field(20_451, bought_on(field, 20_451), 0), 20_451 * 8 + 1);
    // Day 0 bought nothing in a fresh purse
    assert_eq!(bought_on(0, 0), 0);
    // `shop` [96, 128): the cobbles, the XP and the Town Hall keep their bits
    let purse = Purse {
        cobbles: 0xffffffffffffffff,
        xp: 0xffffffff,
        estate: hall_byte(10, 6),
        shop: shop_field(0x1fffffff, 3, 2),
    };
    let word: u256 = PursePacking::pack(purse).into();
    assert_eq!(
        word,
        u256 {
            low: 0xffffffffffffffffffffffff + 0xffffffff * 0x1000000000000000000000000,
            high: 10 + 6 * 0x10,
        },
    );
    assert_eq!(PursePacking::unpack(word.try_into().unwrap()), purse);
}

#[test]
fn test_shop_stored_offers() {
    let drawn = offers(20_450);
    let stored = day_offers(20_450, drawn);
    assert_eq!(stored_offers(stored, 20_450), Option::Some(drawn));
    // Another day's copy, or none, is not today's
    assert_eq!(stored_offers(stored, 20_451), Option::None);
    assert_eq!(stored_offers(0, 0), Option::None);
    // Day 0's own copy is read
    assert_eq!(stored_offers(day_offers(0, offers(0)), 0), Option::Some(offers(0)));
    assert_eq!(stored_offers(day_offers(0x1fffffff, drawn), 0x1fffffff), Option::Some(drawn));
}

// `Account`

/// The shop's stored copy of the offers in `account`.
fn stored(account: ContractAddress) -> u64 {
    let raw = snforge_std::load(account, selector!("day_offers"), 1);
    (*raw.at(0)).try_into().unwrap()
}

/// A day of the fixture: a mythic offer in slot 1, uncommon ones in slots 0 and 2.
const TODAY: u32 = 20_406;
const TIME: u64 = 20_406 * DAY + 3_600;

fn deploy_account(cobbles: u64) -> ContractAddress {
    let class = declare("Account").unwrap().contract_class();
    let (account, _) = class.deploy(@array![OWNER().into()]).unwrap();
    set_purse(account, Purse { cobbles, xp: 120, estate: hall_byte(2, 2), shop: 0 });
    start_cheat_block_timestamp_global(TIME);
    account
}

/// Writes `PLAYER`'s purse.
fn set_purse(account: ContractAddress, purse: Purse) {
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    store(account, slot, array![PursePacking::pack(purse)].span());
}

fn purse(account: ContractAddress) -> Purse {
    IAccountDispatcher { contract_address: account }.purse(PLAYER().into())
}

fn as_player(account: ContractAddress) -> IAccountShopDispatcher {
    start_cheat_caller_address(account, PLAYER());
    IAccountShopDispatcher { contract_address: account }
}

fn safe_as_player(account: ContractAddress) -> IAccountShopSafeDispatcher {
    start_cheat_caller_address(account, PLAYER());
    IAccountShopSafeDispatcher { contract_address: account }
}

/// `PLAYER`'s copies of `plan`.
fn held(account: ContractAddress, plan: u8) -> u16 {
    let inventory = IEstateDispatcher { contract_address: account }
        .estate(PLAYER().into())
        .inventory;
    let (page, field) = locate(plan).unwrap();
    count_at(*inventory.at(page.into()), field)
}

#[test]
fn test_shop_offers_view() {
    let account = deploy_account(0);
    let shop = IAccountShopDispatcher { contract_address: account };
    assert_eq!(shop.shop_offers(TODAY), offers(TODAY));
    assert_eq!(shop.shop_offers(0), offers(0));
}

#[test]
fn test_buy_tile_spends_and_adds_the_tile() {
    let account = deploy_account(100);
    let drawn = offers(TODAY);
    let plan = offer_at(drawn, 1);
    let cost = price(plan);
    let mut spy = spy_events();
    as_player(account).buy_tile(TODAY, 1, cost);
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
                                reason: 'SHOP_TILE',
                                cobbles: cost,
                                balance: 100 - cost.into(),
                            },
                        ),
                    ),
                ),
                (
                    account,
                    Account::Event::ShopEvent(
                        ShopEvent::TileBought(
                            TileBought { player_id, day: TODAY, slot: 1, plan, price: cost },
                        ),
                    ),
                ),
            ],
        );
    // One slot: the cobbles and the day's purchases together, the XP and the Town Hall kept
    assert_eq!(
        purse(account),
        Purse { cobbles: 100 - cost.into(), xp: 120, estate: hall_byte(2, 2), shop: TODAY * 8 + 2 },
    );
    assert_eq!(held(account, plan), 1);
    // The day's first purchase stored the day's offers
    assert_eq!(stored(account), day_offers(TODAY, drawn));
}

#[test]
fn test_buy_tile_reads_only_today_s_stored_offers() {
    let account = deploy_account(1000);
    // A stale copy, of yesterday, with other plans in it: the day's own are drawn and stored
    let stale = day_offers(TODAY - 1, 0x010203);
    snforge_std::store(account, selector!("day_offers"), array![stale.into()].span());
    let drawn = offers(TODAY);
    let plan = offer_at(drawn, 0);
    as_player(account).buy_tile(TODAY, 0, price(plan));
    assert_eq!(held(account, plan), 1);
    assert_eq!(stored(account), day_offers(TODAY, drawn));
    // Today's copy is what the next purchase reads
    let forged = day_offers(TODAY, 0x131313);
    snforge_std::store(account, selector!("day_offers"), array![forged.into()].span());
    as_player(account).buy_tile(TODAY, 1, price(19));
    assert_eq!(held(account, 19), 1);
}

#[test]
fn test_buy_tile_each_offer_once_a_day() {
    let account = deploy_account(1000);
    let drawn = offers(TODAY);
    let shop = as_player(account);
    let mut spent: u64 = 0;
    let mut slot: u8 = 0;
    while slot != SHOP_OFFERS {
        let plan = offer_at(drawn, slot);
        shop.buy_tile(TODAY, slot, price(plan));
        spent += price(plan).into();
        assert_eq!(held(account, plan), 1);
        slot += 1;
    }
    assert_eq!(purse(account).cobbles, 1000 - spent);
    assert_eq!(purse(account).shop, TODAY * 8 + 7);
    // Every offer bought: each refused for the rest of the day
    let safe = safe_as_player(account);
    let mut slot: u8 = 0;
    while slot != SHOP_OFFERS {
        #[feature("safe_dispatcher")]
        let refused = safe.buy_tile(TODAY, slot, price(offer_at(drawn, slot)));
        assert_eq!(*refused.unwrap_err().at(0), 'Shop: bought');
        slot += 1;
    }
    // The next day's offers are open again, the same plan bought twice in all if it shows again
    start_cheat_block_timestamp_global(TIME + DAY);
    let next = offers(TODAY + 1);
    let plan = offer_at(next, 0);
    let before = held(account, plan);
    shop.buy_tile(TODAY + 1, 0, price(plan));
    assert_eq!(held(account, plan), before + 1);
    assert_eq!(purse(account).shop, (TODAY + 1) * 8 + 1);
}

#[test]
fn test_buy_tile_needs_no_village() {
    let account = deploy_account(0);
    set_purse(account, Purse { cobbles: 50, xp: 0, estate: 0, shop: 0 });
    let plan = offer_at(offers(TODAY), 0);
    as_player(account).buy_tile(TODAY, 0, price(plan));
    assert_eq!(held(account, plan), 1);
    assert_eq!(purse(account).estate, 0);
}

#[test]
fn test_buy_tile_refusals_in_order() {
    let drawn = offers(TODAY);
    let cost = price(offer_at(drawn, 2));
    let account = deploy_account(cost.into() - 1);
    let shop = safe_as_player(account);
    // Another day than today's, before every other check
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY + 1, 3, 0);
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: closed');
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY - 1, 0, price(offer_at(offers(TODAY - 1), 0)));
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: closed');
    // Not a slot, before the price
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY, 3, 0);
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: not a slot');
    // A price that differs, before the purse
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY, 2, cost + 1);
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: price changed');
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY, 2, 0);
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: price changed');
    // A purse too small
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY, 2, cost);
    assert_eq!(*refused.unwrap_err().at(0), 'Setup: not enough cobbles');
    // Bought already, before the purse and after the price
    set_purse(
        account,
        Purse {
            cobbles: cost.into() - 1,
            xp: 120,
            estate: hall_byte(2, 2),
            shop: shop_field(TODAY, 0, 2),
        },
    );
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY, 2, cost + 1);
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: price changed');
    #[feature("safe_dispatcher")]
    let refused = shop.buy_tile(TODAY, 2, cost);
    assert_eq!(*refused.unwrap_err().at(0), 'Shop: bought');
    // Nothing moved, the day's offers not stored either
    assert_eq!(purse(account).cobbles, cost.into() - 1);
    assert_eq!(held(account, offer_at(drawn, 2)), 0);
    assert_eq!(stored(account), 0);
}
