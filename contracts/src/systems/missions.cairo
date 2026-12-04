//! `Missions`, the quests and achievements (#1182, Contracts v2 A4; D-24, P-51 ruling 3, D-25;
//! `docs/architecture/quests.md`, `cobbles-v1.md` part 1, `docs/architecture/contracts-v2.md`).
//! Split from `Setup` with `Account` (the Cobbles ledger, the XP, the packs).
//!
//! This file holds the assembly only (`contracts-v2.md`, section 6): the records and the
//! interfaces its ABI names, the components, the storage and the events, the constructor, the
//! entry points (each one call to a component) and the ports. The rules are in
//! `MissionsComponent` (`components/missions.cairo`), over quiver's quest and achievement
//! components: the definitions and reports, the tallies of days, weeks and PvP, the claims, the
//! free-game credits, the cobbles the reporters credit, and the league groups.
//!
//! Ports: `Access` (the owner, quiver's reporters) local; `Purse` (the cobbles and the XP of a
//! claim or a report, one call to `Account`), `Spoils` (a Story run's, one call to `Account`) and
//! `Facts` (the tutorial's, `Village` and `Account`, #1191) remote. The v1 village rewards left
//! with `Rewards` (#1187): the chests are `Account`'s.
//!
//! The mode contracts report to it: an allowlisted reporter sends one `IHerald::report_outcome`
//! per game over, one packed outcome (`Challenge` its tally, #1191; `Matchmaker` an attack's,
//! #1190); `Missions` builds the tasks' entries. `report` takes them built (tests, tools). It
//! trusts the reporter for whom the report is. The tutorial is off chain (D-21): its achievement is
//! claimed here by the player, once, with no check (P-49 ruling 2).

pub use paved::missions::milestones::{
    BONUS_COBBLES, MILESTONE_STEPS, MilestonePeriod, MilestonePeriodPacking, milestone,
};
pub use paved::missions::packing::{
    AchievementCobblesPacking, ProgressImpl, ProgressPacking, ProgressTrait, PvpProgressImpl,
    PvpProgressPacking, PvpProgressTrait, QuestCobblesImpl, QuestCobblesPacking, QuestCobblesTrait,
    RecordImpl, RecordPacking, RecordTrait, list_ids, list_word,
};
pub use paved::missions::rules::{
    ACHIEVEMENT_COBBLES_MAX, ACHIEVEMENT_COBBLES_MIN, CLAIM_ACHIEVEMENT, CLAIM_LEAGUE, CLAIM_QUEST,
    CLAIM_REWARD, CLAIM_SEASON, CLAIM_STORY, DAILY, DAY, MAX_ACHIEVEMENT_TOTAL, MAX_COBBLE_ID,
    MAX_LISTED, MAX_QUEST_TOTAL, QUEST_COBBLES_MAX, QUEST_COBBLES_MIN, STAR_COBBLES, WEEK, WEEKLY,
    WEEK_START, bit, is_pvp_task, schedule_kind, week_of,
};
pub use paved::missions::tutorial::{Tutorial, TutorialPacking};
use quiver_achievement::types::batch::TaskProgress as AchievementProgress;
use quiver_achievement::types::task::AchievementTask;
use quiver_achievement::types::window::AchievementWindow;
use quiver_quest::types::batch::TaskProgress as QuestProgress;
use quiver_quest::types::schedule::QuestSchedule;
use quiver_quest::types::task::QuestTask;
use starknet::ContractAddress;

/// A player's record (one slot, key `player_id`): the free-game credits, the lifetime counts of
/// every reported game over (each saturating at `u16::MAX`), the claimed achievements (bit `i` =
/// achievement `i`). Layout: `credits` [0, 16) · `games` [16, 32) · `forests` [32, 48) ·
/// `wonders` [48, 64) · `big` [64, 80) · `high` [80, 96) · `achievements_claimed` [128, 192). A
/// game over writes this one slot. The cobbles and the XP are `Account`'s
/// (`paved::systems::account::Purse`, #1185).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Record {
    pub credits: u16,
    pub games: u16,
    pub forests: u16,
    pub wonders: u16,
    pub big: u16,
    pub high: u16,
    pub achievements_claimed: u64,
}

/// A player's day or week (one slot, key `(player_id, period)`): the sums of the paid game overs
/// that ended in it (each saturating), the quests claimed for it (bit `i` = quest `i`), and whether
/// its credit is claimed. Layout: `games` [0, 16) · `structures` [16, 32) · `forests` [32, 48) ·
/// `points` [48, 80) · `credit` [80] · `claimed` [128, 192).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Progress {
    pub games: u16,
    pub structures: u16,
    pub forests: u16,
    pub points: u32,
    pub claimed: u64,
    pub credit: bool,
}

/// A player's PvP day or week (#644, one slot, key `(player_id, period)`): the sums of the PvP
/// settlements of its attacks in it (tasks 19 to 22, each saturating at `u16`) and the PvP missions
/// claimed for it (bit `i` = quest `i`). Apart from `Progress`, so a Challenge game over writes
/// nothing more. Layout: `attacks` [0, 16) · `stars` [16, 32) · `wins` [32, 48) · `three_stars`
/// [48, 64) · `claimed` [128, 192).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct PvpProgress {
    pub attacks: u16,
    pub stars: u16,
    pub wins: u16,
    pub three_stars: u16,
    pub claimed: u64,
}

/// The cobbles of a quest (one slot, key `quest_id`), with the copy of its quiver definition's
/// schedule and single task taken when they were set: a claim reads this slot alone. `cobbles` 0:
/// no cobbles. Layout: `cobbles` [0, 8) · `kind` [8, 16) · `task` [16, 48) · `total` [48, 80) ·
/// `interval` [80, 112) · `start` [128, 192). The quest's `duration` is its kind's (a day or a
/// week) and its `end` is 0 (`set_quest_cobbles` accepts no other).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct QuestCobbles {
    pub cobbles: u8,
    pub kind: u8,
    pub task: u32,
    pub total: u32,
    pub start: u64,
    pub interval: u32,
}

/// The cobbles of an achievement (one slot, key `achievement_id`), with its single task copied from
/// its definition. `cobbles` 0: no cobbles. Layout: `cobbles` [0, 8) · `task` [8, 40) · `total`
/// [40, 72).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct AchievementCobbles {
    pub cobbles: u8,
    pub task: u32,
    pub total: u32,
}

#[starknet::interface]
pub trait IMissions<TContractState> {
    /// The definitions of the quests and of the achievements: owner only. A definition is created
    /// once and cannot be edited; a retired id cannot be defined again (`quiver_quest` and
    /// `quiver_achievement` rules).
    fn define_quest(
        ref self: TContractState,
        quest_id: u32,
        schedule: QuestSchedule,
        tasks: Span<QuestTask>,
        conditions: Span<u32>,
    );
    fn retire_quest(ref self: TContractState, quest_id: u32);
    fn define_achievement(
        ref self: TContractState,
        achievement_id: u32,
        window: AchievementWindow,
        tasks: Span<AchievementTask>,
        points: u16,
    );
    fn retire_achievement(ref self: TContractState, achievement_id: u32);
    /// Allows or revokes a reporter, in both components: owner only. Emits `QuestReporterSet` and
    /// `AchievementReporterSet`.
    fn set_reporter(ref self: TContractState, reporter: ContractAddress, allowed: bool);
    /// The progress of `player_id`, from an allowlisted reporter only (`'Quest: not reporter'`
    /// otherwise): one `QuestProgressed` per quest entry and one `AchievementProgressed` per
    /// achievement entry (quiver merges repeated task ids). A game over's XP goes to the purse
    /// (`Account`, one call).
    fn report(
        ref self: TContractState,
        player_id: felt252,
        quests: Span<QuestProgress>,
        achievements: Span<AchievementProgress>,
    );
    /// The caller's claim of the tutorial achievement (task 10, First Stone): the first call emits
    /// `AchievementProgressed { player_id: caller, task_id: 10, count: 1 }`; any later call does
    /// nothing and does not revert.
    fn claim_tutorial(ref self: TContractState);
    fn is_reporter(self: @TContractState, reporter: ContractAddress) -> bool;
    fn tutorial_claimed(self: @TContractState, player_id: felt252) -> bool;
    /// Sets the purse the claims credit (`Account`), once: the owner only, never zero. Emits
    /// `PurseSet`. `Account` must allow `Missions` as a reporter (`IAccount::set_reporter`).
    fn set_purse(ref self: TContractState, purse: ContractAddress);
    fn purse(self: @TContractState) -> ContractAddress;
}

/// Cobbles v1, part 1 (P-61, `docs/architecture/cobbles-v1.md`): the owner sets the cobbles of a
/// quest or an achievement; the player claims them, and the free-game credit of a day's or a week's
/// quests, for itself, from the ledger the reports write; `Challenge` spends a credit for a free
/// game.
#[starknet::interface]
pub trait IMissionsCobbles<TContractState> {
    /// Sets the cobbles of a defined, live quest, owner only: 5 to 15, or 0 to remove them. The
    /// quest must have one task, of task 1 to 4, and a daily or weekly schedule (`schedule_kind`);
    /// its schedule and task are copied, and the id joins its kind's list (at most 15). Emits
    /// `QuestCobblesSet`.
    fn set_quest_cobbles(ref self: TContractState, quest_id: u32, cobbles: u8);
    /// Sets the cobbles of a defined, live achievement, owner only: 10 to 90, or 0 to remove them.
    /// The achievement must have one task, of task 1, 4, 5, 6, 7 or 10, a total of at most 65,535
    /// and no window. Emits `AchievementCobblesSet`.
    fn set_achievement_cobbles(ref self: TContractState, achievement_id: u32, cobbles: u8);
    /// The caller claims the cobbles of a quest for `period`, its day number (daily) or week number
    /// (weekly), once: the quest is live in that period and the period's sum of its task reaches
    /// its total. Emits `CobblesClaimed`; the cobbles go to the purse (`Account`, one call).
    fn claim_quest(ref self: TContractState, quest_id: u32, period: u64);
    /// The caller claims the cobbles of an achievement, once: its lifetime count reaches the total
    /// (task 10: the tutorial is claimed). Emits `CobblesClaimed`.
    fn claim_achievement(ref self: TContractState, achievement_id: u32);
    /// The caller claims the free-game credit of `day`, once: every daily quest with cobbles live
    /// that day is completed, and at least one is live. Emits `CreditClaimed`.
    fn claim_daily_credit(ref self: TContractState, day: u64);
    /// The same for the weekly quests and `week`.
    fn claim_weekly_credit(ref self: TContractState, week: u64);
    /// Spends one credit of `player_id` for the free game `game_id`: an allowlisted reporter only
    /// (`'Quest: not reporter'`), `'Setup: no credit'` without one. Emits `CreditSpent`.
    fn spend_credit(ref self: TContractState, player_id: felt252, game_id: u32);
    /// The credits, lifetime counts and claimed achievements of a player.
    fn record(self: @TContractState, player_id: felt252) -> Record;
    fn day_progress(self: @TContractState, player_id: felt252, day: u64) -> Progress;
    fn week_progress(self: @TContractState, player_id: felt252, week: u64) -> Progress;
    fn quest_cobbles(self: @TContractState, quest_id: u32) -> QuestCobbles;
    fn achievement_cobbles(self: @TContractState, achievement_id: u32) -> AchievementCobbles;
}

/// The milestones, the tutorial and the bonus Cobbles (#1191, B7; `docs/architecture/quests.md`,
/// "Milestones and the tutorial on chain"), game-core's `rules/quests.ts` and `rules/tutorial.ts`.
#[starknet::interface]
pub trait IMissionsMilestones<TContractState> {
    /// Lists a defined, live quest for its period's milestones and credit with no cobbles of its
    /// own (a quest pays nothing itself), owner only: the checks of `set_quest_cobbles`. Emits
    /// `QuestListed`. `set_quest_cobbles(quest_id, 0)` and `retire_quest` remove it.
    fn list_quest(ref self: TContractState, quest_id: u32);
    /// The caller claims milestone `step` (0 or 1) of its day (`kind` 1, `period` the day number)
    /// or week (`kind` 2, the week number), once: the listed quests its reports completed in that
    /// period reach the milestone's count (day: 3 for 10 Cobbles, 5 for 15; week: 3 for 50, 5 for
    /// 100).
    /// Refused in game-core's order: `'Missions: no milestone'`, `'Missions: milestone claimed'`,
    /// `'Missions: not reached'`. A day's is the tutorial's step 7. One call (the purse). Emits
    /// `MilestoneClaimed`.
    fn claim_milestone(ref self: TContractState, kind: u8, period: u64, step: u8);
    /// The caller claims step `step` (1 to 8) of the tutorial, once: steps 1 to `step` completed,
    /// whenever their action was done. Refused in game-core's order: `'Tutorial: no step'`,
    /// `'Tutorial: step claimed'`, `'Tutorial: step locked'`, `'Tutorial: step not done'`. At most
    /// two calls (`Village`'s facts, the purse with `Account`'s). Emits `TutorialStepClaimed`.
    fn claim_tutorial_step(ref self: TContractState, step: u8);
    /// The steps `player_id` claimed and the steps known completed (the facts read so far).
    fn tutorial(self: @TContractState, player_id: felt252) -> Tutorial;
    /// `player_id`'s day (`kind` 1) or week (2) `period`: its quests done and its milestones
    /// claimed (bit `step`).
    fn milestones(
        self: @TContractState, player_id: felt252, kind: u8, period: u64,
    ) -> MilestonePeriod;
    /// The deployment has no `Challenge` (owner only): a week's credit pays `BONUS_COBBLES` (60)
    /// instead of a free game and counts the PvP weeklies; a day's is refused. Emits
    /// `ChallengeOffSet`.
    fn set_challenge_off(ref self: TContractState, off: bool);
    fn challenge_off(self: @TContractState) -> bool;
    /// Sets the `Village` the tutorial's step 1 reads, once: the owner only, never zero. Emits
    /// `VillageSet`.
    fn set_village(ref self: TContractState, village: ContractAddress);
    fn village(self: @TContractState) -> ContractAddress;
}

/// Story mode (#548, `docs/architecture/story-mode.md`): the cobbles of the stars of a level, paid
/// to the purse for the `Story` system, an allowlisted reporter.
#[starknet::interface]
pub trait IMissionsStory<TContractState> {
    /// Credits `player_id` the cobbles of the stars `paid + 1` to `stars` of a Story level
    /// (`paid` < `stars` <= 3): star `k` is worth `k x STAR_COBBLES` (5, 10, 15). An allowlisted
    /// reporter only (`'Quest: not reporter'`); it trusts the reporter for whom and for which
    /// stars (`Story` pays a star once: the best stars it keeps). Emits one `CobblesClaimed` per
    /// star (`kind` 3, `id` `(campaign_id << 8) | level_id`, `period` the star); returns the sum.
    fn credit_story(
        ref self: TContractState,
        player_id: felt252,
        campaign_id: u8,
        level_id: u8,
        paid: u8,
        stars: u8,
    ) -> u32;
}

/// Leagues and seasons (#644, `docs/architecture/leagues.md`): the cobbles of a season's end, paid
/// to the purse for `Matchmaker`, an allowlisted reporter, and the groups a player has reached
/// in a lifetime, the lifetime league missions (#917).
#[starknet::interface]
pub trait IMissionsLeague<TContractState> {
    /// Credits `player_id` `cobbles` (not 0) for `league` in `season`: `kind` `CLAIM_SEASON` (a
    /// season's reward; `CLAIM_LEAGUE` is retired, #917). An allowlisted reporter only
    /// (`'Quest: not reporter'`); it trusts the reporter for whom, which and how much (`Matchmaker`
    /// pays each once: its league records). Emits `CobblesClaimed` (`id` the league, `period` the
    /// season); returns the balance after it.
    fn credit_league(
        ref self: TContractState,
        player_id: felt252,
        kind: u8,
        league: u8,
        season: u32,
        cobbles: u8,
    ) -> u64;
    /// `player_id` reached `league` in a settlement (#917), from an allowlisted reporter only
    /// (`Matchmaker`): when its group (`groups_of`) passes the most the player has reached in a
    /// lifetime, that count rises to it, with quiver's `AchievementProgressed` for task 23 by the
    /// difference. A group reached again (a later season) changes nothing.
    fn report_league(ref self: TContractState, player_id: felt252, league: u8);
    /// The most groups `player_id` has reached in a lifetime, 0 (none) to 8 (Grand Master).
    fn league_groups(self: @TContractState, player_id: felt252) -> u8;
    /// A player's PvP day (`DAILY`) or week (`WEEKLY`) `period`.
    fn pvp_progress(
        self: @TContractState, player_id: felt252, kind: u8, period: u64,
    ) -> PvpProgress;
}

#[starknet::contract]
pub mod Missions {
    // Imports

    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::milestone::MilestoneComponent;
    use paved::components::missions::MissionsComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::tutorial::TutorialComponent;
    use paved::ports::access::AccessPort;
    use paved::ports::facts::{FactsPort, IFactsDispatcher, IFactsDispatcherTrait};
    use paved::ports::herald::{IHerald, OutcomeTrait};
    use paved::ports::milestones::MilestonesPort;
    use paved::ports::purse::{IPurseDispatcher, IPurseDispatcherTrait, PursePort};
    use paved::ports::spoils::{
        ISpoilsDispatcher, ISpoilsDispatcherTrait, Spoils, SpoilsPort, SpoilsTrait,
    };
    use paved::ports::tutorial::{GamesPort, TutorialPort};
    pub use paved::purse::errors;
    use quiver_achievement::component::AchievementComponent;
    use quiver_quest::component::QuestComponent;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ClassHash, ContractAddress};

    // Local imports

    use super::{
        AchievementCobbles, AchievementProgress, AchievementTask, AchievementWindow, DAILY,
        IMissions, IMissionsCobbles, IMissionsLeague, IMissionsMilestones, IMissionsStory,
        MilestonePeriod, Progress, PvpProgress, QuestCobbles, QuestProgress, QuestSchedule,
        QuestTask, Record, Tutorial, WEEKLY,
    };

    // Components

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    // [Info] Quests and achievements (docs/architecture/quests.md): event mode, the internal layer
    // only, no view, driven by `MissionsComponent`. The indexer reads the definitions from
    // `QuestDefined` and `AchievementDefined`: TrackAll.
    component!(path: QuestComponent, storage: quest, event: QuestEvent);
    impl QuestInternalImpl = QuestComponent::InternalImpl<ContractState>;
    impl QuestTracking = quiver_quest::store::tracking::TrackAll<ContractState>;
    impl QuestHooks = paved::components::missions::hooks::QuestHooks<ContractState>;
    component!(path: AchievementComponent, storage: achievement, event: AchievementEvent);
    impl AchievementInternalImpl = AchievementComponent::InternalImpl<ContractState>;
    impl AchievementTracking = quiver_achievement::store::tracking::TrackAll<ContractState>;
    impl AchievementHooks = paved::components::missions::hooks::AchievementHooks<ContractState>;
    component!(path: MissionsComponent, storage: missions, event: MissionsEvent);
    impl MissionsInternalImpl = MissionsComponent::InternalImpl<ContractState>;
    component!(path: MilestoneComponent, storage: milestone, event: MilestoneEvent);
    impl MilestoneInternalImpl = MilestoneComponent::InternalImpl<ContractState>;
    component!(path: TutorialComponent, storage: tutorial, event: TutorialEvent);
    impl TutorialInternalImpl = TutorialComponent::InternalImpl<ContractState>;

    // Storage

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        quest: QuestComponent::Storage,
        #[substorage(v0)]
        achievement: AchievementComponent::Storage,
        /// `tutorial_claims`, `days`, `weeks`, `quest_cobbles`, `quest_lists`,
        /// `achievement_cobbles`, `pvp_days`, `pvp_weeks`, `league_groups`, `records`,
        /// `live`, `challenge_off`.
        #[substorage(v0)]
        missions: MissionsComponent::Storage,
        /// `periods`.
        #[substorage(v0)]
        milestone: MilestoneComponent::Storage,
        /// `tutorials`.
        #[substorage(v0)]
        tutorial: TutorialComponent::Storage,
        /// The purse the claims credit (`Account`); written once by the owner.
        purse: ContractAddress,
        /// The v1 `Rewards` a game's end granted on, retired with it (#1187): no longer read or
        /// written, kept declared so its name is never reused (`upgrades.md`).
        rewards: ContractAddress,
        /// The `Village` the tutorial reads (#1191); written once by the owner.
        village: ContractAddress,
    }

    // Events

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        QuestEvent: QuestComponent::Event,
        #[flat]
        AchievementEvent: AchievementComponent::Event,
        #[flat]
        MissionsEvent: MissionsComponent::Event,
        #[flat]
        MilestoneEvent: MilestoneComponent::Event,
        #[flat]
        TutorialEvent: TutorialComponent::Event,
        PurseSet: PurseSet,
        VillageSet: VillageSet,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PurseSet {
        pub purse: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct VillageSet {
        pub village: ContractAddress,
    }

    // Constructor

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    // Entry points: each one call to a component

    #[abi(embed_v0)]
    impl MissionsImpl of IMissions<ContractState> {
        fn define_quest(
            ref self: ContractState,
            quest_id: u32,
            schedule: QuestSchedule,
            tasks: Span<QuestTask>,
            conditions: Span<u32>,
        ) {
            self.missions.define_quest(quest_id, schedule, tasks, conditions);
        }

        fn retire_quest(ref self: ContractState, quest_id: u32) {
            self.missions.retire_quest(quest_id);
        }

        fn define_achievement(
            ref self: ContractState,
            achievement_id: u32,
            window: AchievementWindow,
            tasks: Span<AchievementTask>,
            points: u16,
        ) {
            self.missions.define_achievement(achievement_id, window, tasks, points);
        }

        fn retire_achievement(ref self: ContractState, achievement_id: u32) {
            self.missions.retire_achievement(achievement_id);
        }

        fn set_reporter(ref self: ContractState, reporter: ContractAddress, allowed: bool) {
            self.missions.set_reporter(reporter, allowed);
        }

        fn report(
            ref self: ContractState,
            player_id: felt252,
            quests: Span<QuestProgress>,
            achievements: Span<AchievementProgress>,
        ) {
            self.missions.report(player_id, quests, achievements);
        }

        fn claim_tutorial(ref self: ContractState) {
            self.missions.claim_tutorial();
        }

        fn is_reporter(self: @ContractState, reporter: ContractAddress) -> bool {
            self.missions.is_reporter(reporter)
        }

        fn tutorial_claimed(self: @ContractState, player_id: felt252) -> bool {
            self.missions.tutorial_claimed(player_id)
        }

        /// The wiring's setter (`docs/architecture/contracts-v2.md`, section 6).
        fn set_purse(ref self: ContractState, purse: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.purse.read().is_zero(), errors::PURSE_SET);
            assert(purse.is_non_zero(), errors::ZERO_PURSE);
            // [Effect] Set it for good
            self.purse.write(purse);
            self.emit(PurseSet { purse });
        }

        fn purse(self: @ContractState) -> ContractAddress {
            self.purse.read()
        }
    }

    #[abi(embed_v0)]
    impl MissionsCobblesImpl of IMissionsCobbles<ContractState> {
        fn set_quest_cobbles(ref self: ContractState, quest_id: u32, cobbles: u8) {
            self.missions.set_quest_cobbles(quest_id, cobbles);
        }

        fn set_achievement_cobbles(ref self: ContractState, achievement_id: u32, cobbles: u8) {
            self.missions.set_achievement_cobbles(achievement_id, cobbles);
        }

        fn claim_quest(ref self: ContractState, quest_id: u32, period: u64) {
            self.missions.claim_quest(quest_id, period);
        }

        fn claim_achievement(ref self: ContractState, achievement_id: u32) {
            self.missions.claim_achievement(achievement_id);
        }

        fn claim_daily_credit(ref self: ContractState, day: u64) {
            self.missions.claim_credit(DAILY, day);
        }

        fn claim_weekly_credit(ref self: ContractState, week: u64) {
            self.missions.claim_credit(WEEKLY, week);
        }

        fn spend_credit(ref self: ContractState, player_id: felt252, game_id: u32) {
            self.missions.spend_credit(player_id, game_id);
        }

        fn record(self: @ContractState, player_id: felt252) -> Record {
            self.missions.record(player_id)
        }

        fn day_progress(self: @ContractState, player_id: felt252, day: u64) -> Progress {
            self.missions.day_progress(player_id, day)
        }

        fn week_progress(self: @ContractState, player_id: felt252, week: u64) -> Progress {
            self.missions.week_progress(player_id, week)
        }

        fn quest_cobbles(self: @ContractState, quest_id: u32) -> QuestCobbles {
            self.missions.quest_cobbles(quest_id)
        }

        fn achievement_cobbles(self: @ContractState, achievement_id: u32) -> AchievementCobbles {
            self.missions.achievement_cobbles(achievement_id)
        }
    }

    #[abi(embed_v0)]
    impl MissionsMilestonesImpl of IMissionsMilestones<ContractState> {
        fn list_quest(ref self: ContractState, quest_id: u32) {
            self.missions.list_quest(quest_id);
        }

        fn claim_milestone(ref self: ContractState, kind: u8, period: u64, step: u8) {
            self.milestone.claim(kind, period, step);
        }

        fn claim_tutorial_step(ref self: ContractState, step: u8) {
            self.tutorial.claim(step);
        }

        fn tutorial(self: @ContractState, player_id: felt252) -> Tutorial {
            self.tutorial.tutorial(player_id)
        }

        fn milestones(
            self: @ContractState, player_id: felt252, kind: u8, period: u64,
        ) -> MilestonePeriod {
            self.milestone.period(player_id, kind, period)
        }

        fn set_challenge_off(ref self: ContractState, off: bool) {
            self.missions.set_challenge_off(off);
        }

        fn challenge_off(self: @ContractState) -> bool {
            self.missions.challenge_off()
        }

        /// The wiring's setter (`docs/architecture/contracts-v2.md`, section 6).
        fn set_village(ref self: ContractState, village: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.village.read().is_zero(), errors::VILLAGE_SET);
            assert(village.is_non_zero(), errors::ZERO_VILLAGE);
            // [Effect] Set it for good
            self.village.write(village);
            self.emit(VillageSet { village });
        }

        fn village(self: @ContractState) -> ContractAddress {
            self.village.read()
        }
    }

    #[abi(embed_v0)]
    impl MissionsStoryImpl of IMissionsStory<ContractState> {
        fn credit_story(
            ref self: ContractState,
            player_id: felt252,
            campaign_id: u8,
            level_id: u8,
            paid: u8,
            stars: u8,
        ) -> u32 {
            self.missions.credit_story(player_id, campaign_id, level_id, paid, stars)
        }
    }

    /// The `Herald` port's remote side (#1190): a game over's report, one packed felt. An attack's
    /// (`MODE_ATTACK`, from `Matchmaker`) counts the PvP missions: the PvP day and week sums
    /// (`PvpProgress`) and quiver's `QuestProgressed` for tasks 19 to 22.
    #[abi(embed_v0)]
    impl MissionsHeraldImpl of IHerald<ContractState> {
        fn report_outcome(
            ref self: ContractState, player_id: felt252, outcome: felt252, rival_id: felt252,
        ) {
            self.missions.herald(player_id, OutcomeTrait::unpack(outcome), rival_id);
        }
    }

    #[abi(embed_v0)]
    impl MissionsLeagueImpl of IMissionsLeague<ContractState> {
        fn credit_league(
            ref self: ContractState,
            player_id: felt252,
            kind: u8,
            league: u8,
            season: u32,
            cobbles: u8,
        ) -> u64 {
            self.missions.credit_league(player_id, kind, league, season, cobbles)
        }

        fn report_league(ref self: ContractState, player_id: felt252, league: u8) {
            self.missions.report_league(player_id, league);
        }

        fn league_groups(self: @ContractState, player_id: felt252) -> u8 {
            self.missions.league_groups(player_id)
        }

        fn pvp_progress(
            self: @ContractState, player_id: felt252, kind: u8, period: u64,
        ) -> PvpProgress {
            self.missions.pvp_progress(player_id, kind, period)
        }
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        /// Replaces the class, keeping the storage (OpenZeppelin's `Upgraded`). The owner only.
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    // Ports

    /// The owner, and quiver's reporters: `set_reporter` writes both of quiver's allowlists
    /// together, so the quests' one stands for both (one read).
    impl AccessLocal of AccessPort<ContractState> {
        #[inline(always)]
        fn owner(self: @ContractState) -> ContractAddress {
            self.ownable.owner.read()
        }

        #[inline(always)]
        fn assert_owner(self: @ContractState) {
            self.ownable.assert_only_owner();
        }

        #[inline(always)]
        fn assert_reporter(self: @ContractState, caller: ContractAddress) {
            self.quest.assert_reporter(caller);
        }
    }

    /// The purse the owner wired (`set_purse`, `Account`): one call per claim, its address read
    /// once. A game over makes none (its XP is the record's).
    impl PurseRemote of PursePort<ContractState> {
        fn credit(ref self: ContractState, player_id: felt252, cobbles: u32) -> u64 {
            let purse = self.purse.read();
            assert(purse.is_non_zero(), errors::NO_PURSE);
            IPurseDispatcher { contract_address: purse }.credit(player_id, cobbles)
        }

        fn spend(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            let purse = self.purse.read();
            assert(purse.is_non_zero(), errors::NO_PURSE);
            IPurseDispatcher { contract_address: purse }.spend_cobbles(player_id, cobbles, reason)
        }
    }

    /// The quests done of a period (#1191): `MissionsComponent`'s reports count them in
    /// `MilestoneComponent`, a sibling.
    impl MilestonesLocal of MilestonesPort<ContractState> {
        fn add_done(ref self: ContractState, player_id: felt252, kind: u8, period: u64, count: u8) {
            self.milestone.add_done(player_id, kind, period, count);
        }
    }

    /// The tutorial's steps told by the reports and the milestones (#1191): `TutorialComponent`,
    /// a sibling.
    impl TutorialLocal of TutorialPort<ContractState> {
        fn reach(ref self: ContractState, player_id: felt252, steps: u8) {
            self.tutorial.reach(player_id, steps);
        }
    }

    /// The lifetime games the tutorial's step 2 reads: `MissionsComponent`'s record.
    impl GamesLocal of GamesPort<ContractState> {
        fn games(self: @ContractState, player_id: felt252) -> u32 {
            self.missions.record(player_id).games.into()
        }
    }

    /// The tutorial's facts (#1191): `Village`'s and `Account`'s, each by a view (`IFacts`);
    /// `Account`'s with the claim's credit, the purse's address read once for both calls.
    impl FactsRemote of FactsPort<ContractState> {
        fn village_facts(self: @ContractState, player_id: felt252) -> u32 {
            let village = self.village.read();
            assert(village.is_non_zero(), errors::NO_VILLAGE);
            IFactsDispatcher { contract_address: village }.facts(player_id)
        }

        fn account_facts_credit(
            ref self: ContractState, player_id: felt252, cobbles: u32,
        ) -> (u64, u32) {
            let account = self.purse.read();
            assert(account.is_non_zero(), errors::NO_PURSE);
            let facts = IFactsDispatcher { contract_address: account }.facts(player_id);
            let balance = IPurseDispatcher { contract_address: account }.credit(player_id, cobbles);
            (balance, facts)
        }
    }

    /// A Story run's spoils (#1185): its stars' cobbles and XP, one call to the purse's `Account`
    /// (`ISpoils::grant`, `Missions` a reporter there).
    impl SpoilsRemote of SpoilsPort<ContractState> {
        fn grant(ref self: ContractState, player_id: felt252, spoils: Spoils) -> u64 {
            let purse = self.purse.read();
            assert(purse.is_non_zero(), errors::NO_PURSE);
            ISpoilsDispatcher { contract_address: purse }.grant(player_id, spoils.pack())
        }
    }
}
