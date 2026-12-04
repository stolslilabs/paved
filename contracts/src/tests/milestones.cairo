//! Missions without the Challenge (#1191, B7; `docs/architecture/quests.md`, "Milestones and the
//! tutorial on chain"): the milestones of a day and of a week, the tutorial's steps, the week's
//! bonus Cobbles with no `Challenge`, the listed quests and the `Herald`'s Challenge mode. Parity
//! with game-core through `contracts/fixtures/missions.json` (`rules/quests.ts`,
//! `rules/tutorial.ts`). No test here deploys a `Challenge`: the deployment without one is the
//! one these tests run.

use paved::chests::packing::{Chests, ChestsPacking};
use paved::components::milestone::MilestoneComponent;
use paved::components::missions::MissionsComponent;
use paved::components::tutorial::TutorialComponent;
use paved::level::curve::XP_ATTACK;
use paved::missions::milestones::milestone_refusal;
use paved::missions::tutorial::{
    STEP_ATTACK, STEP_CHALLENGE, STEP_MILESTONE, STEP_WIN, errors as tutorial_errors, refusal,
    step_cobbles,
};
use paved::mocks::facts::{IFactsMockDispatcher, IFactsMockDispatcherTrait};
use paved::ports::facts::{FACT_LAYOUT_SAVED, IFactsDispatcher, IFactsDispatcherTrait};
use paved::ports::herald::{
    IHeraldDispatcher, IHeraldDispatcherTrait, IHeraldSafeDispatcher, IHeraldSafeDispatcherTrait,
    MODE_CHALLENGE, Outcome, OutcomeTrait,
};
use paved::ports::spoils::{ISpoilsDispatcher, ISpoilsDispatcherTrait, Spoils, SpoilsTrait};
use paved::purse::errors;
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait, Purse, PursePacking};
use paved::systems::missions::{
    BONUS_COBBLES, DAILY, DAY, IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait,
    IMissionsCobblesSafeDispatcher, IMissionsCobblesSafeDispatcherTrait, IMissionsDispatcher,
    IMissionsDispatcherTrait, IMissionsMilestonesDispatcher, IMissionsMilestonesDispatcherTrait,
    IMissionsMilestonesSafeDispatcher, IMissionsMilestonesSafeDispatcherTrait, MILESTONE_STEPS,
    Missions, WEEK, WEEKLY, WEEK_START, list_ids, milestone, week_of,
};
use paved::tests::e2e::cobbles_ledger::{REPORTER, report_at, setup_alone};
use paved::tests::ledger::{deploy_ledger, purse_of};
use paved::tests::setup::setup::{ANYONE, OWNER, PLAYER};
use quiver_quest::types::schedule::QuestSchedule;
use quiver_quest::types::task::QuestTask;
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, load,
    map_entry_address, spy_events, start_cheat_block_timestamp_global, start_cheat_caller_address,
    stop_cheat_caller_address, store,
};
use starknet::ContractAddress;

// Fixture: `contracts/fixtures/missions.json`, its keys in alphabetical order (`read_json`), each
// array of rows flattened

#[derive(Drop, Serde)]
struct MissionsFixture {
    bonus_weekly: u32,
    /// `[kind, step, done, claimed, refusal]` per case.
    milestone_cases: Array<u32>,
    /// `[kind, step, done, cobbles]` per milestone.
    milestones: Array<u32>,
    /// `[step, reached, claimed, refusal]` per case.
    tutorial_cases: Array<u32>,
    /// `[id, target, cobbles]` per step.
    tutorial_steps: Array<u32>,
    version: u8,
}

fn fixture() -> MissionsFixture {
    FileParser::<MissionsFixture>::parse_json(@FileTrait::new("fixtures/missions.json")).unwrap()
}

/// A refusal's code in the fixture: 0 none, 1 no such milestone or step, 2 claimed, 3 locked, 4
/// not reached or not done.
fn code(error: felt252) -> u32 {
    if error == 0 {
        0
    } else if error == errors::NO_MILESTONE || error == tutorial_errors::NO_STEP {
        1
    } else if error == errors::MILESTONE_CLAIMED || error == tutorial_errors::CLAIMED {
        2
    } else if error == tutorial_errors::LOCKED {
        3
    } else {
        assert!(error == errors::NOT_REACHED || error == tutorial_errors::NOT_DONE);
        4
    }
}

fn narrow(value: u32) -> u8 {
    value.try_into().unwrap()
}

// Parity with game-core

#[test]
fn test_milestones_match_game_core() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    assert_eq!(fixture.bonus_weekly, BONUS_COBBLES);
    let table = fixture.milestones.span();
    assert_eq!(table.len(), 4 * 2 * MILESTONE_STEPS.into());
    let mut i = 0;
    while i < table.len() {
        let (kind, step) = (narrow(*table.at(i)), narrow(*table.at(i + 1)));
        assert_eq!(milestone(kind, step), Option::Some((*table.at(i + 2), *table.at(i + 3))));
        i += 4;
    }
    let cases = fixture.milestone_cases.span();
    assert!(cases.len() > 500);
    let mut i = 0;
    while i < cases.len() {
        let got = milestone_refusal(
            narrow(*cases.at(i)),
            narrow(*cases.at(i + 1)),
            *cases.at(i + 2),
            narrow(*cases.at(i + 3)),
        );
        assert_eq!(code(got), *cases.at(i + 4), "milestone case {}", i / 5);
        i += 5;
    }
}

#[test]
fn test_tutorial_matches_game_core() {
    let fixture = fixture();
    let steps = fixture.tutorial_steps.span();
    assert_eq!(steps.len(), 24);
    let mut i = 0;
    while i < steps.len() {
        assert_eq!(step_cobbles(narrow(*steps.at(i))), Option::Some(*steps.at(i + 2)));
        i += 3;
    }
    let cases = fixture.tutorial_cases.span();
    assert!(cases.len() > 1000);
    let mut i = 0;
    while i < cases.len() {
        let got = refusal(narrow(*cases.at(i)), narrow(*cases.at(i + 1)), narrow(*cases.at(i + 2)));
        assert_eq!(code(got), *cases.at(i + 3), "tutorial case {}", i / 4);
        i += 4;
    }
}

// Fixtures of the chain

/// A Monday: day 20,395 (2025-11-03), week 2,913. The day's rotation (3-day intervals from day 0)
/// is at its second offset: the dailies live are 1, 6, 9, 12 and 18.
const DAY_N: u64 = 20395;
const WEEK_N: u64 = 2913;
const T: u64 = DAY_N * DAY + 3600;

/// `id task total start duration interval`: the fresh deployment's dailies with the rotation's
/// fifth family (`GAME_FINISHED` 2 / 3 / 4, #869), its weeklies and the PvP weeklies (20, 21).
fn quests() -> Array<(u32, u32, u32, u64, u32, u32)> {
    array![
        (1, 1, 1, 0, 86400, 86400), (5, 2, 4, 0, 86400, 259200), (6, 2, 8, 86400, 86400, 259200),
        (7, 2, 12, 172800, 86400, 259200), (8, 4, 2, 0, 86400, 259200),
        (9, 4, 3, 86400, 86400, 259200), (10, 4, 4, 172800, 86400, 259200),
        (11, 3, 2000, 0, 86400, 259200), (12, 3, 5000, 86400, 86400, 259200),
        (13, 3, 8000, 172800, 86400, 259200), (17, 1, 2, 0, 86400, 259200),
        (18, 1, 3, 86400, 86400, 259200), (19, 1, 4, 172800, 86400, 259200),
        (14, 4, 5, 345600, 604800, 604800), (15, 2, 30, 345600, 604800, 604800),
        (16, 3, 20000, 345600, 604800, 604800), (20, 19, 10, 345600, 604800, 604800),
        (21, 20, 15, 345600, 604800, 604800),
    ]
}

/// `Missions` with its `Account` (`REPORTER` a reporter of both), the quests defined and listed
/// with no cobbles, and a `FactsMock` as its `Village`. Returns `(missions, account, village)`.
fn world() -> (ContractAddress, ContractAddress, ContractAddress) {
    let missions = setup_alone();
    let class = declare("FactsMock").unwrap().contract_class();
    let (village, _) = class.deploy(@array![]).unwrap();
    let admin = IMissionsDispatcher { contract_address: missions };
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    start_cheat_caller_address(missions, OWNER());
    milestones.set_village(village);
    for (id, task, total, start, duration, interval) in quests() {
        let schedule = QuestSchedule { start, end: 0, duration, interval };
        admin
            .define_quest(
                id, schedule, array![QuestTask { task_id: task, total }].span(), array![].span(),
            );
        milestones.list_quest(id);
    }
    stop_cheat_caller_address(missions);
    (missions, purse_of(missions), village)
}

fn as_player(missions: ContractAddress) -> IMissionsMilestonesDispatcher {
    start_cheat_caller_address(missions, PLAYER());
    IMissionsMilestonesDispatcher { contract_address: missions }
}

fn safe(missions: ContractAddress) -> IMissionsMilestonesSafeDispatcher {
    start_cheat_caller_address(missions, PLAYER());
    IMissionsMilestonesSafeDispatcher { contract_address: missions }
}

fn cobbles(account: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: account }.purse(PLAYER().into()).cobbles
}

/// A paid Challenge game over of `PLAYER` at `time`, its quest and achievement entries.
fn game(missions: ContractAddress, time: u64, structures: u32, points: u32, forests: u32) {
    report_at(
        missions,
        PLAYER(),
        time,
        array![(1, 1), (2, structures), (3, points), (4, forests)],
        array![(1, 1), (4, forests)],
    );
}

/// An attack of `PLAYER` settled at `time` with `stars`, reported as `Matchmaker` does.
fn attack(missions: ContractAddress, time: u64, stars: u8) {
    start_cheat_block_timestamp_global(time);
    start_cheat_caller_address(missions, REPORTER());
    IHeraldDispatcher { contract_address: missions }
        .report_outcome(PLAYER().into(), OutcomeTrait::attack(stars).pack(), 0);
    stop_cheat_caller_address(missions);
}

fn claim(missions: ContractAddress, step: u8) -> Result<(), Array<felt252>> {
    #[feature("safe_dispatcher")]
    safe(missions).claim_tutorial_step(step)
}

fn expect_refused(result: Result<(), Array<felt252>>, error: felt252) {
    match result {
        Ok(_) => panic!("not refused"),
        Err(panic) => assert_eq!(*panic.at(0), error),
    }
}

// The milestones

#[test]
#[feature("safe_dispatcher")]
fn test_day_milestones_count_the_dailies_done() {
    let (missions, account, _) = world();
    // [Setup] One game: Daily Run (1), Builder (6: 8 structures) and Forester (9: 3 forests)
    game(missions, T, 8, 100, 3);
    let mut spy = spy_events();
    // [Check] Game-core's order: no milestone, not reached
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N, 2), errors::NO_MILESTONE);
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N, 1), errors::NOT_REACHED);
    // [Check] Another day has none done
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N + 1, 0), errors::NOT_REACHED);
    // [Effect] 3 done: 10 Cobbles, once
    as_player(missions).claim_milestone(DAILY, DAY_N, 0);
    assert_eq!(cobbles(account), 10);
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N, 0), errors::MILESTONE_CLAIMED);
    spy
        .assert_emitted(
            @array![
                (
                    missions,
                    Missions::Event::MilestoneEvent(
                        MilestoneComponent::Event::MilestoneClaimed(
                            MilestoneComponent::MilestoneClaimed {
                                player_id: PLAYER().into(),
                                kind: DAILY,
                                period: DAY_N,
                                step: 0,
                                cobbles: 10,
                                balance: 10,
                            },
                        ),
                    ),
                ),
            ],
        );
    // [Effect] Two more games, 5,000 points: Point Chaser (12) and the fifth family (18, 3
    // games): 5 done, 15 Cobbles
    game(missions, T + 60, 0, 2500, 0);
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N, 1), errors::NOT_REACHED);
    game(missions, T + 120, 0, 2500, 0);
    as_player(missions).claim_milestone(DAILY, DAY_N, 1);
    assert_eq!(cobbles(account), 25);
    let period = as_player(missions).milestones(PLAYER().into(), DAILY, DAY_N);
    assert_eq!((period.done, period.claimed), (5, 3));
    // [Check] A day's milestone is the tutorial's step 7
    assert_eq!(as_player(missions).tutorial(PLAYER().into()).reached, STEP_MILESTONE);
}

#[test]
#[feature("safe_dispatcher")]
fn test_day_and_week_boundaries() {
    let (missions, _, _) = world();
    // [Setup] A game at the day's last second counts for it (3 done), one at the next day's first
    // second for the next: the dailies of day N + 1 (1, 7, 10, 13, 19) count 1 done there
    let last = (DAY_N + 1) * DAY - 1;
    game(missions, last, 8, 0, 3);
    as_player(missions).claim_milestone(DAILY, DAY_N, 0);
    game(missions, (DAY_N + 1) * DAY, 0, 0, 0);
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N + 1, 0), errors::NOT_REACHED);
    // [Check] The week: Sunday's last second is week N's, Monday's first is week N + 1's
    let sunday = WEEK_START + (WEEK_N + 1) * WEEK - 1;
    assert_eq!(week_of(sunday), Option::Some(WEEK_N));
    assert_eq!(week_of(sunday + 1), Option::Some(WEEK_N + 1));
    game(missions, sunday, 30, 20000, 5);
    as_player(missions).claim_milestone(WEEKLY, WEEK_N, 0);
    game(missions, sunday + 1, 30, 20000, 5);
    as_player(missions).claim_milestone(WEEKLY, WEEK_N + 1, 0);
}

#[test]
#[feature("safe_dispatcher")]
fn test_the_next_period_reuses_the_slot() {
    let (missions, _, _) = world();
    let view = IMissionsMilestonesDispatcher { contract_address: missions };
    // [Setup] 3 dailies done on day N, not claimed
    game(missions, T, 8, 0, 3);
    assert_eq!(view.milestones(PLAYER().into(), DAILY, DAY_N).done, 3);
    // [Check] A report of day N + 1 that completes no quest (an attack of 0 stars, no PvP daily)
    // leaves the slot alone: day N stays claimable
    attack(missions, T + DAY, 0);
    let held = view.milestones(PLAYER().into(), DAILY, DAY_N);
    assert_eq!((held.period, held.done), (DAY_N, 3));
    // [Effect] A report of day N + 1 that completes one (Daily Run): the kind's one slot now holds
    // that day, 1 done
    game(missions, T + DAY + 1, 0, 0, 0);
    let slot = view.milestones(PLAYER().into(), DAILY, DAY_N + 1);
    assert_eq!((slot.period, slot.done, slot.claimed), (DAY_N + 1, 1, 0));
    // [Check] Day N is no longer held: nothing done, its milestone not reached
    let past = view.milestones(PLAYER().into(), DAILY, DAY_N);
    assert_eq!((past.period, past.done, past.claimed), (DAY_N, 0, 0));
    expect_refused(safe(missions).claim_milestone(DAILY, DAY_N, 0), errors::NOT_REACHED);
    // [Check] The refused claim kept day N + 1's count
    assert_eq!(view.milestones(PLAYER().into(), DAILY, DAY_N + 1).done, 1);
}

/// The review's sequence for a week: 3 weeklies done in week N, then in week N + 1 an attack of 0
/// stars that completes no weekly; week N's milestone still pays.
#[test]
fn test_a_report_that_completes_nothing_keeps_the_period_claimable() {
    let (missions, account, _) = world();
    game(missions, T, 30, 20000, 5);
    assert_eq!(done(missions, WEEKLY, WEEK_N), 3);
    attack(missions, T + WEEK, 0);
    as_player(missions).claim_milestone(WEEKLY, WEEK_N, 0);
    assert_eq!(cobbles(account), 50);
}

#[test]
#[feature("safe_dispatcher")]
fn test_week_milestones_count_the_pvp_weeklies() {
    let (missions, account, _) = world();
    // [Setup] 10 attacks of 2 stars: Raider (20) and Stars (21); one game with 5 forests: Forester
    let mut i: u64 = 0;
    while i < 10 {
        attack(missions, T + i, 2);
        i += 1;
    }
    expect_refused(safe(missions).claim_milestone(WEEKLY, WEEK_N, 0), errors::NOT_REACHED);
    game(missions, T + 100, 0, 0, 5);
    // [Effect] 3 done: 50 Cobbles; 5 done (Builder, Points): 100 more
    as_player(missions).claim_milestone(WEEKLY, WEEK_N, 0);
    assert_eq!(cobbles(account), 50);
    expect_refused(safe(missions).claim_milestone(WEEKLY, WEEK_N, 1), errors::NOT_REACHED);
    game(missions, T + 200, 30, 20000, 0);
    as_player(missions).claim_milestone(WEEKLY, WEEK_N, 1);
    assert_eq!(cobbles(account), 150);
    // [Check] A week's milestone is not the tutorial's step 7
    assert_eq!(as_player(missions).tutorial(PLAYER().into()).reached & STEP_MILESTONE, 0);
}

// The listed quests

#[test]
#[feature("safe_dispatcher")]
fn test_list_quest_owner_only_pays_nothing_and_retires() {
    let (missions, _, _) = world();
    // [Check] The owner only, the checks of a quest with cobbles
    start_cheat_caller_address(missions, ANYONE());
    expect_refused(
        IMissionsMilestonesSafeDispatcher { contract_address: missions }.list_quest(1),
        'Ownable: caller is not owner',
    );
    start_cheat_caller_address(missions, OWNER());
    expect_refused(
        IMissionsMilestonesSafeDispatcher { contract_address: missions }.list_quest(64),
        errors::INVALID_ID,
    );
    // An undefined quest (quiver's refusal)
    expect_refused(
        IMissionsMilestonesSafeDispatcher { contract_address: missions }.list_quest(30),
        'Quest: does not exist',
    );
    let cobbles = IMissionsCobblesDispatcher { contract_address: missions };
    assert_eq!(cobbles.quest_cobbles(1).cobbles, 0);
    assert_eq!(cobbles.quest_cobbles(1).kind, DAILY);
    // [Check] A listed quest pays nothing itself
    game(missions, T, 0, 0, 0);
    start_cheat_caller_address(missions, PLAYER());
    expect_refused(
        IMissionsCobblesSafeDispatcher { contract_address: missions }.claim_quest(1, DAY_N),
        errors::NO_COBBLES,
    );
    // [Effect] Retired, it leaves its list
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.retire_quest(1);
    assert_eq!(cobbles.quest_cobbles(1).kind, 0);
    let list = load(missions, map_entry_address(selector!("quest_lists"), array![1].span()), 1);
    for id in list_ids(*list.at(0)) {
        assert!(id != 1);
    }
}

// Without the Challenge

#[test]
#[feature("safe_dispatcher")]
fn test_no_challenge_week_pays_the_bonus() {
    let (missions, account, _) = world();
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    // [Check] The owner's flag
    start_cheat_caller_address(missions, ANYONE());
    expect_refused(
        IMissionsMilestonesSafeDispatcher { contract_address: missions }.set_challenge_off(true),
        'Ownable: caller is not owner',
    );
    start_cheat_caller_address(missions, OWNER());
    let mut spy = spy_events();
    milestones.set_challenge_off(true);
    assert!(milestones.challenge_off());
    // [Setup] The Challenge's weeklies retired: the PvP weeklies are the week's
    let admin = IMissionsDispatcher { contract_address: missions };
    admin.retire_quest(14);
    admin.retire_quest(15);
    admin.retire_quest(16);
    stop_cheat_caller_address(missions);
    let credits = IMissionsCobblesSafeDispatcher { contract_address: missions };
    // [Check] No day's bonus; the week's needs every live weekly done, PvP ones included
    start_cheat_caller_address(missions, PLAYER());
    expect_refused(credits.claim_daily_credit(DAY_N), errors::NO_LIVE_QUEST);
    let mut i: u64 = 0;
    while i < 7 {
        attack(missions, T + i, 3);
        i += 1;
    }
    start_cheat_caller_address(missions, PLAYER());
    expect_refused(credits.claim_weekly_credit(WEEK_N), errors::NOT_COMPLETED);
    while i < 10 {
        attack(missions, T + i, 0);
        i += 1;
    }
    // [Effect] 60 Cobbles, no free-game credit, once
    start_cheat_caller_address(missions, PLAYER());
    credits.claim_weekly_credit(WEEK_N).unwrap();
    assert_eq!(cobbles(account), BONUS_COBBLES.into());
    let record = IMissionsCobblesDispatcher { contract_address: missions }.record(PLAYER().into());
    assert_eq!(record.credits, 0);
    expect_refused(credits.claim_weekly_credit(WEEK_N), errors::CREDIT_CLAIMED);
    spy
        .assert_emitted(
            @array![
                (
                    missions,
                    Missions::Event::MissionsEvent(
                        MissionsComponent::Event::ChallengeOffSet(
                            MissionsComponent::ChallengeOffSet { off: true },
                        ),
                    ),
                ),
                (
                    missions,
                    Missions::Event::MissionsEvent(
                        MissionsComponent::Event::BonusClaimed(
                            MissionsComponent::BonusClaimed {
                                player_id: PLAYER().into(),
                                period: WEEK_N,
                                cobbles: BONUS_COBBLES,
                                balance: BONUS_COBBLES.into(),
                            },
                        ),
                    ),
                ),
            ],
        );
    // [Check] The milestones need no Challenge either: 2 weeklies done is not 3
    expect_refused(safe(missions).claim_milestone(WEEKLY, WEEK_N, 0), errors::NOT_REACHED);
}

#[test]
fn test_with_the_challenge_the_week_credits_a_free_game() {
    let (missions, account, _) = world();
    // [Setup] The Challenge's weeklies done (the PvP ones are not part of a free game's credit)
    game(missions, T, 30, 20000, 5);
    start_cheat_caller_address(missions, PLAYER());
    IMissionsCobblesDispatcher { contract_address: missions }.claim_weekly_credit(WEEK_N);
    let record = IMissionsCobblesDispatcher { contract_address: missions }.record(PLAYER().into());
    assert_eq!(record.credits, 1);
    assert_eq!(cobbles(account), 0);
}

// The tutorial

/// `PLAYER`'s chests opened and shop word in `Account`, written in place (their own tests are
/// `tests::chests` and `tests::shop`).
fn set_account_facts(account: ContractAddress, opened: u32, shop: u32) {
    let slot = map_entry_address(selector!("chests"), array![PLAYER().into()].span());
    store(
        account, slot, array![ChestsPacking::pack(Chests { opened, ..Default::default() })].span(),
    );
    let purse = IAccountDispatcher { contract_address: account }.purse(PLAYER().into());
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    store(account, slot, array![PursePacking::pack(Purse { shop, ..purse })].span());
}

#[test]
#[feature("safe_dispatcher")]
fn test_tutorial_steps_in_order_from_their_facts() {
    let (missions, account, village) = world();
    // [Check] Step 1 open and not done; step 2 locked; no step 0 or 9
    expect_refused(claim(missions, 0), tutorial_errors::NO_STEP);
    expect_refused(claim(missions, 9), tutorial_errors::NO_STEP);
    expect_refused(claim(missions, 1), tutorial_errors::NOT_DONE);
    expect_refused(claim(missions, 2), tutorial_errors::LOCKED);
    // [Setup] An attack won and a game finished before their steps opened: they count
    attack(missions, T, 1);
    game(missions, T + 1, 0, 0, 0);
    expect_refused(claim(missions, 2), tutorial_errors::LOCKED);
    // [Effect] A layout saved (`Village`): step 1, then 2, then 4 before 3
    IFactsMockDispatcher { contract_address: village }
        .set_facts(PLAYER().into(), FACT_LAYOUT_SAVED);
    claim(missions, 1).unwrap();
    claim(missions, 2).unwrap();
    claim(missions, 4).unwrap();
    claim(missions, 3).unwrap();
    expect_refused(claim(missions, 3), tutorial_errors::CLAIMED);
    assert_eq!(cobbles(account), 50);
    let tutorial = as_player(missions).tutorial(PLAYER().into());
    assert_eq!(tutorial.claimed, 0xf);
    assert_eq!(tutorial.reached, 0x1 | STEP_CHALLENGE | STEP_ATTACK | STEP_WIN);
    // [Check] Step 5 asks `Account`, which holds no chest opened: the claim reverts whole
    expect_refused(claim(missions, 5), tutorial_errors::NOT_DONE);
    assert_eq!(cobbles(account), 50);
    // [Effect] A tile bought and a chest opened: 6 before 5
    set_account_facts(account, 1, 8);
    claim(missions, 6).unwrap();
    claim(missions, 5).unwrap();
    // [Effect] Step 7: a day's milestone claimed
    expect_refused(claim(missions, 7), tutorial_errors::NOT_DONE);
    game(missions, T + 2, 8, 0, 3);
    as_player(missions).claim_milestone(DAILY, DAY_N, 0);
    claim(missions, 7).unwrap();
    // [Effect] Step 8: level 3, 300 XP granted by attacks
    expect_refused(claim(missions, 8), tutorial_errors::NOT_DONE);
    let spoils = Spoils { xp: 100, source: XP_ATTACK, ..Default::default() };
    start_cheat_caller_address(account, REPORTER());
    let mut i: u32 = 0;
    while i < 3 {
        ISpoilsDispatcher { contract_address: account }.grant(PLAYER().into(), spoils.pack());
        i += 1;
    }
    stop_cheat_caller_address(account);
    let mut spy = spy_events();
    claim(missions, 8).unwrap();
    // [Check] 170 Cobbles in all, and the milestone's 10
    assert_eq!(cobbles(account), 180);
    assert_eq!(as_player(missions).tutorial(PLAYER().into()).claimed, 0xff);
    spy
        .assert_emitted(
            @array![
                (
                    missions,
                    Missions::Event::TutorialEvent(
                        TutorialComponent::Event::TutorialStepClaimed(
                            TutorialComponent::TutorialStepClaimed {
                                player_id: PLAYER().into(), step: 8, cobbles: 50, balance: 180,
                            },
                        ),
                    ),
                ),
            ],
        );
}

/// Game-core's opening rule (`rules/tutorial.ts`, `tutorialStepRefusal`): a step is claimable
/// once steps 1 to it are completed, whenever their action was done, with no earlier step claimed.
/// Step 5 claimed first, nothing known yet: `Village`'s view, `Account`'s view and the credit
/// (its address read once), and it pays.
#[test]
#[feature("safe_dispatcher")]
fn test_tutorial_step_claimable_with_no_earlier_claim() {
    let (missions, account, village) = world();
    attack(missions, T, 1);
    game(missions, T + 1, 0, 0, 0);
    IFactsMockDispatcher { contract_address: village }
        .set_facts(PLAYER().into(), FACT_LAYOUT_SAVED);
    // [Check] No chest opened yet: step 5 not done, nothing kept
    expect_refused(claim(missions, 5), tutorial_errors::NOT_DONE);
    assert_eq!(as_player(missions).tutorial(PLAYER().into()).reached, STEP_ATTACK | STEP_WIN);
    // [Effect] A chest opened: step 5 pays, no step before it claimed
    set_account_facts(account, 1, 0);
    claim(missions, 5).unwrap();
    assert_eq!(cobbles(account), 20);
    let tutorial = as_player(missions).tutorial(PLAYER().into());
    assert_eq!(tutorial.claimed, 0x10);
    assert_eq!(tutorial.reached & 0x1f, 0x1f);
    // [Effect] The steps before it, claimed after it, with their facts kept: one call each
    claim(missions, 1).unwrap();
    claim(missions, 4).unwrap();
    assert_eq!(cobbles(account), 45);
}

#[test]
#[feature("safe_dispatcher")]
fn test_tutorial_needs_its_wiring() {
    let (missions, _) = deploy_ledger();
    // [Check] No `Village`: step 1's fact cannot be read
    expect_refused(safe(missions).claim_tutorial_step(1), errors::NO_VILLAGE);
    // [Check] The owner sets it once, never zero
    let admin = IMissionsMilestonesSafeDispatcher { contract_address: missions };
    start_cheat_caller_address(missions, OWNER());
    expect_refused(admin.set_village(0_felt252.try_into().unwrap()), errors::ZERO_VILLAGE);
    admin.set_village(ANYONE()).unwrap();
    expect_refused(admin.set_village(ANYONE()), errors::VILLAGE_SET);
    assert_eq!(IMissionsMilestonesDispatcher { contract_address: missions }.village(), ANYONE());
}

#[test]
fn test_account_facts() {
    let (_, account) = deploy_ledger();
    let facts = IFactsDispatcher { contract_address: account };
    // Level 1 at 0 XP, nothing done
    assert_eq!(facts.facts(PLAYER().into()), 0x100);
    set_account_facts(account, 2, 8);
    assert_eq!(facts.facts(PLAYER().into()), 0x100 | 0x2 | 0x4);
}

// The `Herald`'s Challenge mode

/// A Challenge game over's tally (`paved::quests::encode`): `OVER`, the free flag, the score, the
/// structures and the forests.
fn tally(free: bool, score: u32, structures: u8, forests: u8) -> u128 {
    let free_flag: u128 = if free {
        0x40000000000000000000000000000000
    } else {
        0
    };
    0x80000000000000000000000000000000
        + free_flag
        + score.into()
        + structures.into() * 0x10000000000
        + forests.into() * 0x1000000000000
}

#[test]
#[feature("safe_dispatcher")]
fn test_herald_reports_a_challenge_game_with_no_call() {
    // [Setup] `Missions` with no purse: any call to it would revert (`'Missions: purse not set'`)
    let class = declare("Missions").unwrap().contract_class();
    let (missions, _) = class.deploy(@array![OWNER().into()]).unwrap();
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.set_reporter(REPORTER(), true);
    start_cheat_block_timestamp_global(T);
    start_cheat_caller_address(missions, REPORTER());
    let herald = IHeraldDispatcher { contract_address: missions };
    let paid = Outcome {
        mode: MODE_CHALLENGE, tally: tally(false, 4450, 2, 1), ..Default::default(),
    };
    herald.report_outcome(PLAYER().into(), paid.pack(), 0);
    let free = Outcome {
        mode: MODE_CHALLENGE, tally: tally(true, 900, 1, 0), ..Default::default(),
    };
    herald.report_outcome(PLAYER().into(), free.pack(), 0);
    // [Check] The paid game's entries in its day, the free game's in the record only
    let views = IMissionsCobblesDispatcher { contract_address: missions };
    let day = views.day_progress(PLAYER().into(), DAY_N);
    assert_eq!((day.games, day.structures, day.forests, day.points), (1, 2, 1, 4450));
    let record = views.record(PLAYER().into());
    assert_eq!((record.games, record.forests), (2, 1));
    // [Check] Another mode is refused, as is a stranger
    let bad = Outcome { mode: 9, ..paid };
    expect_refused(
        IHeraldSafeDispatcher { contract_address: missions }
            .report_outcome(PLAYER().into(), bad.pack(), 0),
        errors::INVALID_MODE,
    );
    start_cheat_caller_address(missions, ANYONE());
    expect_refused(
        IHeraldSafeDispatcher { contract_address: missions }
            .report_outcome(PLAYER().into(), paid.pack(), 0),
        'Quest: not reporter',
    );
}

// The quests done, counted by the reports

fn done(missions: ContractAddress, kind: u8, period: u64) -> u8 {
    IMissionsMilestonesDispatcher { contract_address: missions }
        .milestones(PLAYER().into(), kind, period)
        .done
}

#[test]
fn test_reports_count_each_quest_once_when_completed() {
    let (missions, _, _) = world();
    // [Effect] A game completes Daily Run (1) and Builder (6): 2 done in the day; the week's
    // Builder (15, 30 structures) is not done
    game(missions, T, 8, 0, 0);
    assert_eq!(done(missions, DAILY, DAY_N), 2);
    assert_eq!(done(missions, WEEKLY, WEEK_N), 0);
    // [Effect] Another game adds nothing done twice: the fifth family (18) needs 3 games
    game(missions, T + 1, 8, 0, 0);
    assert_eq!(done(missions, DAILY, DAY_N), 2);
    game(missions, T + 2, 14, 0, 0);
    assert_eq!(done(missions, DAILY, DAY_N), 3);
    assert_eq!(done(missions, WEEKLY, WEEK_N), 1);
    // [Effect] An attack completes nothing of the day; the 10th completes Raider (20), the 8th
    // of 2 stars Stars (21)
    let mut i: u64 = 0;
    while i < 10 {
        attack(missions, T + 10 + i, 2);
        i += 1;
    }
    assert_eq!(done(missions, DAILY, DAY_N), 3);
    assert_eq!(done(missions, WEEKLY, WEEK_N), 3);
}

#[test]
fn test_a_listing_change_counts_from_the_next_report() {
    let (missions, _, _) = world();
    let view = IMissionsMilestonesDispatcher { contract_address: missions };
    // [Setup] Point Chaser (12) unlisted, then a game of 5,000 points: not counted
    start_cheat_block_timestamp_global(T);
    start_cheat_caller_address(missions, OWNER());
    IMissionsCobblesDispatcher { contract_address: missions }.set_quest_cobbles(12, 0);
    stop_cheat_caller_address(missions);
    game(missions, T, 0, 5000, 0);
    assert_eq!(view.milestones(PLAYER().into(), DAILY, DAY_N).done, 1);
    // [Effect] Listed again, it counts from the next report that completes it
    start_cheat_caller_address(missions, OWNER());
    view.list_quest(12);
    stop_cheat_caller_address(missions);
    game(missions, T + 1, 8, 0, 0);
    assert_eq!(view.milestones(PLAYER().into(), DAILY, DAY_N).done, 2);
}

/// More live quests than the cache holds (`MAX_LIVE`): seven dailies on one day, of game targets
/// 1, 1, 100, 100, 100, 100 and 1 (the review's case). Each report reads them all, so every player
/// counts the same.
#[test]
fn test_more_live_quests_than_kept_count_alike_for_every_player() {
    let missions = setup_alone();
    let admin = IMissionsDispatcher { contract_address: missions };
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    let totals: Array<u32> = array![1, 1, 100, 100, 100, 100, 1];
    start_cheat_caller_address(missions, OWNER());
    let mut id: u32 = 1;
    for total in totals {
        let schedule = QuestSchedule { start: 0, end: 0, duration: 86400, interval: 86400 };
        admin
            .define_quest(
                id, schedule, array![QuestTask { task_id: 1, total }].span(), array![].span(),
            );
        milestones.list_quest(id);
        id += 1;
    }
    stop_cheat_caller_address(missions);
    // [Effect] Two players, one game each: three quests done each, the first and the second alike
    let entries = array![(1, 1)];
    report_at(missions, PLAYER(), T, entries.clone(), array![(1, 1)]);
    report_at(missions, ANYONE(), T + 1, entries, array![(1, 1)]);
    assert_eq!(milestones.milestones(PLAYER().into(), DAILY, DAY_N).done, 3);
    assert_eq!(milestones.milestones(ANYONE().into(), DAILY, DAY_N).done, 3);
    // [Check] Both can claim the day's first milestone
    as_player(missions).claim_milestone(DAILY, DAY_N, 0);
    start_cheat_caller_address(missions, ANYONE());
    milestones.claim_milestone(DAILY, DAY_N, 0);
}
