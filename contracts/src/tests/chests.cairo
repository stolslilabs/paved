//! The chests (#1187, B3, `docs/architecture/village-rewards.md`): the rules against game-core's
//! `rules/chests.ts` (`contracts/fixtures/chests.json`, read by both sides: the rank, the daily
//! cap, the draws from a given random word and the Cobbles' roll at each league), the slot's
//! packing and its queue, and `Account`'s grant, opening and claim. `Account` is deployed alone
//! with the VRF mock and no other wiring: an opening or a claim that called another contract would
//! fail here.
//!
//! The VRF component refuses a second draw in one transaction by its hash, so each opening runs in
//! a transaction of its own (`start_cheat_transaction_hash_global`).

use core::poseidon::poseidon_hash_span;
use paved::chests::packing::{Chests, ChestsPacking, ChestsTrait, entry, entry_fields};
use paved::chests::rules::{
    CHEST_COBBLES, CHEST_KIND, DAY, MAX_PENDING, ORIGIN_PVP, ORIGIN_STORY, PVP_CHESTS_PER_DAY,
    TOP_LEAGUE, choices, cobble_bps, cobble_chance_bps, copies, draw, league_boost_bps, plan_at,
    pvp_granted, pvp_rank, story_rank,
};
use paved::components::chest::ChestComponent::{
    ChestClaimed, ChestDropped, ChestGranted, ChestOpened, DROPPED_DAILY_CAP, DROPPED_QUEUE_FULL,
    Event as ChestEvent,
};
use paved::components::drawable::{IDrawableDispatcher, IDrawableDispatcherTrait};
use paved::estate::inventory::{count_at, locate};
use paved::level::curve::{XP_ATTACK, XP_STORY};
use paved::mocks::vrf::MockVrfProvider::MOCK_TAG;
use paved::ports::estate::{IEstateDispatcher, IEstateDispatcherTrait};
use paved::ports::spoils::{
    ISpoilsDispatcher, ISpoilsDispatcherTrait, ISpoilsSafeDispatcher, ISpoilsSafeDispatcherTrait,
    Spoils, SpoilsTrait,
};
use paved::systems::account::{
    Account, IAccountChestsDispatcher, IAccountChestsDispatcherTrait, IAccountChestsSafeDispatcher,
    IAccountChestsSafeDispatcherTrait, IAccountDispatcher, IAccountDispatcherTrait,
};
use paved::tests::setup::setup::{ANYONE, OWNER, PLAYER};
use paved::vrf::draw_salt;
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, spy_events,
    start_cheat_block_timestamp_global, start_cheat_caller_address,
    start_cheat_transaction_hash_global, stop_cheat_caller_address,
};
use starknet::ContractAddress;

fn REPORTER() -> ContractAddress {
    'REPORTER'.try_into().unwrap()
}

/// A time well into a chain day.
const START: u64 = 1_000 * DAY + 3_600;

// Fixture: `contracts/fixtures/chests.json`, its keys in alphabetical order (`read_json`), an array
// of arrays flattened (no inner length)

#[derive(Drop, Serde)]
struct ChestsFixture {
    /// The boost by league, 0 to 25.
    boost: Array<u32>,
    /// `[today, granted]` per case.
    cap: Array<u8>,
    /// The chance by rank (1 to 3), then by league (0 to 25).
    chance: Array<u32>,
    choices: Array<u8>,
    cobble_bps: Array<u32>,
    cobbles: u32,
    copies: Array<u8>,
    /// `[seed, rank, league, plan 1, plan 2, plan 3, cobbles]` per draw; the random word is
    /// Poseidon(seed).
    draws: Array<felt252>,
    per_day: u8,
    /// `[stars, rank]` per case.
    pvp: Array<u8>,
    /// `[level, levels, best, stars, rank]` per case.
    story: Array<u8>,
    top_league: u8,
    version: u8,
}

fn fixture() -> ChestsFixture {
    FileParser::<ChestsFixture>::parse_json(@FileTrait::new("fixtures/chests.json")).unwrap()
}

fn narrow(value: felt252) -> u8 {
    value.try_into().unwrap()
}

// Parity with game-core

#[test]
fn test_chest_tables_match_game_core() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    assert_eq!(fixture.per_day, PVP_CHESTS_PER_DAY);
    assert_eq!(fixture.cobbles, CHEST_COBBLES);
    assert_eq!(fixture.top_league, TOP_LEAGUE);
    let mut rank: u8 = 1;
    while rank <= 3 {
        let index: u32 = (rank - 1).into();
        assert_eq!(choices(rank), *fixture.choices.at(index));
        assert_eq!(cobble_bps(rank), *fixture.cobble_bps.at(index));
        rank += 1;
    }
    assert_eq!(fixture.copies.len(), 19);
    let mut plan: u8 = 1;
    let mut cards: u8 = 0;
    while plan <= 19 {
        assert_eq!(copies(plan), *fixture.copies.at((plan - 1).into()));
        cards += copies(plan);
        plan += 1;
    }
    assert_eq!(cards, 72);
    assert_eq!(copies(0), 0);
    assert_eq!(copies(20), 0);
}

#[test]
fn test_chest_cobble_chance_matches_game_core_at_each_league() {
    let fixture = fixture();
    let leagues = fixture.boost.len();
    assert_eq!(fixture.chance.len(), 3 * leagues);
    let mut league: u32 = 0;
    while league != leagues {
        let at: u8 = league.try_into().unwrap();
        assert_eq!(league_boost_bps(at), *fixture.boost.at(league), "league {}", league);
        let mut rank: u8 = 1;
        while rank <= 3 {
            let expected = *fixture.chance.at((rank - 1).into() * leagues + league);
            assert_eq!(cobble_chance_bps(rank, at), expected, "rank {} league {}", rank, league);
            rank += 1;
        }
        league += 1;
    }
    // A league past the table boosts as the top one
    assert_eq!(league_boost_bps(255), league_boost_bps(TOP_LEAGUE));
}

#[test]
fn test_chest_ranks_and_cap_match_game_core() {
    let fixture = fixture();
    let pvp = fixture.pvp.span();
    let mut at = 0;
    while at != pvp.len() {
        assert_eq!(pvp_rank(*pvp.at(at)), *pvp.at(at + 1), "stars {}", *pvp.at(at));
        at += 2;
    }
    let story = fixture.story.span();
    at = 0;
    while at != story.len() {
        let case = story.slice(at, 5);
        assert_eq!(
            story_rank(*case.at(0), *case.at(1), *case.at(2), *case.at(3)),
            *case.at(4),
            "{:?}",
            case,
        );
        at += 5;
    }
    let cap = fixture.cap.span();
    at = 0;
    while at != cap.len() {
        assert_eq!(pvp_granted(*cap.at(at)), *cap.at(at + 1) == 1);
        at += 2;
    }
}

#[test]
fn test_chest_draws_match_game_core() {
    let draws = fixture().draws.span();
    assert_eq!(draws.len() % 7, 0);
    let mut dropped = 0;
    let mut at = 0;
    while at != draws.len() {
        let case = draws.slice(at, 7);
        let random = poseidon_hash_span(array![*case.at(0)].span());
        let rank = narrow(*case.at(1));
        let (plans, cobbles) = draw(rank, narrow(*case.at(2)), random);
        let mut choice: u8 = 0;
        while choice != 3 {
            assert_eq!(
                plan_at(plans, choice), narrow(*case.at(3 + choice.into())), "seed {}", *case.at(0),
            );
            choice += 1;
        }
        assert_eq!(cobbles.into(), *case.at(6), "seed {}", *case.at(0));
        if cobbles != 0 {
            dropped += 1;
        }
        at += 7;
    }
    // The fixture holds draws that drop Cobbles, and more that do not
    assert(dropped != 0 && dropped * 2 < draws.len() / 7, 'Chest: fixture drops');
}

#[test]
fn test_chest_draw_shows_distinct_plans() {
    let mut seed: felt252 = 1;
    while seed != 200 {
        let (plans, _) = draw(3, 0, poseidon_hash_span(array![seed, 'DISTINCT'].span()));
        let (a, b, c) = (plan_at(plans, 0), plan_at(plans, 1), plan_at(plans, 2));
        assert(a != b && a != c && b != c, 'Chest: plans not distinct');
        assert(a >= 1 && a <= 19 && b >= 1 && b <= 19 && c >= 1 && c <= 19, 'Chest: not a plan');
        seed += 1;
    }
    // A basic chest shows one plan
    let (plans, _) = draw(1, 0, 'ONE');
    assert(plan_at(plans, 0) != 0 && plan_at(plans, 1) == 0, 'Chest: one plan');
}

// The slot

#[test]
fn test_chests_pack_round_trip() {
    let full = Chests {
        pending: 0xffffffffffffffff,
        count: 0xff,
        day: 0xffffffff,
        today: 0xff,
        rank: 0xff,
        plans: 0xffffff,
        cobbles: 0xff,
        opened: 0xffffffff,
    };
    assert_eq!(ChestsPacking::unpack(ChestsPacking::pack(full)), full);
    let some = Chests {
        pending: 0x0102,
        count: 2,
        day: 20000,
        today: 3,
        rank: 2,
        plans: 0x0d0a,
        cobbles: 10,
        opened: 7,
    };
    assert_eq!(ChestsPacking::unpack(ChestsPacking::pack(some)), some);
    assert_eq!(ChestsPacking::pack(Default::default()), 0);
}

#[test]
fn test_chests_entry_and_queue() {
    assert_eq!(entry_fields(entry(3, 22, ORIGIN_STORY)), (3, 22, ORIGIN_STORY));
    assert_eq!(entry_fields(entry(1, 0, ORIGIN_PVP)), (1, 0, ORIGIN_PVP));
    let mut chests: Chests = Default::default();
    let mut i: u8 = 0;
    while i != MAX_PENDING {
        chests.push(entry(1 + i % 3, i, ORIGIN_PVP));
        i += 1;
    }
    assert_eq!(chests.count, MAX_PENDING);
    // The middle one leaves, the later ones move down
    assert_eq!(entry_fields(chests.take(3)), (1, 3, ORIGIN_PVP));
    assert_eq!(chests.count, 7);
    assert_eq!(entry_fields(chests.at(2)), (3, 2, ORIGIN_PVP));
    assert_eq!(entry_fields(chests.at(3)), (2, 4, ORIGIN_PVP));
    assert_eq!(entry_fields(chests.at(6)), (2, 7, ORIGIN_PVP));
    // The last, then the first
    assert_eq!(entry_fields(chests.take(6)), (2, 7, ORIGIN_PVP));
    assert_eq!(entry_fields(chests.take(0)), (1, 0, ORIGIN_PVP));
    assert_eq!(chests.count, 5);
    assert_eq!(entry_fields(chests.at(0)), (2, 1, ORIGIN_PVP));
    assert_eq!(chests.pending / 0x10000000000, 0);
    // A queue of 8 empties from its last place
    let mut full: Chests = Default::default();
    i = 0;
    while i != MAX_PENDING {
        full.push(entry(3, 9, ORIGIN_STORY));
        i += 1;
    }
    assert_eq!(entry_fields(full.take(7)), (3, 9, ORIGIN_STORY));
    assert_eq!(full.count, 7);
    assert_eq!(full.at(6), entry(3, 9, ORIGIN_STORY));
    // The day's count reads 0 on another day
    let day = Chests { day: 5, today: 3, ..Default::default() };
    assert_eq!(day.today_at(5), 3);
    assert_eq!(day.today_at(6), 0);
}

// `Account`

#[derive(Copy, Drop)]
struct World {
    account: ContractAddress,
    provider: ContractAddress,
}

/// `Account` alone, `REPORTER` allowed to grant, the VRF mock its provider, at `START`.
fn world() -> World {
    start_cheat_block_timestamp_global(START);
    let class = declare("Account").unwrap().contract_class();
    let (account, _) = class.deploy(@array![OWNER().into()]).unwrap();
    let class = declare("MockVrfProvider").unwrap().contract_class();
    let (provider, _) = class.deploy(@array![]).unwrap();
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(REPORTER(), true);
    IAccountChestsDispatcher { contract_address: account }.set_vrf_provider(provider);
    stop_cheat_caller_address(account);
    World { account, provider }
}

fn chests_of(world: World) -> Chests {
    IAccountChestsDispatcher { contract_address: world.account }.chests(PLAYER().into())
}

fn cobbles_of(world: World) -> u64 {
    IAccountDispatcher { contract_address: world.account }.purse(PLAYER().into()).cobbles
}

/// A game over's spoils of `PLAYER` with a chest of `rank` from `source` at `league`.
fn grant(world: World, source: u8, rank: u8, league: u8) {
    start_cheat_caller_address(world.account, REPORTER());
    let spoils = Spoils { xp: 0, chest: rank, source, league, cobbles: 0 };
    ISpoilsDispatcher { contract_address: world.account }.grant(PLAYER().into(), spoils.pack());
    stop_cheat_caller_address(world.account);
}

/// Opens `PLAYER`'s pending chest `index` in the transaction `tx`.
fn open(world: World, index: u8, tx: felt252) {
    start_cheat_transaction_hash_global(tx);
    start_cheat_caller_address(world.account, PLAYER());
    IAccountChestsDispatcher { contract_address: world.account }.open_chest(index);
    stop_cheat_caller_address(world.account);
}

fn claim(world: World, choice: u8) {
    start_cheat_caller_address(world.account, PLAYER());
    IAccountChestsDispatcher { contract_address: world.account }.claim_chest(choice);
    stop_cheat_caller_address(world.account);
}

/// What the mock's first consume of a transaction gives `consumer` for `salt`.
fn mock_random(salt: felt252, consumer: ContractAddress) -> felt252 {
    let chain_id = starknet::get_tx_info().unbox().chain_id;
    let seed = poseidon_hash_span(array![salt, consumer.into(), chain_id].span());
    let random = poseidon_hash_span(array![seed, MOCK_TAG].span());
    poseidon_hash_span(array![random, 0].span())
}

/// The copies of `plan` in `PLAYER`'s inventory.
fn held(world: World, plan: u8) -> u16 {
    let (page, field) = locate(plan).unwrap();
    let pages = IEstateDispatcher { contract_address: world.account }
        .estate(PLAYER().into())
        .inventory;
    count_at(*pages.at(page.into()), field)
}

fn error_of<T, +Drop<T>>(result: Result<T, Array<felt252>>) -> felt252 {
    match result {
        Result::Ok(_) => panic!("the call succeeded"),
        Result::Err(error) => *error.at(0),
    }
}

#[test]
fn test_chest_grant_queues_with_the_xp() {
    let world = world();
    let mut spy = spy_events();
    // An attack's spoils: its XP and a rare chest at league 7, one call
    start_cheat_caller_address(world.account, REPORTER());
    let spoils = Spoils { xp: 10, chest: 2, source: XP_ATTACK, league: 7, cobbles: 0 };
    ISpoilsDispatcher { contract_address: world.account }.grant(PLAYER().into(), spoils.pack());
    stop_cheat_caller_address(world.account);
    let chests = chests_of(world);
    assert_eq!(chests.count, 1);
    assert_eq!(entry_fields(chests.at(0)), (2, 7, ORIGIN_PVP));
    assert_eq!(chests.today, 1);
    assert_eq!(chests.day.into(), START / DAY);
    assert_eq!(
        IAccountDispatcher { contract_address: world.account }.purse(PLAYER().into()).xp, 10,
    );
    spy
        .assert_emitted(
            @array![
                (
                    world.account,
                    Account::Event::ChestEvent(
                        ChestEvent::ChestGranted(
                            ChestGranted {
                                player_id: PLAYER().into(),
                                rank: 2,
                                league: 7,
                                origin: ORIGIN_PVP,
                                index: 0,
                            },
                        ),
                    ),
                ),
            ],
        );
    // A Story chest; a league past the top is kept as the top
    grant(world, XP_STORY, 3, 30);
    let chests = chests_of(world);
    assert_eq!(chests.count, 2);
    assert_eq!(entry_fields(chests.at(1)), (3, TOP_LEAGUE, ORIGIN_STORY));
    assert_eq!(chests.today, 1);
    // No chest: the slot is not touched
    grant(world, XP_ATTACK, 0, 5);
    assert_eq!(chests_of(world), chests);
}

#[test]
#[feature("safe_dispatcher")]
fn test_chest_grant_by_an_account_not_allowed_is_refused() {
    let world = world();
    let safe = ISpoilsSafeDispatcher { contract_address: world.account };
    let spoils = Spoils { xp: 0, chest: 1, source: XP_ATTACK, league: 0, cobbles: 0 }.pack();
    for caller in array![PLAYER(), ANYONE(), OWNER()] {
        start_cheat_caller_address(world.account, caller);
        assert_eq!(error_of(safe.grant(PLAYER().into(), spoils)), 'Quest: not reporter');
    }
    // A rank past epic
    start_cheat_caller_address(world.account, REPORTER());
    let bad = Spoils { xp: 0, chest: 4, source: XP_ATTACK, league: 0, cobbles: 0 }.pack();
    assert_eq!(error_of(safe.grant(PLAYER().into(), bad)), 'Chest: invalid rank');
    stop_cheat_caller_address(world.account);
    assert_eq!(chests_of(world).count, 0);
}

#[test]
fn test_chest_fourth_pvp_chest_of_a_day_is_not_granted() {
    let world = world();
    grant(world, XP_ATTACK, 1, 0);
    grant(world, XP_ATTACK, 2, 0);
    grant(world, XP_ATTACK, 3, 0);
    let mut spy = spy_events();
    grant(world, XP_ATTACK, 3, 0);
    assert_eq!(chests_of(world).count, 3);
    assert_eq!(chests_of(world).today, 3);
    spy
        .assert_emitted(
            @array![
                (
                    world.account,
                    Account::Event::ChestEvent(
                        ChestEvent::ChestDropped(
                            ChestDropped {
                                player_id: PLAYER().into(),
                                rank: 3,
                                origin: ORIGIN_PVP,
                                reason: DROPPED_DAILY_CAP,
                            },
                        ),
                    ),
                ),
            ],
        );
    // A Story chest is outside the cap
    grant(world, XP_STORY, 1, 0);
    assert_eq!(chests_of(world).count, 4);
    // The next chain day, the cap starts again
    start_cheat_block_timestamp_global(START + DAY);
    assert_eq!(chests_of(world).today, 0);
    grant(world, XP_ATTACK, 1, 0);
    let chests = chests_of(world);
    assert_eq!((chests.count, chests.today), (5, 1));
    assert_eq!(chests.day.into(), START / DAY + 1);
}

#[test]
fn test_chest_grant_beyond_a_full_queue_is_dropped() {
    let world = world();
    let mut i: u8 = 0;
    while i != MAX_PENDING {
        grant(world, XP_STORY, 1, i);
        i += 1;
    }
    let before = chests_of(world);
    assert_eq!(before.count, MAX_PENDING);
    let mut spy = spy_events();
    grant(world, XP_STORY, 3, 0);
    grant(world, XP_ATTACK, 2, 0);
    // Neither queued; the PvP one is not counted in the day's cap
    assert_eq!(chests_of(world), before);
    spy
        .assert_emitted(
            @array![
                (
                    world.account,
                    Account::Event::ChestEvent(
                        ChestEvent::ChestDropped(
                            ChestDropped {
                                player_id: PLAYER().into(),
                                rank: 3,
                                origin: ORIGIN_STORY,
                                reason: DROPPED_QUEUE_FULL,
                            },
                        ),
                    ),
                ),
                (
                    world.account,
                    Account::Event::ChestEvent(
                        ChestEvent::ChestDropped(
                            ChestDropped {
                                player_id: PLAYER().into(),
                                rank: 2,
                                origin: ORIGIN_PVP,
                                reason: DROPPED_QUEUE_FULL,
                            },
                        ),
                    ),
                ),
            ],
        );
}

#[test]
fn test_chest_open_draws_from_the_vrf_and_claim_adds_the_plan() {
    let world = world();
    grant(world, XP_ATTACK, 1, 3);
    grant(world, XP_ATTACK, 3, 12);
    let mut spy = spy_events();
    // The epic one, the second of the queue
    open(world, 1, 'TX1');
    let random = mock_random(draw_salt(CHEST_KIND, PLAYER().into(), 0), world.account);
    let (plans, cobbles) = draw(3, 12, random);
    let chests = chests_of(world);
    assert_eq!((chests.rank, chests.plans, chests.cobbles.into()), (3, plans, cobbles));
    assert_eq!(chests.opened, 1);
    assert_eq!(chests.count, 1);
    assert_eq!(entry_fields(chests.at(0)), (1, 3, ORIGIN_PVP));
    assert_eq!(cobbles_of(world), cobbles.into());
    spy
        .assert_emitted(
            @array![
                (
                    world.account,
                    Account::Event::ChestEvent(
                        ChestEvent::ChestOpened(
                            ChestOpened {
                                player_id: PLAYER().into(),
                                index: 1,
                                rank: 3,
                                origin: ORIGIN_PVP,
                                plans,
                                cobbles: cobbles.try_into().unwrap(),
                            },
                        ),
                    ),
                ),
            ],
        );
    // The third plan shown, into the inventory
    let plan = plan_at(plans, 2);
    claim(world, 2);
    assert_eq!(held(world, plan), 1);
    let chests = chests_of(world);
    assert_eq!((chests.rank, chests.plans, chests.cobbles), (0, 0, 0));
    spy
        .assert_emitted(
            @array![
                (
                    world.account,
                    Account::Event::ChestEvent(
                        ChestEvent::ChestClaimed(
                            ChestClaimed { player_id: PLAYER().into(), plan, copies: 1 },
                        ),
                    ),
                ),
            ],
        );
    // The basic one: its draw keyed by the second opening
    open(world, 0, 'TX2');
    let random = mock_random(draw_salt(CHEST_KIND, PLAYER().into(), 1), world.account);
    let (plans, _) = draw(1, 3, random);
    assert_eq!(chests_of(world).plans, plans);
    assert_eq!(chests_of(world).count, 0);
    let plan = plan_at(plans, 0);
    let before = held(world, plan);
    claim(world, 0);
    assert_eq!(held(world, plan), before + 1);
}

#[test]
fn test_chest_cobbles_are_credited_at_the_opening() {
    // Epic chests at the top league (20 %): open until the Cobbles drop; each opening credits what
    // its draw says
    let world = world();
    let mut opened: u32 = 0;
    let mut dropped = 0;
    while dropped == 0 {
        grant(world, XP_STORY, 3, TOP_LEAGUE);
        let before = cobbles_of(world);
        open(world, 0, 'TX' + opened.into());
        let random = mock_random(draw_salt(CHEST_KIND, PLAYER().into(), opened), world.account);
        let (_, cobbles) = draw(3, TOP_LEAGUE, random);
        assert_eq!(cobbles_of(world), before + cobbles.into());
        assert_eq!(chests_of(world).cobbles.into(), cobbles);
        if cobbles != 0 {
            dropped += 1;
        }
        claim(world, 0);
        opened += 1;
        assert(opened < 60, 'Chest: no drop in 60');
    }
}

#[test]
#[feature("safe_dispatcher")]
fn test_chest_cannot_be_opened_or_claimed_twice() {
    let world = world();
    let safe = IAccountChestsSafeDispatcher { contract_address: world.account };
    // Nothing to open, nothing to claim
    start_cheat_caller_address(world.account, PLAYER());
    assert_eq!(error_of(safe.open_chest(0)), 'Chest: no chest');
    assert_eq!(error_of(safe.claim_chest(0)), 'Chest: none open');
    stop_cheat_caller_address(world.account);
    grant(world, XP_ATTACK, 2, 0);
    grant(world, XP_ATTACK, 1, 0);
    // An index past the queue
    start_cheat_caller_address(world.account, PLAYER());
    assert_eq!(error_of(safe.open_chest(2)), 'Chest: no chest');
    stop_cheat_caller_address(world.account);
    open(world, 0, 'TX1');
    start_cheat_caller_address(world.account, PLAYER());
    // One open at a time
    start_cheat_transaction_hash_global('TX2');
    assert_eq!(error_of(safe.open_chest(0)), 'Chest: chest open');
    // A choice past the rare chest's two
    assert_eq!(error_of(safe.claim_chest(2)), 'Chest: invalid choice');
    safe.claim_chest(1).unwrap();
    // Claimed: not again
    assert_eq!(error_of(safe.claim_chest(1)), 'Chest: none open');
    assert_eq!(error_of(safe.claim_chest(0)), 'Chest: none open');
    // The second chest, in the transaction that opened the first: the VRF refuses a second draw
    start_cheat_transaction_hash_global('TX1');
    assert_eq!(error_of(safe.open_chest(0)), 'VRF: one draw per tx');
    start_cheat_transaction_hash_global('TX3');
    safe.open_chest(0).unwrap();
    stop_cheat_caller_address(world.account);
    // Another player opens nothing of `PLAYER`'s
    start_cheat_caller_address(world.account, ANYONE());
    assert_eq!(error_of(safe.claim_chest(0)), 'Chest: none open');
    start_cheat_transaction_hash_global('TX4');
    assert_eq!(error_of(safe.open_chest(0)), 'Chest: no chest');
    stop_cheat_caller_address(world.account);
    assert_eq!(chests_of(world).rank, 1);
}

#[test]
#[feature("safe_dispatcher")]
fn test_chest_vrf_provider_is_the_owners() {
    let world = world();
    let safe = IAccountChestsSafeDispatcher { contract_address: world.account };
    start_cheat_caller_address(world.account, PLAYER());
    assert_eq!(error_of(safe.set_vrf_provider(ANYONE())), 'Ownable: caller is not owner');
    stop_cheat_caller_address(world.account);
    start_cheat_caller_address(world.account, OWNER());
    assert_eq!(error_of(safe.set_vrf_provider(0.try_into().unwrap())), 'VRF: provider is zero');
    stop_cheat_caller_address(world.account);
    let view = IDrawableDispatcher { contract_address: world.account };
    assert_eq!(view.vrf_provider(), world.provider);
}
