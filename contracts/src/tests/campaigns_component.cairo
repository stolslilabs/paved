//! `CampaignsComponent` on a test host whose ports are all local (`mocks::campaigns_host`, #1178):
//! the owner's campaigns and levels, a run's unlock, best score, stars and payment, and the
//! `Missions` wiring, with no `Engine` and no `Missions` deployed. The replay and the payment are
//! read from the events the host emits for them. `Story` itself, on its real ports, is tested by
//! `tests::story`.

use paved::components::campaigns::CampaignsComponent::Event as CampaignsEvent;
use paved::constants::CENTER;
use paved::mocks::campaigns_host::CampaignsHostMock::{
    Event as HostEvent, ReplayCalled, StarsCredited,
};
use paved::mocks::campaigns_host::{ICampaignsHostMockDispatcher, ICampaignsHostMockDispatcherTrait};
use paved::systems::story::Story::{CampaignSet, LevelSet, MissionsSet, RunSubmitted};
use paved::systems::story::{StoryMove, StoryTile};
use paved::tests::setup::setup::{OWNER, PLAYER, SOMEONE};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, EventSpyTrait, declare,
    spy_events, start_cheat_caller_address,
};
use starknet::ContractAddress;

fn MISSIONS() -> ContractAddress {
    'MISSIONS'.try_into().unwrap()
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
    let (address, _) = class.deploy(@array![OWNER().into(), MISSIONS().into()]).unwrap();
    (ICampaignsHostMockDispatcher { contract_address: address }, address)
}

/// Campaign 1: two levels of 2 tiles (targets 100 and 200); campaign 2: one level, open at 2 stars
/// per level of campaign 1. The caller `PLAYER`.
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
    assert(campaign.level_count == 3 && campaign.unlock_average == 2, 'campaign');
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
                        CampaignSet { campaign_id: 1, level_count: 3, unlock_average: 2 },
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
fn test_campaigns_component_run_replays_once_and_pays_the_stars() {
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
                (
                    address,
                    HostEvent::StarsCredited(
                        StarsCredited {
                            missions: MISSIONS(),
                            player_id,
                            campaign_id: 1,
                            level_id: 1,
                            paid: 0,
                            stars: 3,
                        },
                    ),
                ),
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
                                cobbles: 60,
                            },
                        ),
                    ),
                ),
            ],
        );
    assert(host.stars(player_id, 1, 1) == 3, 'stars kept');
    assert(host.best_score(player_id, 1, 1) == 100, 'best score');
    let progress = host.progress(player_id, 1);
    assert(progress.total == 3, 'total');
}

#[test]
fn test_campaigns_component_only_new_stars_are_paid() {
    let (host, address) = host();
    let player_id: felt252 = PLAYER().into();
    // 1 star (under 70 % of 100), then 2, then 1 again
    host.set_score(10);
    assert(host.submit_run(1, 1, moves(2).span()) == 1, 'one star');
    host.set_score(70);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 2, 'two stars');
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::StarsCredited(
                        StarsCredited {
                            missions: MISSIONS(),
                            player_id,
                            campaign_id: 1,
                            level_id: 1,
                            paid: 1,
                            stars: 2,
                        },
                    ),
                ),
            ],
        );
    host.set_score(10);
    let mut spy = spy_events();
    assert(host.submit_run(1, 1, moves(2).span()) == 1, 'one star again');
    // The replay and the run, no payment
    let events = spy.get_events().events;
    assert(events.len() == 2, 'nothing paid');
    assert(host.stars(player_id, 1, 1) == 2, 'best stars kept');
    assert(host.best_score(player_id, 1, 1) == 70, 'best score kept');
}

#[test]
#[should_panic(expected: ('Story: level locked',))]
fn test_campaigns_component_level_locked_until_the_one_before() {
    let (host, _) = host();
    host.submit_run(1, 2, moves(2).span());
}

#[test]
fn test_campaigns_component_campaign_opens_on_its_average() {
    let (host, _) = host();
    // Two levels at 2 stars: average 2, campaign 2 opens
    host.set_score(70);
    host.submit_run(1, 1, moves(2).span());
    host.set_score(140);
    host.submit_run(1, 2, moves(2).span());
    host.set_score(100);
    assert(host.submit_run(2, 1, moves(2).span()) == 3, 'campaign 2 open');
}

#[test]
#[should_panic(expected: ('Story: campaign locked',))]
fn test_campaigns_component_campaign_locked_under_its_average() {
    let (host, _) = host();
    host.set_score(70);
    host.submit_run(1, 1, moves(2).span());
    host.set_score(10);
    host.submit_run(1, 2, moves(2).span());
    // 2 + 1 stars over 2 levels: under 2 per level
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
fn test_campaigns_component_stars_paid_to_the_missions_of_the_wiring() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    let mut spy = spy_events();
    host.set_missions(SOMEONE());
    start_cheat_caller_address(address, PLAYER());
    host.set_score(100);
    host.submit_run(1, 1, moves(2).span());
    spy
        .assert_emitted(
            @array![
                (
                    address,
                    HostEvent::CampaignsEvent(
                        CampaignsEvent::MissionsSet(MissionsSet { missions: SOMEONE() }),
                    ),
                ),
                (
                    address,
                    HostEvent::StarsCredited(
                        StarsCredited {
                            missions: SOMEONE(),
                            player_id: PLAYER().into(),
                            campaign_id: 1,
                            level_id: 1,
                            paid: 0,
                            stars: 3,
                        },
                    ),
                ),
            ],
        );
}

#[test]
#[should_panic(expected: ('Host: not owner',))]
fn test_campaigns_component_set_missions_owner_only() {
    let (host, _) = host();
    host.set_missions(SOMEONE());
}

#[test]
#[should_panic(expected: ('Story: missions is zero',))]
fn test_campaigns_component_missions_never_zero() {
    let (host, address) = host();
    start_cheat_caller_address(address, OWNER());
    host.set_missions(0.try_into().unwrap());
}
