//! `CampaignsComponent` on a test host whose ports are all local (`mocks::campaigns_host`, #1178):
//! the owner's campaigns and levels, a run's unlock, best score, stars and spoils (#1192: the XP
//! and the chest, one grant when a star is gained, none otherwise), and the `Account` wiring, with
//! no `Engine` and no `Account` deployed. The replay and the grant are read from the events the
//! host emits for them. `Story` itself, on its real ports, is tested by
//! `tests::story`.

use paved::components::campaigns::CampaignsComponent::Event as CampaignsEvent;
use paved::constants::CENTER;
use paved::mocks::campaigns_host::CampaignsHostMock::{
    Event as HostEvent, ReplayCalled, SpoilsGranted,
};
use paved::mocks::campaigns_host::{ICampaignsHostMockDispatcher, ICampaignsHostMockDispatcherTrait};
use paved::systems::story::Story::{AccountSet, CampaignSet, LevelSet, RunSubmitted};
use paved::systems::story::{StoryMove, StoryTile};
use paved::tests::setup::setup::{OWNER, PLAYER, SOMEONE};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, EventSpyTrait, declare,
    spy_events, start_cheat_caller_address,
};
use starknet::ContractAddress;

fn ACCOUNT() -> ContractAddress {
    'ACCOUNT'.try_into().unwrap()
}

/// A Story grant of `xp` and a chest of rank `chest` to `PLAYER`, on `account`.
fn granted(account: ContractAddress, xp: u32, chest: u8) -> HostEvent {
    HostEvent::SpoilsGranted(
        SpoilsGranted { account, player_id: PLAYER().into(), xp, chest, source: 2, cobbles: 0 },
    )
}

const PLAN: u8 = 9;

fn starter() -> StoryTile {
    StoryTile { plan: PLAN, orientation: 3, x: CENTER, y: CENTER }
}

fn plans(count: u32) -> Array<u8> {
    let mut plans = array![];
    for _ in 0..count {
        plans.append(PLAN);
    }
    plans
}

/// One built move per drawn tile, each one cell further east.
fn moves(count: u32) -> Array<StoryMove> {
    let mut moves = array![];
    for i in 0..count {
        moves.append(StoryMove { discard: false, orientation: 1, x: CENTER + 1 + i, y: CENTER });
    }
    moves
}

fn bare() -> (ICampaignsHostMockDispatcher, ContractAddress) {
    let class = declare("CampaignsHostMock").unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into(), ACCOUNT().into()]).unwrap();
    (ICampaignsHostMockDispatcher { contract_address: address }, address)
}

/// Campaign 1: two levels of 2 tiles (targets 100 and 200; level 1 in the first half, a basic
/// chest, level 2 the last, an epic one); campaign 2: one level, open at 2 stars on every level of
/// campaign 1. The caller `PLAYER`.
fn host() -> (ICampaignsHostMockDispatcher, ContractAddress) {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    host.set_campaign(1, 2, 0);
    host.set_level(1, 1, plans(2).span(), starter(), array![].span(), 100);
    host.set_level(1, 2, plans(2).span(), starter(), array![].span(), 200);
    host.set_campaign(2, 1, 2);
    host.set_level(2, 1, plans(2).span(), starter(), array![].span(), 100);
    start_cheat_caller_address(address, PLAYER());
    (host, address)
}

// The owner's campaigns and levels

#[test]
fn test_campaigns_component_set_campaign_and_level_round_trip() {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    let mut spy = spy_events();
    host.set_campaign(1, 3, 2);
    let placed = array![
        StoryTile { plan: PLAN, orientation: 2, x: CENTER + 1, y: CENTER },
        StoryTile { plan: PLAN, orientation: 4, x: CENTER, y: CENTER - 1 },
    ];
    // 40 plans: two pages of the deck
    host.set_level(1, 3, plans(40).span(), starter(), placed.span(), 900);
    let campaign = host.campaign(1);
    assert(campaign.level_count == 3 && campaign.unlock_stars == 2, 'campaign');
    let level = host.level(1, 3);
    assert(level.plans == plans(40), 'plans');
    assert(level.starter == starter(), 'starter');
    assert(level.placed == placed, 'placed');
    assert(level.target == 900, 'target');
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    CampaignsEvent::CampaignSet(
                        CampaignSet { campaign_id: 1, level_count: 3, unlock_stars: 2 },
                    ),
                ),
                (
                    address,
                    CampaignsEvent::LevelSet(
                        LevelSet { campaign_id: 1, level_id: 3, tiles: 40, placed: 2, target: 900 },
                    ),
                ),
            ],
        );
}

#[test]
#[should_panic(expected: ('Host: not owner',))]
fn test_campaigns_component_set_campaign_owner_only() {
    let (host, _) = bare();
    host.set_campaign(1, 1, 0);
}

#[test]
#[should_panic(expected: ('Story: invalid campaign',))]
fn test_campaigns_component_campaigns_have_no_gap() {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    host.set_campaign(2, 1, 0);
}

#[test]
#[should_panic(expected: ('Story: invalid unlock',))]
fn test_campaigns_component_unlock_at_most_three() {
    let (host, address) = bare();
    start_cheat_caller_address(address, OWNER());
    host.set_campaign(1, 1, 4);
}

#[test]
#[should_panic(expected: ('Story: invalid level',))]
fn test_campaigns_component_level_beyond_its_campaign() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_level(1, 3, plans(2).span(), starter(), array![].span(), 100);
}

#[test]
#[should_panic(expected: ('Story: invalid tile',))]
fn test_campaigns_component_placed_on_the_starter() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_level(1, 1, plans(2).span(), starter(), array![starter()].span(), 100);
}

#[test]
#[should_panic(expected: ('Story: invalid target',))]
fn test_campaigns_component_target_never_zero() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_level(1, 1, plans(2).span(), starter(), array![].span(), 0);
}

// Runs

#[test]
fn test_campaigns_component_run_replays_once_and_grants_the_stars() {
    let (host, address) = host();
    host.set_score(100);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 3, 'three stars');
    let player_id: felt252 = PLAYER().into();
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::ReplayCalled(
                        ReplayCalled {
                            game_id: 1, player_id, placed: 0, moves: 2, first_plan: PLAN,
                        },
                    ),
                ),
                // 3 new stars: 15 XP, and the level's first 3 stars: its chest, basic
                (address, granted(ACCOUNT(), 15, 1)),
                (
                    address,
                    HostEvent::CampaignsEvent(
                        CampaignsEvent::RunSubmitted(
                            RunSubmitted {
                                player_id,
                                campaign_id: 1,
                                level_id: 1,
                                game_id: 1,
                                score: 100,
                                stars: 3,
                                best_stars: 3,
                                gained: 3,
                                xp: 15,
                                chest: 1,
                            },
                        ),
                    ),
                ),
            ],
        );
    assert(host.grants() == 1, 'one grant');
    assert(host.stars(player_id, 1, 1) == 3, 'stars kept');
    assert(host.best_score(player_id, 1, 1) == 100, 'best score');
    let progress = host.progress(player_id, 1);
    assert(progress.total == 3, 'total');
}

#[test]
fn test_campaigns_component_only_new_stars_are_granted() {
    let (host, address) = host();
    let player_id: felt252 = PLAYER().into();
    // 1 star (under 70 % of 100): 5 XP, no chest
    host.set_score(10);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 1, 'one star');
    spy.assert_emitted(@array![(address, granted(ACCOUNT(), 5, 0))]);
    // 2 stars: the second star's 5 XP, no chest
    host.set_score(70);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 2, 'two stars');
    spy.assert_emitted(@array![(address, granted(ACCOUNT(), 5, 0))]);
    // 1 star again: the replay and the run, no grant
    host.set_score(10);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 1, 'one star again');
    let events = spy.get_events().events;
    assert(events.len() == 2, 'nothing granted');
    assert(host.grants() == 2, 'two grants');
    assert(host.stars(player_id, 1, 1) == 2, 'best stars kept');
    assert(host.best_score(player_id, 1, 1) == 70, 'best score kept');
    // The third star: its 5 XP and the level's chest, once
    host.set_score(100);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 3, 'three stars');
    spy.assert_emitted(@array![(address, granted(ACCOUNT(), 5, 1))]);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 3, 'three stars again');
    assert(spy.get_events().events.len() == 2, 'no second chest');
    assert(host.grants() == 3, 'three grants');
}

#[test]
fn test_campaigns_component_chest_rank_by_the_level_place() {
    // Level 2 of 2, the campaign's last: an epic chest on its first 3 stars
    let (host, address) = host();
    host.set_score(100);
    host.submit_run(1, 1, moves(2).span());
    host.set_score(200);
    let mut spy = spy_events();
    assert(host.submit_run(1, 2, moves(2).span()) == 3, 'three stars');
    spy.assert_emitted(@array![(address, granted(ACCOUNT(), 15, 3))]);
}

#[test]
#[should_panic(expected: ('Story: level locked',))]
fn test_campaigns_component_level_locked_until_the_one_before() {
    let (host, _) = host();
    host.submit_run(1, 2, moves(2).span());
}

#[test]
fn test_campaigns_component_campaign_opens_at_its_stars_on_every_level() {
    let (host, _) = host();
    // Every level of campaign 1 at 2 stars: campaign 2 (`unlock_stars` 2) opens
    host.set_score(70);
    host.submit_run(1, 1, moves(2).span());
    host.set_score(140);
    host.submit_run(1, 2, moves(2).span());
    host.set_score(100);
    assert(host.submit_run(2, 1, moves(2).span()) == 3, 'campaign 2 open');
}

#[test]
#[should_panic(expected: ('Story: campaign locked',))]
fn test_campaigns_component_campaign_locked_by_one_level_under_its_stars() {
    let (host, _) = host();
    host.set_score(100);
    host.submit_run(1, 1, moves(2).span());
    host.set_score(10);
    host.submit_run(1, 2, moves(2).span());
    // 3 + 1 stars: 2 a level on average, but level 2 under 2: shut
    host.submit_run(2, 1, moves(2).span());
}

#[test]
#[should_panic(expected: ('Story: invalid moves',))]
fn test_campaigns_component_one_move_per_drawn_tile() {
    let (host, _) = host();
    host.submit_run(1, 1, moves(3).span());
}

#[test]
#[should_panic(expected: ('Story: invalid orientation',))]
fn test_campaigns_component_move_orientation_checked_before_the_replay() {
    let (host, _) = host();
    let moves = array![
        StoryMove { discard: false, orientation: 5, x: CENTER + 1, y: CENTER },
        StoryMove { discard: true, orientation: 0, x: 0, y: 0 },
    ];
    host.submit_run(1, 1, moves.span());
}

#[test]
#[should_panic(expected: ('Story: no level',))]
fn test_campaigns_component_level_not_set() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_campaign(3, 2, 0);
    start_cheat_caller_address(address, PLAYER());
    host.submit_run(3, 1, moves(2).span());
}

// The wiring

#[test]
fn test_campaigns_component_spoils_granted_by_the_account_of_the_wiring() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    let mut spy = spy_events();
    host.set_account(SOMEONE());
    start_cheat_caller_address(address, PLAYER());
    host.set_score(100);
    host.submit_run(1, 1, moves(2).span());
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::CampaignsEvent(
                        CampaignsEvent::AccountSet(AccountSet { account: SOMEONE() }),
                    ),
                ),
                (address, granted(SOMEONE(), 15, 1)),
            ],
        );
}

#[test]
#[should_panic(expected: ('Host: not owner',))]
fn test_campaigns_component_set_account_owner_only() {
    let (host, _) = host();
    host.set_account(SOMEONE());
}

#[test]
#[should_panic(expected: ('Story: account is zero',))]
fn test_campaigns_component_account_never_zero() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_account(0.try_into().unwrap());
}
