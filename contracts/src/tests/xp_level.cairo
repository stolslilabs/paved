//! The player's XP and level (#641, v2 #1185, `docs/architecture/xp-level.md`): the curve and the
//! amounts against game-core's (`contracts/fixtures/xp.json`, read by both sides), the cap, the
//! grants of `ISpoils` (on `Account`, the XP in the purse's slot with the cobbles) and of Story
//! stars (`Missions`, one grant), who may grant, the slot and the view. `Missions` and `Account`
//! alone, with a test reporter in place of `Story` and the attack.

use paved::components::level::LevelComponent::{Event as LevelEvent, XpGained};
use paved::ports::spoils::{
    ISpoilsDispatcher, ISpoilsDispatcherTrait, ISpoilsSafeDispatcher, ISpoilsSafeDispatcherTrait,
    Spoils, SpoilsTrait,
};
use paved::systems::account::{
    IAccountLevelDispatcher, IAccountLevelDispatcherTrait, LEVEL_CAP, LEVEL_STEP, MAX_GRANT_XP,
    PlayerLevel, Purse, PursePacking, STAR_XP, XP_ATTACK, XP_CAP, XP_STORY, attack_xp, level_floor,
    level_of,
};
use paved::systems::missions::{
    IMissionsStoryDispatcher, IMissionsStoryDispatcherTrait, Record, RecordPacking,
};
use paved::tests::e2e::cobbles_ledger::{REPORTER, paid_report, report_at, setup_alone};
use paved::tests::ledger::{Account, account_of, purse_of};
use paved::tests::setup::setup::{ANYONE, PLAYER};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    EventSpyAssertionsTrait, EventSpyTrait, load, map_entry_address, spy_events,
    start_cheat_caller_address, stop_cheat_caller_address, store,
};
use starknet::ContractAddress;

/// `contracts/fixtures/xp.json`, game-core's `rules/xp.ts` in figures (its keys in alphabetical
/// order, as `read_json` gives them).
#[derive(Drop, Serde)]
struct XpFixture {
    attack: Array<u32>,
    cap: u16,
    challenge: u32,
    defence: u32,
    floors: Array<u32>,
    star: u32,
    step: u64,
    version: u8,
}

fn fixture() -> XpFixture {
    FileParser::<XpFixture>::parse_json(@FileTrait::new("fixtures/xp.json")).unwrap()
}

/// The level of the `Account` that `setup` (a `Missions`) credits.
fn level_view(setup: ContractAddress) -> IAccountLevelDispatcher {
    IAccountLevelDispatcher { contract_address: purse_of(setup) }
}

fn spoils(source: u8, xp: u32) -> felt252 {
    Spoils { xp, source, ..Default::default() }.pack()
}

/// `ISpoils::grant` as `REPORTER`, on the `Account`.
fn grant(setup: ContractAddress, player: ContractAddress, source: u8, xp: u32) {
    let account = purse_of(setup);
    start_cheat_caller_address(account, REPORTER());
    ISpoilsDispatcher { contract_address: account }.grant(player.into(), spoils(source, xp));
    stop_cheat_caller_address(account);
}

/// The first error of a refused safe call.
fn error_of<T, +Drop<T>>(result: Result<T, Array<felt252>>) -> felt252 {
    match result {
        Result::Ok(_) => 'no error',
        Result::Err(panic) => *panic.at(0),
    }
}

fn xp_gained(player: ContractAddress, source: u8, xp: u32, total: u32) -> LevelEvent {
    LevelEvent::XpGained(
        XpGained { player_id: player.into(), source, xp, total, level: level_of(total) },
    )
}

/// Writes `player`'s slots as they are stored: the purse and the XP on `Account`, the record on
/// `Missions`.
fn store_account(setup: ContractAddress, player: ContractAddress, account: Account) {
    let purse = Purse { cobbles: account.cobbles, xp: account.xp, ..Default::default() };
    let slot = map_entry_address(selector!("accounts"), array![player.into()].span());
    store(purse_of(setup), slot, array![PursePacking::pack(purse)].span());
    let record = Record {
        credits: account.credits,
        games: account.games,
        forests: account.forests,
        wonders: account.wonders,
        big: account.big,
        high: account.high,
        achievements_claimed: account.achievements_claimed,
    };
    let slot = map_entry_address(selector!("records"), array![player.into()].span());
    store(setup, slot, array![RecordPacking::pack(record)].span());
}

// Parity with game-core (`rules/xp.ts`)

#[test]
fn test_xp_parity_with_game_core() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    // [Info] The curve: every level's floor, one XP under it the level before, the cap
    assert_eq!(fixture.step, LEVEL_STEP);
    assert_eq!(fixture.cap, LEVEL_CAP);
    assert_eq!(fixture.floors.len(), LEVEL_CAP.into());
    let mut level: u16 = 1;
    for floor in fixture.floors.span() {
        assert_eq!(level_floor(level), (*floor).into());
        assert_eq!(level_of(*floor), level);
        if *floor != 0 {
            assert_eq!(level_of(*floor - 1), level - 1);
        }
        level += 1;
    }
    assert_eq!(XP_CAP, *fixture.floors.at(fixture.floors.len() - 1));
    assert_eq!(level_of(XP_CAP), LEVEL_CAP);
    // [Info] The amounts: an attack by its stars, a Story star; the Challenge and a defence none
    assert_eq!(fixture.attack.len(), 4);
    let mut stars: u8 = 0;
    for xp in fixture.attack.span() {
        assert_eq!(attack_xp(stars), *xp);
        stars += 1;
    }
    assert_eq!(attack_xp(255), 20);
    assert_eq!(fixture.star, STAR_XP);
    assert_eq!(fixture.challenge, 0);
    assert_eq!(fixture.defence, 0);
}

#[test]
fn test_xp_view_on_every_level_boundary_and_at_the_cap() {
    // [Info] `levelStatus` of `rules/xp.ts`: at each floor, the level, its floor and the next
    // one's; at the cap, `next` is the floor itself
    let setup = setup_alone();
    let fixture = fixture();
    for floor in fixture.floors.span() {
        store_account(setup, PLAYER(), Account { xp: *floor, ..Default::default() });
        let level = level_of(*floor);
        let next = if level == LEVEL_CAP {
            *floor
        } else {
            *fixture.floors.at(level.into())
        };
        assert_eq!(
            level_view(setup).player_level(PLAYER().into()),
            PlayerLevel { xp: *floor, level, floor: *floor, next },
        );
    }
}

// The grants

#[test]
fn test_xp_grant_of_an_attack() {
    let setup = setup_alone();
    let mut spy = spy_events();
    grant(setup, PLAYER(), XP_ATTACK, attack_xp(3));
    grant(setup, PLAYER(), XP_ATTACK, MAX_GRANT_XP);
    spy
        .assert_emitted(
            @array![
                (purse_of(setup), xp_gained(PLAYER(), XP_ATTACK, 20, 20)),
                (purse_of(setup), xp_gained(PLAYER(), XP_ATTACK, MAX_GRANT_XP, 120)),
            ],
        );
    assert_eq!(
        level_view(setup).player_level(PLAYER().into()),
        PlayerLevel { xp: 120, level: 2, floor: 100, next: 300 },
    );
    assert_eq!(level_view(setup).player_level(ANYONE().into()).xp, 0);
}

#[test]
fn test_xp_grant_of_nothing_changes_nothing() {
    // [Info] A 0-star attack's grant: no write, no event
    let setup = setup_alone();
    let mut spy = spy_events();
    grant(setup, PLAYER(), XP_ATTACK, attack_xp(0));
    assert_eq!(spy.get_events().events.len(), 0);
    assert_eq!(level_view(setup).player_level(PLAYER().into()).xp, 0);
}

#[test]
fn test_xp_challenge_gives_none() {
    let setup = setup_alone();
    let mut spy = spy_events();
    paid_report(setup, PLAYER(), 1000, 3, 500, 1);
    report_at(setup, PLAYER(), 2000, array![], array![(1, 1), (5, 1)]);
    let account = account_of(setup, PLAYER().into());
    assert_eq!(account.games, 2);
    assert_eq!(account.xp, 0);
    spy.assert_not_emitted(@array![(purse_of(setup), xp_gained(PLAYER(), 1, 0, 0))]);
}

#[test]
fn test_xp_story_credits_each_new_star() {
    let setup = setup_alone();
    let story = IMissionsStoryDispatcher { contract_address: setup };
    let mut spy = spy_events();
    start_cheat_caller_address(setup, REPORTER());
    // Two stars, then the third: one event per credit, 5 XP per star
    story.credit_story(PLAYER().into(), 1, 1, 0, 2);
    story.credit_story(PLAYER().into(), 1, 1, 2, 3);
    stop_cheat_caller_address(setup);
    spy
        .assert_emitted(
            @array![
                (purse_of(setup), xp_gained(PLAYER(), XP_STORY, 10, 10)),
                (purse_of(setup), xp_gained(PLAYER(), XP_STORY, 5, 15)),
            ],
        );
    let account = account_of(setup, PLAYER().into());
    assert_eq!(account.xp, 15);
    assert_eq!(account.cobbles, 30);
}

#[test]
#[feature("safe_dispatcher")]
fn test_xp_grant_refusals() {
    let setup = setup_alone();
    let account = purse_of(setup);
    let safe = ISpoilsSafeDispatcher { contract_address: account };
    let player = PLAYER().into();
    // [Check] An allowed caller only: a player cannot grant itself
    start_cheat_caller_address(account, PLAYER());
    assert_eq!(error_of(safe.grant(player, spoils(XP_ATTACK, 10))), 'Quest: not reporter');
    start_cheat_caller_address(account, ANYONE());
    assert_eq!(error_of(safe.grant(player, spoils(XP_ATTACK, 10))), 'Quest: not reporter');
    // [Check] A source that gives XP: not the Challenge (1), a defence (4), or none
    start_cheat_caller_address(account, REPORTER());
    for source in array![0, 1, 4, 5, 255] {
        assert_eq!(error_of(safe.grant(player, spoils(source, 10))), 'Setup: invalid xp source');
    }
    // [Check] At most `MAX_GRANT_XP`
    assert_eq!(
        error_of(safe.grant(player, spoils(XP_ATTACK, MAX_GRANT_XP + 1))), 'Setup: invalid xp',
    );
    // [Check] A chest's rank, 1 to 3 (#1187); a felt over 88 bits does not unpack
    let chest = Spoils { xp: 5, chest: 4, source: XP_ATTACK, ..Default::default() }.pack();
    assert_eq!(error_of(safe.grant(player, chest)), 'Chest: invalid rank');
    assert_eq!(error_of(safe.grant(player, 0x10000000000000000000000)), 'Spoils: invalid');
    stop_cheat_caller_address(account);
    assert_eq!(level_view(setup).player_level(player).xp, 0);
}

#[test]
fn test_xp_spoils_round_trip() {
    let max = Spoils { xp: 0xffffffff, chest: 255, source: 255, league: 255, cobbles: 0xffffffff };
    assert_eq!(SpoilsTrait::unpack(max.pack()), max);
    let one = Spoils { xp: 1, chest: 2, source: 3, league: 4, cobbles: 5 };
    assert_eq!(one.pack(), 0x0504030200000001);
    assert_eq!(SpoilsTrait::unpack(one.pack()), one);
}

// The cap

#[test]
fn test_xp_stops_at_the_cap() {
    // [Info] 10 XP under the cap: a grant keeps what fits, the next keeps 0 and writes nothing;
    // nothing else of the account moves
    let setup = setup_alone();
    let before = Account {
        cobbles: 7, credits: 2, achievements_claimed: 6, xp: XP_CAP - 10, ..Default::default(),
    };
    store_account(setup, PLAYER(), before);
    let mut spy = spy_events();
    grant(setup, PLAYER(), XP_ATTACK, 20);
    grant(setup, PLAYER(), XP_ATTACK, 20);
    spy
        .assert_emitted(
            @array![
                (purse_of(setup), xp_gained(PLAYER(), XP_ATTACK, 10, XP_CAP)),
                (purse_of(setup), xp_gained(PLAYER(), XP_ATTACK, 0, XP_CAP)),
            ],
        );
    let after = account_of(setup, PLAYER().into());
    assert_eq!(after, Account { xp: XP_CAP, ..before });
    assert_eq!(
        level_view(setup).player_level(PLAYER().into()),
        PlayerLevel { xp: XP_CAP, level: 20, floor: XP_CAP, next: XP_CAP },
    );
}

#[test]
fn test_xp_cap_is_never_lowered() {
    // [Info] The cap is a constant raised only by an upgrade (owner, 2026-10-24)
    assert!(LEVEL_CAP >= 20, "the cap is never lowered");
    assert_eq!(level_floor(LEVEL_CAP), XP_CAP.into());
    // [Info] And the storage refuses a lower one: an XP stored under a higher cap (level 25's
    // floor, 30,000) is kept by a grant, and its level reads 25, not the constant's 20
    let setup = setup_alone();
    let floor_25: u32 = level_floor(25).try_into().unwrap();
    store_account(setup, PLAYER(), Account { xp: floor_25, ..Default::default() });
    grant(setup, PLAYER(), XP_ATTACK, 20);
    assert_eq!(
        level_view(setup).player_level(PLAYER().into()),
        PlayerLevel { xp: floor_25, level: 25, floor: floor_25, next: floor_25 },
    );
}

#[test]
fn test_xp_sits_with_the_cobbles_in_the_purse() {
    // [Info] The XP sits at bits [64, 96) of `Account`'s purse, with the cobbles at [0, 64)
    // (#1185): one slot for a grant and for a purchase that asks a level
    let setup = setup_alone();
    store_account(setup, PLAYER(), Account { cobbles: 7, ..Default::default() });
    grant(setup, PLAYER(), XP_ATTACK, 3);
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    let word: u256 = (*load(purse_of(setup), slot, 1).at(0)).into();
    assert_eq!(word, u256 { low: 7 + 3 * 0x10000000000000000, high: 0 });
    // [Info] And the record on `Missions` holds no XP
    let slot = map_entry_address(selector!("records"), array![PLAYER().into()].span());
    assert_eq!(*load(setup, slot, 1).at(0), 0);
}

/// Any sequence of grants leaves the XP at the sum of what the events kept, never above the cap,
/// and the level at most the cap.
#[test]
#[fuzzer(runs: 64, seed: 1185)]
fn test_fuzz_xp_grants_stop_at_the_cap(start: u32, gain: u32) {
    let setup = setup_alone();
    let start = start % (XP_CAP + 1);
    let gain = gain % (MAX_GRANT_XP + 1);
    store_account(setup, PLAYER(), Account { xp: start, cobbles: 3, ..Default::default() });
    grant(setup, PLAYER(), XP_ATTACK, gain);
    let level = level_view(setup).player_level(PLAYER().into());
    let expected = if start + gain > XP_CAP {
        XP_CAP
    } else {
        start + gain
    };
    assert_eq!(level.xp, expected);
    assert!(level.level <= LEVEL_CAP, "at most the cap");
    assert!(level.floor <= level.xp && level.xp <= level.next, "between its floors");
    assert_eq!(account_of(setup, PLAYER().into()).cobbles, 3);
}

/// The level of any XP is the one whose floor it reaches and whose next floor it does not.
#[test]
#[fuzzer(runs: 256, seed: 641)]
fn test_fuzz_xp_level_of_is_between_its_floors(xp: u32) {
    let level = level_of(xp);
    assert!(level >= 1, "level 1 at least");
    assert!(level_floor(level) <= xp.into(), "floor reached");
    assert!(level_floor(level + 1) > xp.into(), "next floor not reached");
}

/// `level_of` by a 20-entry table: a binary search of the floors of levels 1 to 20 (the
/// alternative of #1185's proposal 2, kept here to be measured against the square root).
fn level_of_by_table(xp: u32) -> u16 {
    let floors: [u32; 20] = [
        0, 100, 300, 600, 1000, 1500, 2100, 2800, 3600, 4500, 5500, 6600, 7800, 9100, 10500, 12000,
        13600, 15300, 17100, 19000,
    ];
    let floors = floors.span();
    let mut lo: u32 = 0;
    let mut hi: u32 = 20;
    while hi - lo > 1 {
        let mid = (lo + hi) / 2;
        if *floors.at(mid) <= xp {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    (lo + 1).try_into().unwrap()
}

/// The two closed forms of #1185's proposal 2 agree on every level boundary up to the cap, and
/// their gas is printed (`XP level_of`): each runs in the same loop over the same 40 XP values,
/// the empty loop's gas taken off (`get_available_gas` only sees the gas a loop withdraws).
/// Measured in the test profile (#1185): square root 1,247,600, table 5,122,880.
#[test]
fn test_xp_level_of_square_root_against_a_table() {
    let fixture = fixture();
    let mut xps: Array<u32> = array![];
    for floor in fixture.floors.span() {
        xps.append(*floor);
        xps.append(if *floor == 0 {
            1
        } else {
            *floor - 1
        });
    }
    let xps = xps.span();
    let a = core::testing::get_available_gas();
    let mut sum: u32 = 0;
    for xp in xps {
        sum += *xp;
    }
    let b = core::testing::get_available_gas();
    let mut by_root: u32 = 0;
    for xp in xps {
        by_root += level_of(*xp).into();
    }
    let c = core::testing::get_available_gas();
    let mut by_table: u32 = 0;
    for xp in xps {
        by_table += level_of_by_table(*xp).into();
    }
    let d = core::testing::get_available_gas();
    assert_eq!(by_root, by_table);
    assert!(sum != 0, "the values are read");
    let base = a - b;
    println!("XP level_of: square root {}, table {} (40 values)", (b - c) - base, (c - d) - base);
}
