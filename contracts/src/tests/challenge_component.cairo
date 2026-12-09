//! `ChallengeComponent` on a test host whose ports are all local (`mocks::challenge_host`, #1178):
//! the rules of the paid and free games, the wiring, the emergency stop and the reports, with no
//! `Engine`, `Missions`, `Economy`, token or `Collection` deployed. Each port call is read from the
//! event the host emits for it. `Challenge` itself, on its real ports, is tested by `tests::e2e`.

use paved::components::challenge::ChallengeComponent::Event as ChallengeEvent;
use paved::components::challenge::{MOVE_KIND, SPAWN_KIND};
use paved::constants::CENTER;
use paved::mocks::challenge_host::ChallengeHostMock::{
    CreditSpent, Event as HostEvent, Minted, Moved, Purchased, Recorded, Started,
};
use paved::mocks::challenge_host::{IChallengeHostMockDispatcher, IChallengeHostMockDispatcherTrait};
use paved::systems::challenge::{EconomySet, GuardianSet, SpawnPaused};
use paved::systems::economy::DAY;
use paved::tests::setup::setup::{ANYONE, OWNER, PLAYER, SOMEONE};
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;
use paved::vrf::draw_salt;
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, EventSpyTrait, declare,
    spy_events, start_cheat_block_timestamp_global, start_cheat_caller_address,
};
use starknet::ContractAddress;

fn TOKEN() -> ContractAddress {
    'TOKEN'.try_into().unwrap()
}

fn MISSIONS() -> ContractAddress {
    'MISSIONS'.try_into().unwrap()
}

fn ECONOMY() -> ContractAddress {
    'ECONOMY'.try_into().unwrap()
}

fn COLLECTION() -> ContractAddress {
    'COLLECTION'.try_into().unwrap()
}

fn GUARDIAN() -> ContractAddress {
    'GUARDIAN'.try_into().unwrap()
}

const UNIT: u256 = 2_000_000;
/// A paid game over (`paved::quests::encode`'s marks): score 120, 3 structures.
const OVER_PAID: u128 = 0x80000000000000000000030000000078;
/// A free game over: the same, marked free.
const OVER_FREE: u128 = 0xc0000000000000000000030000000078;

/// The host, not wired.
fn bare() -> (IChallengeHostMockDispatcher, ContractAddress) {
    let class = declare("ChallengeHostMock").unwrap().contract_class();
    let (address, _) = class
        .deploy(@array![OWNER().into(), TOKEN().into(), MISSIONS().into()])
        .unwrap();
    (IChallengeHostMockDispatcher { contract_address: address }, address)
}

/// The host wired to an economy and a collection, a unit price set, the caller `PLAYER`.
fn host() -> (IChallengeHostMockDispatcher, ContractAddress) {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    host.set_economy(ECONOMY());
    host.set_collection(COLLECTION());
    host.set_unit(UNIT);
    start_cheat_caller_address(address, PLAYER());
    (host, address)
}

// Spawns

#[test]
fn test_challenge_component_spawn_draws_starts_buys_and_mints() {
    let (host, address) = host();
    start_cheat_block_timestamp_global(20789 * DAY + 5);
    let salt = host.spawn_salt(PLAYER());
    assert(salt == draw_salt(SPAWN_KIND, PLAYER().into(), 0), 'salt of the first spawn');
    let mut spy = spy_events();
    let game_id = host.spawn(3, ANYONE(), 77);
    assert(game_id == 1, 'game id');
    let mode: u8 = Mode::Challenge.into();
    spy
        .assert_emitted(
            @array![
                (address, HostEvent::Started(Started { game_id, mode, random: salt, free: false })),
                (
                    address,
                    HostEvent::Purchased(
                        Purchased {
                            economy: ECONOMY(),
                            game_id,
                            player: PLAYER(),
                            day: 20789,
                            stake: 3,
                            price: 3 * UNIT,
                            referrer: ANYONE(),
                            min_out: 77,
                        },
                    ),
                ),
                (
                    address,
                    HostEvent::Minted(
                        Minted { collection: COLLECTION(), to: PLAYER(), token_id: 1 },
                    ),
                ),
            ],
        );
    // The spawn was counted: the next one draws another word
    assert(host.spawn_salt(PLAYER()) == draw_salt(SPAWN_KIND, PLAYER().into(), 1), 'counted');
}

fn referred(referrer: ContractAddress, expected: ContractAddress) {
    let (host, address) = host();
    let mut spy = spy_events();
    let game_id = host.spawn(1, referrer, 0);
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::Purchased(
                        Purchased {
                            economy: ECONOMY(),
                            game_id,
                            player: PLAYER(),
                            day: 0,
                            stake: 1,
                            price: UNIT,
                            referrer: expected,
                            min_out: 0,
                        },
                    ),
                ),
            ],
        );
}

#[test]
fn test_challenge_component_referrer_rule() {
    referred(SOMEONE(), SOMEONE());
    referred(PLAYER(), 0.try_into().unwrap());
    referred(ECONOMY(), 0.try_into().unwrap());
    referred(0.try_into().unwrap(), 0.try_into().unwrap());
}

#[test]
fn test_challenge_component_referrer_host_itself_ignored() {
    let (host, address) = host();
    let mut spy = spy_events();
    let game_id = host.spawn(1, address, 0);
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::Purchased(
                        Purchased {
                            economy: ECONOMY(),
                            game_id,
                            player: PLAYER(),
                            day: 0,
                            stake: 1,
                            price: UNIT,
                            referrer: 0.try_into().unwrap(),
                            min_out: 0,
                        },
                    ),
                ),
            ],
        );
}

#[test]
#[should_panic(expected: ('Challenge: economy not set',))]
fn test_challenge_component_spawn_needs_the_economy() {
    let (host, address) = bare();
    start_cheat_caller_address(address, PLAYER());
    host.spawn(1, 0.try_into().unwrap(), 0);
}

#[test]
#[should_panic(expected: ('Challenge: collection not set',))]
fn test_challenge_component_spawn_needs_the_collection() {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    host.set_economy(ECONOMY());
    start_cheat_caller_address(address, PLAYER());
    host.spawn(1, 0.try_into().unwrap(), 0);
}

#[test]
fn test_challenge_component_spawn_free_spends_a_credit_and_mints() {
    let (host, address) = host();
    host.give_credit(PLAYER().into());
    let salt = host.spawn_salt(PLAYER());
    let mut spy = spy_events();
    let game_id = host.spawn_free();
    let mode: u8 = Mode::Challenge.into();
    spy
        .assert_emitted(
            @array![
                (address, HostEvent::Started(Started { game_id, mode, random: salt, free: true })),
                (
                    address,
                    HostEvent::CreditSpent(
                        CreditSpent { missions: MISSIONS(), player_id: PLAYER().into(), game_id },
                    ),
                ),
                (
                    address,
                    HostEvent::Minted(
                        Minted { collection: COLLECTION(), to: PLAYER(), token_id: 1 },
                    ),
                ),
            ],
        );
    assert(host.credits(PLAYER().into()) == 0, 'credit spent');
}

#[test]
#[should_panic(expected: ('Setup: no credit',))]
fn test_challenge_component_spawn_free_without_a_credit() {
    let (host, _) = host();
    host.spawn_free();
}

// The emergency stop

#[test]
fn test_challenge_component_guardian_pauses_owner_unpauses() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    let mut spy = spy_events();
    host.set_guardian(GUARDIAN());
    start_cheat_caller_address(address, GUARDIAN());
    host.pause_spawn();
    spy
        .assert_emitted(
            @array![
                (address, ChallengeEvent::GuardianSet(GuardianSet { guardian: GUARDIAN() })),
                (address, ChallengeEvent::SpawnPaused(SpawnPaused { by: GUARDIAN() })),
            ],
        );
    start_cheat_caller_address(address, OWNER());
    host.unpause_spawn();
    start_cheat_caller_address(address, PLAYER());
    assert(host.spawn(1, 0.try_into().unwrap(), 0) == 1, 'spawn after unpause');
}

#[test]
#[should_panic(expected: ('Challenge: spawn paused',))]
fn test_challenge_component_paused_spawn_reverts() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.pause_spawn();
    start_cheat_caller_address(address, PLAYER());
    host.spawn(1, 0.try_into().unwrap(), 0);
}

#[test]
#[should_panic(expected: ('Challenge: spawn paused',))]
fn test_challenge_component_paused_spawn_free_reverts() {
    let (host, address) = host();
    host.give_credit(PLAYER().into());
    start_cheat_caller_address(address, OWNER());
    host.pause_spawn();
    start_cheat_caller_address(address, PLAYER());
    host.spawn_free();
}

#[test]
#[should_panic(expected: ('Challenge: not guardian',))]
fn test_challenge_component_stranger_cannot_pause() {
    let (host, _) = host();
    host.pause_spawn();
}

#[test]
#[should_panic(expected: ('Host: not owner',))]
fn test_challenge_component_guardian_cannot_unpause() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_guardian(GUARDIAN());
    host.pause_spawn();
    start_cheat_caller_address(address, GUARDIAN());
    host.unpause_spawn();
}

// The wiring

#[test]
fn test_challenge_component_wiring_set_once_by_the_owner() {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    let mut spy = spy_events();
    host.set_economy(ECONOMY());
    host.set_collection(COLLECTION());
    let wiring = host.wiring();
    assert(wiring.economy == ECONOMY() && wiring.collection == COLLECTION(), 'wiring');
    spy
        .assert_emitted(
            @array![(address, ChallengeEvent::EconomySet(EconomySet { economy: ECONOMY() }))],
        );
}

#[test]
#[should_panic(expected: ('Challenge: economy already set',))]
fn test_challenge_component_economy_set_once() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_economy(SOMEONE());
}

#[test]
#[should_panic(expected: ('Host: not owner',))]
fn test_challenge_component_wiring_owner_only() {
    let (host, address) = bare();
    start_cheat_caller_address(address, PLAYER());
    host.set_collection(COLLECTION());
}

#[test]
#[should_panic(expected: ('Challenge: missions is zero',))]
fn test_challenge_component_missions_never_zero() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_missions(0.try_into().unwrap());
}

// Moves and reports

#[test]
fn test_challenge_component_build_draws_by_the_engine_and_reports_nothing_while_live() {
    let (host, address) = host();
    let game_id = host.spawn(1, 0.try_into().unwrap(), 0);
    let mut spy = spy_events();
    host.build(game_id, Orientation::East, CENTER, CENTER + 1);
    host.discard(game_id);
    let east: u8 = Orientation::East.into();
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::Moved(
                        Moved {
                            game_id,
                            kind: 1,
                            orientation: east,
                            x: CENTER,
                            y: CENTER + 1,
                            drawn: MOVE_KIND,
                        },
                    ),
                ),
                (
                    address,
                    HostEvent::Moved(
                        Moved { game_id, kind: 2, orientation: 0, x: 0, y: 0, drawn: MOVE_KIND },
                    ),
                ),
            ],
        );
    let events = spy.get_events().events;
    assert(events.len() == 2, 'no report while live');
}

#[test]
#[should_panic(expected: ('Challenge: invalid position',))]
fn test_challenge_component_build_position_checked_first() {
    let (host, _) = host();
    let game_id = host.spawn(1, 0.try_into().unwrap(), 0);
    host.build(game_id, Orientation::North, 0, CENTER);
}

#[test]
fn test_challenge_component_paid_game_over_reports_and_records() {
    let (host, address) = host();
    let game_id = host.spawn(1, 0.try_into().unwrap(), 0);
    host.set_over(OVER_PAID);
    let mut spy = spy_events();
    host.surrender(game_id);
    let events = spy.get_events().events;
    // finish, the report, the record
    assert(events.len() == 3, 'three calls');
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::Moved(
                        Moved { game_id, kind: 3, orientation: 0, x: 0, y: 0, drawn: 0 },
                    ),
                ),
                (
                    address,
                    HostEvent::Recorded(Recorded { economy: ECONOMY(), game_id, score: 120 }),
                ),
            ],
        );
    let (_, reported) = events.at(1);
    assert(reported.keys.at(0) == @selector!("Reported"), 'report second');
}

#[test]
fn test_challenge_component_free_game_over_reports_achievements_only() {
    let (host, _) = host();
    host.give_credit(PLAYER().into());
    let game_id = host.spawn_free();
    host.set_over(OVER_FREE);
    let mut spy = spy_events();
    host.build(game_id, Orientation::North, CENTER, CENTER + 1);
    let events = spy.get_events().events;
    // the build and the report, no record
    assert(events.len() == 2, 'no record');
    let (_, reported) = events.at(1);
    assert(reported.keys.at(0) == @selector!("Reported"), 'reported');
    // `Reported { missions, player_id, quests: 0, achievements }`: no quest entry
    assert(*reported.data.at(2) == 0, 'no quest entries');
}

#[test]
fn test_challenge_component_report_goes_to_the_missions_of_the_wiring() {
    let (host, address) = host();
    let game_id = host.spawn(1, 0.try_into().unwrap(), 0);
    start_cheat_caller_address(address, OWNER());
    host.set_missions(SOMEONE());
    start_cheat_caller_address(address, PLAYER());
    host.set_over(OVER_PAID);
    let mut spy = spy_events();
    host.discard(game_id);
    let events = spy.get_events().events;
    let (_, reported) = events.at(1);
    assert(*reported.data.at(0) == SOMEONE().into(), 'new missions');
    assert(*reported.data.at(1) == PLAYER().into(), 'the player');
}
