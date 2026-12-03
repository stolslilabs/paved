//! Missions component (#1181, A3; in `Missions` since #1182, A4): the quests and achievements
//! (D-24, P-51 ruling 3, D-25; `docs/architecture/quests.md`, `cobbles-v1.md`, part 1). Named apart
//! from quiver's `QuestComponent`, which it drives.
//!
//! - **The definitions and the progress** are quiver's (`QuestComponent` and
//!   `AchievementComponent`, embedded by the contract, reached as dependencies): the owner defines
//!   and retires, the allowlisted reporters report (`report`, `report_pvp`, `report_league`).
//! - **The ledger** that proves the claims: each paid game over adds its sums to the player's day
//!   and week (`days`, `weeks`), each PvP settlement to its PvP day and week (`pvp_days`,
//!   `pvp_weeks`), and every game over to the lifetime counts of the player's record (`records`).
//! - **The claims**: the cobbles of a quest or an achievement, the free-game credit of a day's or
//!   a week's quests, spent by a reporter for a free game, and the cobbles the reporters credit
//!   (a Story star, a season's reward, a village reward taken as Cobbles). The cobbles are the
//!   purse's: one call through the `Purse` port per claim (remote in `Missions`, local where the
//!   purse is a sibling component). A Story star's cobbles and XP go to `Account` in one grant
//!   (`Spoils` port, #1185): the XP is `Account`'s, with the purse.
//! - **The milestones and the tutorial** (#1191, B7; `paved::missions::milestones`,
//!   `paved::missions::tutorial`): a period's milestones pay once the quests done in it reach
//!   their count, counted at the claim from the ledger the reports already write (the listed
//!   quests, `list_quest`); a tutorial step pays once the steps up to it are completed, its facts
//!   read where they live (`Facts` port) at the first claim that needs them. Without the
//!   `Challenge` (`challenge_off`), a week's credit pays the bonus Cobbles instead of a free game.

#[starknet::component]
pub mod MissionsComponent {
    use paved::constants;
    use paved::level::curve::{STAR_XP, XP_STORY};
    use paved::matchmaker::leagues::{LEAGUE_GROUPS, groups_of};
    use paved::missions::milestones::{BONUS_COBBLES, milestone, milestone_bit, milestone_refusal};
    use paved::missions::packing::{
        AchievementCobblesPacking, ProgressPacking, ProgressTrait, PvpProgressPacking,
        PvpProgressTrait, QuestCobblesPacking, QuestCobblesTrait, RecordPacking, RecordTrait,
        list_ids, list_word,
    };
    use paved::missions::rules::{
        ACHIEVEMENT_COBBLES_MAX, ACHIEVEMENT_COBBLES_MIN, CLAIM_ACHIEVEMENT, CLAIM_QUEST,
        CLAIM_SEASON, CLAIM_STORY, DAY, MAX_ACHIEVEMENT_TOTAL, MAX_COBBLE_ID, MAX_QUEST_TOTAL,
        QUEST_COBBLES_MAX, QUEST_COBBLES_MIN, STAR_COBBLES, WEEKLY, assert_tasks, bit, is_pvp_task,
        schedule_kind, week_of,
    };
    use paved::missions::tutorial::{
        ACCOUNT_STEPS, STEP_ATTACK, STEP_CHALLENGE, STEP_MILESTONE, STEP_WIN, Tutorial,
        TutorialPacking, VILLAGE_STEPS, errors as tutorial_errors, needed, refusal, step_bit,
        step_cobbles, steps_of,
    };
    use paved::ports::access::AccessPort;
    use paved::ports::facts::FactsPort;
    use paved::ports::herald::{
        FLAG_THREE_STARS, FLAG_UNCOUNTED, FLAG_WON, MODE_ATTACK, MODE_CHALLENGE, Outcome,
    };
    use paved::ports::purse::PursePort;
    use paved::ports::spoils::{Spoils as RunSpoils, SpoilsPort};
    use paved::purse::errors;
    use paved::quests::{achievement_entries, decode, is_free, quest_entries};
    use paved::systems::missions::{AchievementCobbles, Progress, PvpProgress, QuestCobbles, Record};
    use quiver_achievement::component::AchievementComponent;
    use quiver_achievement::component::AchievementComponent::InternalTrait as AchievementInternalTrait;
    use quiver_achievement::store::AchievementTracking;
    use quiver_achievement::types::batch::TaskProgress as AchievementProgress;
    use quiver_achievement::types::task::AchievementTask;
    use quiver_achievement::types::window::AchievementWindow;
    use quiver_quest::component::QuestComponent;
    use quiver_quest::component::QuestComponent::InternalTrait as QuestInternalTrait;
    use quiver_quest::store::QuestTracking;
    use quiver_quest::types::batch::TaskProgress as QuestProgress;
    use quiver_quest::types::mode::Mode as QuestMode;
    use quiver_quest::types::schedule::QuestSchedule;
    use quiver_quest::types::task::QuestTask;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};

    #[storage]
    pub struct Storage {
        /// Whether a player has claimed the tutorial achievement (one slot per player).
        pub tutorial_claims: Map<felt252, bool>,
        /// Cobbles v1 (P-61, appended, P-42). The sums of a player's paid game overs per day
        /// number, its claimed quests and credit (`paved::systems::missions::Progress`); written by
        /// `report`, `claim_quest` and `claim_daily_credit`.
        pub days: Map<(felt252, u64), Progress>,
        /// The same per week number (`paved::missions::rules::week_of`); written by `report`,
        /// `claim_quest` and `claim_weekly_credit`.
        pub weeks: Map<(felt252, u64), Progress>,
        /// The cobbles of a quest, with its schedule and task copied
        /// (`paved::systems::missions::QuestCobbles`); written by `set_quest_cobbles` and
        /// `retire_quest`.
        pub quest_cobbles: Map<u32, QuestCobbles>,
        /// The quests with cobbles of each kind (`DAILY`, `WEEKLY`): up to 15 ids in one slot
        /// (`paved::missions::packing::list_ids`); written by `set_quest_cobbles` and
        /// `retire_quest`.
        pub quest_lists: Map<u8, felt252>,
        /// The cobbles of an achievement, with its task copied
        /// (`paved::systems::missions::AchievementCobbles`); written by `set_achievement_cobbles`
        /// and `retire_achievement`.
        pub achievement_cobbles: Map<u32, AchievementCobbles>,
        /// #644 (appended, P-42). The sums of a player's PvP settlements per day number, and its
        /// claimed PvP missions (`paved::systems::missions::PvpProgress`); written by `report_pvp`
        /// and `claim_quest`.
        pub pvp_days: Map<(felt252, u64), PvpProgress>,
        /// The same per week number.
        pub pvp_weeks: Map<(felt252, u64), PvpProgress>,
        /// #917 (appended, P-42). The most groups a player has reached in a lifetime, 0 to 8: the
        /// count of task 23, the lifetime league missions; written by `report_league`.
        pub league_groups: Map<felt252, u8>,
        /// #1182 (A4). A player's lifetime counts, credits and claimed achievements
        /// (`paved::systems::missions::Record`; the cobbles and the XP are the purse's); written by
        /// `report`, `claim_achievement`, the credits' claims and `spend_credit`.
        pub records: Map<felt252, Record>,
        /// #1191 (B7). A player's tutorial: the steps claimed and the steps known completed
        /// (`paved::missions::tutorial::Tutorial`); written by `claim_tutorial_step`, and once each
        /// by an attack's report (steps 3, 4) and a claim of the day's milestone (step 7).
        pub tutorials: Map<felt252, Tutorial>,
        /// #1191 (B7). The deployment has no `Challenge`: a week's credit pays the bonus Cobbles,
        /// a day's has none, and the PvP weeklies count for it. Written by `set_challenge_off`.
        pub challenge_off: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        QuestCobblesSet: QuestCobblesSet,
        AchievementCobblesSet: AchievementCobblesSet,
        CobblesClaimed: CobblesClaimed,
        CreditClaimed: CreditClaimed,
        CreditSpent: CreditSpent,
        QuestListed: QuestListed,
        MilestoneClaimed: MilestoneClaimed,
        TutorialStepClaimed: TutorialStepClaimed,
        BonusClaimed: BonusClaimed,
        ChallengeOffSet: ChallengeOffSet,
    }

    /// A quest listed for its period's milestones and credit with no cobbles of its own (#1191):
    /// `kind` 1 daily, 2 weekly. Removed as one with cobbles is (`QuestCobblesSet`, `cobbles` 0).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct QuestListed {
        #[key]
        pub quest_id: u32,
        pub kind: u8,
    }

    /// A milestone of a day (`kind` 1) or a week (2) claimed: `step` 0 or 1; `balance`, the
    /// player's cobbles after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MilestoneClaimed {
        #[key]
        pub player_id: felt252,
        pub kind: u8,
        pub period: u64,
        pub step: u8,
        pub cobbles: u32,
        pub balance: u64,
    }

    /// A step of the tutorial claimed (1 to 8).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TutorialStepClaimed {
        #[key]
        pub player_id: felt252,
        pub step: u8,
        pub cobbles: u32,
        pub balance: u64,
    }

    /// A week's bonus Cobbles claimed in place of its free-game credit (no `Challenge`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct BonusClaimed {
        #[key]
        pub player_id: felt252,
        pub period: u64,
        pub cobbles: u32,
        pub balance: u64,
    }

    /// The owner's flag of a deployment with no `Challenge`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ChallengeOffSet {
        pub off: bool,
    }

    /// The cobbles of a quest set by the owner, or removed (`cobbles` 0, also on `retire_quest`);
    /// `kind` 1 daily, 2 weekly (0 when removed from a quest that had none).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct QuestCobblesSet {
        #[key]
        pub quest_id: u32,
        pub cobbles: u8,
        pub kind: u8,
    }

    /// The cobbles of an achievement set by the owner, or removed (`cobbles` 0, also on
    /// `retire_achievement`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AchievementCobblesSet {
        #[key]
        pub achievement_id: u32,
        pub cobbles: u8,
    }

    /// A player's claim of cobbles: `kind` 1 a quest (`period`: its day or week number), 2 an
    /// achievement (`period` 0), 3 a star of a Story level (`id` `(campaign_id << 8) | level_id`,
    /// `period` the star, 1 to 3), 4 a league's bonus and 5 a season's reward (#644: `id` the
    /// league, `period` the season), 6 a village reward taken as Cobbles (#642: `id` 0, `period`
    /// the reward's index); `balance`, the player's cobbles after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CobblesClaimed {
        #[key]
        pub player_id: felt252,
        pub kind: u8,
        pub id: u32,
        pub period: u64,
        pub cobbles: u8,
        pub balance: u64,
    }

    /// A player's claim of a free-game credit: `kind` 1 a day, 2 a week; `credits`, the player's
    /// credits after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CreditClaimed {
        #[key]
        pub player_id: felt252,
        pub kind: u8,
        pub period: u64,
        pub credits: u16,
    }

    /// A credit spent on the free game `game_id`; `credits`, the player's credits after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CreditSpent {
        #[key]
        pub player_id: felt252,
        pub game_id: u32,
        pub credits: u16,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Quest: QuestComponent::HasComponent<TContractState>,
        +QuestComponent::QuestHooksTrait<TContractState>,
        +QuestTracking<TContractState>,
        impl Achievement: AchievementComponent::HasComponent<TContractState>,
        +AchievementComponent::AchievementHooksTrait<TContractState>,
        +AchievementTracking<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Purse: PursePort<TContractState>,
        impl Spoils: SpoilsPort<TContractState>,
        impl Facts: FactsPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        // Definitions (`IMissions`)

        /// Defines a quest, owner only; a recurring quest rolls over at 00:00 UTC.
        #[inline(always)]
        fn define_quest(
            ref self: ComponentState<TContractState>,
            quest_id: u32,
            schedule: QuestSchedule,
            tasks: Span<QuestTask>,
            conditions: Span<u32>,
        ) {
            // [Check] Caller is the owner
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            // [Check] A recurring quest rolls over at 00:00 UTC, where the day id does
            if schedule.interval != 0 {
                assert(schedule.start % 86400 == 0, errors::MISALIGNED_QUEST);
            }
            // [Check] Every task total is positive and every task id appears once
            let mut totals: Array<(u32, u32)> = array![];
            for task in tasks {
                totals.append((*task.task_id, *task.total));
            }
            assert_tasks(totals.span());
            // [Effect] Define the quest
            let mut quest = Quest::get_component_mut(ref contract);
            quest.define(quest_id, schedule, tasks, conditions);
        }

        #[inline(always)]
        fn retire_quest(ref self: ComponentState<TContractState>, quest_id: u32) {
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            let mut quest = Quest::get_component_mut(ref contract);
            quest.retire(quest_id);
            // [Effect] A retired quest has no cobbles and is not listed (cobbles v1, 3.2)
            if self.quest_cobbles.read(quest_id).kind != 0 {
                self.clear_quest_cobbles(quest_id);
            }
        }

        #[inline(always)]
        fn define_achievement(
            ref self: ComponentState<TContractState>,
            achievement_id: u32,
            window: AchievementWindow,
            tasks: Span<AchievementTask>,
            points: u16,
        ) {
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            // [Check] Every task total is positive and every task id appears once
            let mut totals: Array<(u32, u32)> = array![];
            for task in tasks {
                totals.append((*task.task_id, *task.total));
            }
            assert_tasks(totals.span());
            let mut achievement = Achievement::get_component_mut(ref contract);
            achievement.define(achievement_id, window, tasks, points);
        }

        #[inline(always)]
        fn retire_achievement(ref self: ComponentState<TContractState>, achievement_id: u32) {
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            let mut achievement = Achievement::get_component_mut(ref contract);
            achievement.retire(achievement_id);
            // [Effect] A retired achievement has no cobbles (cobbles v1, 3.2)
            if self.achievement_cobbles.read(achievement_id).cobbles != 0 {
                self.achievement_cobbles.write(achievement_id, Default::default());
                self.emit(AchievementCobblesSet { achievement_id, cobbles: 0 });
            }
        }

        /// Allows or revokes a reporter, in both of quiver's components: owner only.
        #[inline(always)]
        fn set_reporter(
            ref self: ComponentState<TContractState>, reporter: ContractAddress, allowed: bool,
        ) {
            // [Check] Caller is the owner
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            // [Effect] The same allowlist in both components
            let mut quest = Quest::get_component_mut(ref contract);
            quest.set_reporter(reporter, allowed);
            let mut achievement = Achievement::get_component_mut(ref contract);
            achievement.set_reporter(reporter, allowed);
        }

        /// The progress of `player_id`, from an allowlisted reporter only.
        #[inline(always)]
        fn report(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            quests: Span<QuestProgress>,
            achievements: Span<AchievementProgress>,
        ) {
            // [Check] Caller is a reporter. `set_reporter` is the only writer of both components'
            // allowlists and writes them together, so the quests' one stands for both (one read).
            // The contract's state is built once, and quiver's components taken from it
            let contract = self.get_contract();
            Access::assert_reporter(contract, get_caller_address());
            self.progress(player_id, quests, achievements);
        }

        /// A game over's progress, for the player the reporter names: quiver's, then the ledger.
        /// The caller has checked the reporter.
        fn progress(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            quests: Span<QuestProgress>,
            achievements: Span<AchievementProgress>,
        ) {
            // [Effect] The progress, for the player the reporter names
            let mut contract = self.get_contract_mut();
            let mut quest = Quest::get_component_mut(ref contract);
            quest.progress_many(player_id, quests, QuestMode::Event);
            let mut achievement = Achievement::get_component_mut(ref contract);
            achievement.progress_many(player_id, achievements);
            // [Effect] The ledger (cobbles v1, 1.2): the quest entries, which a free game does not
            // report, to the day and the week the report is made in; the achievement entries to
            // the lifetime counts. Before week 0 there is no week to write.
            let time = get_block_timestamp();
            if quests.len() != 0 {
                let key = (player_id, time / DAY);
                let mut day = self.days.read(key);
                day.add(quests);
                self.days.write(key, day);
                if let Option::Some(week) = week_of(time) {
                    let key = (player_id, week);
                    let mut week = self.weeks.read(key);
                    week.add(quests);
                    self.weeks.write(key, week);
                }
            }
            if achievements.len() != 0 {
                let mut record = self.records.read(player_id);
                record.add(achievements);
                self.records.write(player_id, record);
            }
        }

        /// The caller's claim of the tutorial achievement (task 10, First Stone), once.
        #[inline(always)]
        fn claim_tutorial(ref self: ComponentState<TContractState>) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] Once per player: a later claim does nothing
            if self.tutorial_claims.read(player_id) {
                return;
            }
            // [Effect] Claimed, then First Stone's task
            self.tutorial_claims.write(player_id, true);
            let mut achievement = get_dep_component_mut!(ref self, Achievement);
            achievement.progress(player_id, constants::TASK_TUTORIAL_FINISHED, 1);
        }

        #[inline(always)]
        fn is_reporter(self: @ComponentState<TContractState>, reporter: ContractAddress) -> bool {
            // quiver's `StoreTrait` by its path: its `set_reporter` and the component's
            // `InternalTrait`'s share a name
            let quest = get_dep_component!(self, Quest);
            quiver_quest::store::StoreTrait::get_reporter(quest, reporter).allowed
        }

        #[inline(always)]
        fn tutorial_claimed(self: @ComponentState<TContractState>, player_id: felt252) -> bool {
            self.tutorial_claims.read(player_id)
        }

        // Cobbles v1, part 1 (`IMissionsCobbles`)

        /// Sets the cobbles of a defined, live quest, owner only: 5 to 15, or 0 to remove them.
        #[inline(always)]
        fn set_quest_cobbles(ref self: ComponentState<TContractState>, quest_id: u32, cobbles: u8) {
            // [Check] The owner, an id of the claim bitmaps
            Access::assert_owner(self.get_contract());
            assert(quest_id != 0 && quest_id <= MAX_COBBLE_ID, errors::INVALID_ID);
            // [Effect] 0 removes the cobbles
            if cobbles == 0 {
                self.clear_quest_cobbles(quest_id);
                return;
            }
            assert(
                cobbles >= QUEST_COBBLES_MIN && cobbles <= QUEST_COBBLES_MAX,
                errors::INVALID_COBBLES,
            );
            let kind = self.list(quest_id, cobbles);
            self.emit(QuestCobblesSet { quest_id, cobbles, kind });
        }

        /// Lists a defined, live quest for its period's milestones and credit, with no cobbles of
        /// its own (#1191: a quest pays nothing itself), owner only; the checks of
        /// `set_quest_cobbles`.
        #[inline(always)]
        fn list_quest(ref self: ComponentState<TContractState>, quest_id: u32) {
            Access::assert_owner(self.get_contract());
            assert(quest_id != 0 && quest_id <= MAX_COBBLE_ID, errors::INVALID_ID);
            let kind = self.list(quest_id, 0);
            self.emit(QuestListed { quest_id, kind });
        }

        /// The copy of a quest's definition with `cobbles`, and its id in its kind's list: a
        /// defined, live quest of one task the ledger sums, daily or weekly. Returns its kind.
        fn list(ref self: ComponentState<TContractState>, quest_id: u32, cobbles: u8) -> u8 {
            // [Check] A defined, live quest of one task the ledger sums, daily or weekly
            let contract = self.get_contract();
            let quest = Quest::get_component(contract);
            let (head, tasks, conditions) = quest.definition(quest_id);
            assert(!head.retired, errors::RETIRED);
            assert(tasks.len() == 1, errors::ONE_TASK);
            let task = *tasks.at(0);
            assert(
                (task.task_id >= 1 && task.task_id <= 4) || is_pvp_task(task.task_id),
                errors::TASK_NOT_COUNTED,
            );
            // [Check] Reachable by a saturated sum: the day and week sums of tasks 1, 2, 4 and 19
            // to 22 are `u16`, the points' `u32`
            assert(
                task.task_id == constants::TASK_POINTS || task.total <= MAX_QUEST_TOTAL,
                errors::TOTAL_TOO_HIGH,
            );
            // [Check] No prerequisite: the claim reads the ledger only and could not check one
            assert(conditions.len() == 0, errors::CONDITIONED);
            let kind = schedule_kind(head.schedule);
            assert(kind != 0, errors::INVALID_SCHEDULE);
            // [Effect] The copy, and the id in its kind's list
            let entry = QuestCobbles {
                cobbles,
                kind,
                task: task.task_id,
                total: task.total,
                start: head.schedule.start,
                interval: head.schedule.interval,
            };
            self.quest_cobbles.write(quest_id, entry);
            let mut ids = list_ids(self.quest_lists.read(kind));
            let mut listed = false;
            let listed_ids = ids.span();
            for id in listed_ids {
                if *id == quest_id {
                    listed = true;
                }
            }
            if !listed {
                ids.append(quest_id);
                self.quest_lists.write(kind, list_word(ids.span()));
            }
            kind
        }

        /// Sets the cobbles of a defined, live achievement, owner only: 10 to 90, or 0 to remove
        /// them.
        #[inline(always)]
        fn set_achievement_cobbles(
            ref self: ComponentState<TContractState>, achievement_id: u32, cobbles: u8,
        ) {
            // [Check] The owner, an id of the claim bitmap
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            assert(achievement_id != 0 && achievement_id <= MAX_COBBLE_ID, errors::INVALID_ID);
            // [Effect] 0 removes the cobbles
            if cobbles == 0 {
                self.achievement_cobbles.write(achievement_id, Default::default());
                self.emit(AchievementCobblesSet { achievement_id, cobbles: 0 });
                return;
            }
            assert(
                cobbles >= ACHIEVEMENT_COBBLES_MIN && cobbles <= ACHIEVEMENT_COBBLES_MAX,
                errors::INVALID_COBBLES,
            );
            // [Check] A defined, live achievement of one task counted on chain, reachable by a
            // saturated count, with no window (the ledger counts for all time)
            let achievement = Achievement::get_component(@contract);
            let (head, tasks) = achievement.definition(achievement_id);
            assert(!head.retired, errors::RETIRED);
            assert(tasks.len() == 1, errors::ONE_TASK);
            let task = *tasks.at(0);
            let counted = task.task_id == constants::TASK_GAME_FINISHED
                || task.task_id == constants::TASK_FOREST_SCORED
                || task.task_id == constants::TASK_WONDER_SCORED
                || task.task_id == constants::TASK_BIG_STRUCTURE
                || task.task_id == constants::TASK_HIGH_SCORE
                || task.task_id == constants::TASK_TUTORIAL_FINISHED
                || task.task_id == constants::TASK_LEAGUE_REACHED;
            assert(counted, errors::TASK_NOT_COUNTED);
            assert(task.total <= MAX_ACHIEVEMENT_TOTAL, errors::TOTAL_TOO_HIGH);
            assert(
                task.task_id != constants::TASK_LEAGUE_REACHED
                    || task.total <= LEAGUE_GROUPS.into(),
                errors::TOTAL_TOO_HIGH,
            );
            assert(head.window.start == 0 && head.window.end == 0, errors::WINDOWED);
            // [Effect] The copy
            self
                .achievement_cobbles
                .write(
                    achievement_id,
                    AchievementCobbles { cobbles, task: task.task_id, total: task.total },
                );
            self.emit(AchievementCobblesSet { achievement_id, cobbles });
        }

        /// The caller claims the cobbles of a quest for `period`, once.
        #[inline(always)]
        fn claim_quest(ref self: ComponentState<TContractState>, quest_id: u32, period: u64) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] The quest has cobbles, and is live in that period
            let entry = self.quest_cobbles.read(quest_id);
            assert(entry.cobbles != 0, errors::NO_COBBLES);
            assert(entry.is_active(entry.period_start(period)), errors::NOT_LIVE);
            // [Check] Completed in that period, and not claimed yet
            let key = (player_id, period);
            if is_pvp_task(entry.task) {
                self.claim_pvp_quest(player_id, quest_id, period, entry);
                return;
            }
            let mut progress = if entry.kind == WEEKLY {
                self.weeks.read(key)
            } else {
                self.days.read(key)
            };
            assert(progress.count(entry.task) >= entry.total, errors::NOT_COMPLETED);
            let flag = bit(quest_id);
            assert(progress.claimed & flag == 0, errors::CLAIMED);
            // [Effect] Claimed in the same write, then the cobbles
            progress.claimed = progress.claimed | flag;
            if entry.kind == WEEKLY {
                self.weeks.write(key, progress);
            } else {
                self.days.write(key, progress);
            }
            self.credit_quest(player_id, quest_id, period, entry.cobbles);
        }

        /// The caller claims the cobbles of an achievement, once.
        #[inline(always)]
        fn claim_achievement(ref self: ComponentState<TContractState>, achievement_id: u32) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] The achievement has cobbles
            let entry = self.achievement_cobbles.read(achievement_id);
            assert(entry.cobbles != 0, errors::NO_COBBLES);
            // [Check] Its count reaches the total, and it is not claimed yet
            let mut record = self.records.read(player_id);
            let count: u32 = if entry.task == constants::TASK_TUTORIAL_FINISHED {
                if self.tutorial_claims.read(player_id) {
                    1
                } else {
                    0
                }
            } else if entry.task == constants::TASK_LEAGUE_REACHED {
                self.league_groups.read(player_id).into()
            } else {
                record.count(entry.task)
            };
            assert(count >= entry.total, errors::NOT_COMPLETED);
            let flag = bit(achievement_id);
            assert(record.achievements_claimed & flag == 0, errors::CLAIMED);
            // [Effect] Claimed
            record.achievements_claimed = record.achievements_claimed | flag;
            self.records.write(player_id, record);
            // [Interaction] The cobbles, to the purse
            let mut contract = self.get_contract_mut();
            let balance = Purse::credit(ref contract, player_id, entry.cobbles.into());
            self
                .emit(
                    CobblesClaimed {
                        player_id,
                        kind: CLAIM_ACHIEVEMENT,
                        id: achievement_id,
                        period: 0,
                        cobbles: entry.cobbles,
                        balance,
                    },
                );
        }

        /// The caller's credit of a day (`DAILY`) or a week (`WEEKLY`): every quest of that kind's
        /// list live in the period is completed in it, at least one is live, and the credit is not
        /// claimed yet. Without the `Challenge` (#1191), a week's pays the bonus Cobbles and counts
        /// the PvP weeklies, and a day's has none.
        fn claim_credit(ref self: ComponentState<TContractState>, kind: u8, period: u64) {
            let player_id: felt252 = get_caller_address().into();
            let off = self.challenge_off.read();
            assert(!off || kind == WEEKLY, errors::NO_LIVE_QUEST);
            let key = (player_id, period);
            let mut progress = if kind == WEEKLY {
                self.weeks.read(key)
            } else {
                self.days.read(key)
            };
            // [Check] Not claimed yet
            assert(!progress.credit, errors::CREDIT_CLAIMED);
            // [Check] Every live quest of the list completed, at least one live. A PvP mission is
            // not part of a free game's credit: it never depends on PvP (#644)
            let (live, done) = self.count_done(player_id, kind, period, @progress, off);
            assert(live != 0, errors::NO_LIVE_QUEST);
            assert(done == live, errors::NOT_COMPLETED);
            // [Effect] Claimed, then the credit
            progress.credit = true;
            if kind == WEEKLY {
                self.weeks.write(key, progress);
            } else {
                self.days.write(key, progress);
            }
            if off {
                // [Interaction] The bonus Cobbles, to the purse
                let mut contract = self.get_contract_mut();
                let balance = Purse::credit(ref contract, player_id, BONUS_COBBLES);
                self.emit(BonusClaimed { player_id, period, cobbles: BONUS_COBBLES, balance });
                return;
            }
            let mut record = self.records.read(player_id);
            record.credits += 1;
            self.records.write(player_id, record);
            self.emit(CreditClaimed { player_id, kind, period, credits: record.credits });
        }

        /// The caller claims milestone `step` of its day (`DAILY`) or week (`WEEKLY`) `period`,
        /// once: the listed quests done in it reach the milestone's count (#1191).
        fn claim_milestone(
            ref self: ComponentState<TContractState>, kind: u8, period: u64, step: u8,
        ) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] A milestone, not claimed, reached: game-core's order
            let key = (player_id, period);
            let mut progress = if kind == WEEKLY {
                self.weeks.read(key)
            } else {
                self.days.read(key)
            };
            let (_, done) = self.count_done(player_id, kind, period, @progress, true);
            let refused = milestone_refusal(kind, step, done, progress.milestones);
            assert(refused == 0, refused);
            let (_, cobbles) = milestone(kind, step).unwrap();
            let flag = milestone_bit(step);
            // [Effect] Claimed in the same write; a day's milestone is the tutorial's step 7
            progress.milestones = progress.milestones | flag;
            if kind == WEEKLY {
                self.weeks.write(key, progress);
            } else {
                self.days.write(key, progress);
                self.reach_steps(player_id, STEP_MILESTONE);
            }
            // [Interaction] The cobbles, to the purse
            let mut contract = self.get_contract_mut();
            let balance = Purse::credit(ref contract, player_id, cobbles);
            self.emit(MilestoneClaimed { player_id, kind, period, step, cobbles, balance });
        }

        /// The quests of `kind`'s list live in `period` and how many are done in it, from the
        /// period's `progress` and, with `pvp`, its PvP sums (read once, when a PvP quest is live).
        fn count_done(
            self: @ComponentState<TContractState>,
            player_id: felt252,
            kind: u8,
            period: u64,
            progress: @Progress,
            pvp: bool,
        ) -> (u32, u32) {
            let mut live: u32 = 0;
            let mut done: u32 = 0;
            let mut pvp_progress: Option<PvpProgress> = Option::None;
            for id in list_ids(self.quest_lists.read(kind)) {
                let entry = self.quest_cobbles.read(id);
                if !entry.is_active(entry.period_start(period)) {
                    continue;
                }
                let count = if is_pvp_task(entry.task) {
                    if !pvp {
                        continue;
                    }
                    let sums = match pvp_progress {
                        Option::Some(sums) => sums,
                        Option::None => {
                            let sums = self.pvp_progress(player_id, kind, period);
                            pvp_progress = Option::Some(sums);
                            sums
                        },
                    };
                    sums.count(entry.task)
                } else {
                    progress.count(entry.task)
                };
                live += 1;
                if count >= entry.total {
                    done += 1;
                }
            }
            (live, done)
        }

        /// The caller claims step `step` (1 to 8) of the tutorial, once: steps 1 to `step` are
        /// completed (#1191). The facts it does not know yet are read where they live: `Village`
        /// (a view) and `Account` (with the credit, `credit_facts`); at most two calls.
        fn claim_tutorial_step(ref self: ComponentState<TContractState>, step: u8) {
            let player_id: felt252 = get_caller_address().into();
            let mut tutorial = self.tutorials.read(player_id);
            let cobbles = step_cobbles(step).expect(tutorial_errors::NO_STEP);
            // [Check] Not claimed (the refusal below says it in its order)
            let flag = step_bit(step);
            let claimed = tutorial.claimed;
            assert(claimed & flag == 0, refusal(step, tutorial.reached, claimed));
            // [Check] The facts the claim needs and the slot does not hold: the local ones, then
            // `Village`'s
            let need = needed(step);
            if need & STEP_CHALLENGE & ~tutorial.reached != 0
                && self.records.read(player_id).games != 0 {
                tutorial.reached = tutorial.reached | STEP_CHALLENGE;
            }
            if need & VILLAGE_STEPS & ~tutorial.reached != 0 {
                let facts = Facts::village_facts(self.get_contract(), player_id);
                tutorial.reached = tutorial.reached | steps_of(facts);
            }
            let ask_account = need & ACCOUNT_STEPS & ~tutorial.reached != 0;
            // [Effect] Claimed, before the call
            tutorial.claimed = claimed | flag;
            self.tutorials.write(player_id, tutorial);
            // [Interaction] The cobbles, to the purse, with `Account`'s facts when it holds one the
            // claim needs; then the check, which reverts the whole claim
            let mut contract = self.get_contract_mut();
            let balance = if ask_account {
                let (balance, facts) = Facts::credit_facts(ref contract, player_id, cobbles);
                tutorial.reached = tutorial.reached | steps_of(facts);
                self.tutorials.write(player_id, tutorial);
                balance
            } else {
                Purse::credit(ref contract, player_id, cobbles)
            };
            let refused = refusal(step, tutorial.reached, claimed);
            assert(refused == 0, refused);
            self.emit(TutorialStepClaimed { player_id, step, cobbles, balance });
        }

        #[inline(always)]
        fn tutorial(self: @ComponentState<TContractState>, player_id: felt252) -> Tutorial {
            self.tutorials.read(player_id)
        }

        /// The owner's flag of a deployment with no `Challenge` (#1191).
        fn set_challenge_off(ref self: ComponentState<TContractState>, off: bool) {
            Access::assert_owner(self.get_contract());
            self.challenge_off.write(off);
            self.emit(ChallengeOffSet { off });
        }

        #[inline(always)]
        fn challenge_off(self: @ComponentState<TContractState>) -> bool {
            self.challenge_off.read()
        }

        /// Spends one credit of `player_id` for the free game `game_id`: an allowlisted reporter
        /// only.
        #[inline(always)]
        fn spend_credit(
            ref self: ComponentState<TContractState>, player_id: felt252, game_id: u32,
        ) {
            // [Check] Caller is a reporter (the game contract that spawns the free game)
            Access::assert_reporter(self.get_contract(), get_caller_address());
            // [Check] A credit to spend
            let mut record = self.records.read(player_id);
            assert(record.credits != 0, errors::NO_CREDIT);
            // [Effect] One credit less
            record.credits -= 1;
            self.records.write(player_id, record);
            self.emit(CreditSpent { player_id, game_id, credits: record.credits });
        }

        #[inline(always)]
        fn record(self: @ComponentState<TContractState>, player_id: felt252) -> Record {
            self.records.read(player_id)
        }

        #[inline(always)]
        fn day_progress(
            self: @ComponentState<TContractState>, player_id: felt252, day: u64,
        ) -> Progress {
            self.days.read((player_id, day))
        }

        #[inline(always)]
        fn week_progress(
            self: @ComponentState<TContractState>, player_id: felt252, week: u64,
        ) -> Progress {
            self.weeks.read((player_id, week))
        }

        #[inline(always)]
        fn quest_cobbles(self: @ComponentState<TContractState>, quest_id: u32) -> QuestCobbles {
            self.quest_cobbles.read(quest_id)
        }

        #[inline(always)]
        fn achievement_cobbles(
            self: @ComponentState<TContractState>, achievement_id: u32,
        ) -> AchievementCobbles {
            self.achievement_cobbles.read(achievement_id)
        }

        // Story (`IMissionsStory`)

        /// Credits `player_id` the cobbles of the stars `paid + 1` to `stars` of a Story level,
        /// and their XP, in one call to `Account` (`ISpoils::grant`, #1185): an allowlisted
        /// reporter only. Returns the
        /// cobbles.
        #[inline(always)]
        fn credit_story(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            campaign_id: u8,
            level_id: u8,
            paid: u8,
            stars: u8,
        ) -> u32 {
            // [Check] Caller is a reporter (`Story`), stars to pay
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(paid < stars && stars <= 3, errors::INVALID_STARS);
            // [Interaction] The cobbles and the XP of the stars, to `Account` in one call
            let id: u32 = campaign_id.into() * 0x100 + level_id.into();
            let mut total: u32 = 0;
            let mut star = paid + 1;
            while star <= stars {
                total += (star * STAR_COBBLES).into();
                star += 1;
            }
            let xp = (stars - paid).into() * STAR_XP;
            let spoils = RunSpoils { xp, cobbles: total, source: XP_STORY, ..Default::default() };
            let balance = Spoils::grant(ref contract, player_id, spoils);
            // [Effect] One claim per star, each with the balance after it
            let mut before = balance - total.into();
            let mut star = paid + 1;
            while star <= stars {
                let cobbles = star * STAR_COBBLES;
                before += cobbles.into();
                self
                    .emit(
                        CobblesClaimed {
                            player_id,
                            kind: CLAIM_STORY,
                            id,
                            period: star.into(),
                            cobbles,
                            balance: before,
                        },
                    );
                star += 1;
            }
            total
        }

        // Leagues and seasons (`IMissionsLeague`)

        /// Credits `player_id` `cobbles` (not 0) for `league` in `season`, a season's reward: an
        /// allowlisted reporter only. Returns the balance after it.
        #[inline(always)]
        fn credit_league(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            kind: u8,
            league: u8,
            season: u32,
            cobbles: u8,
        ) -> u64 {
            // [Check] Caller is a reporter (`Matchmaker`), a season's reward (the league bonus is
            // retired, #917), cobbles to credit
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(kind == CLAIM_SEASON, errors::INVALID_KIND);
            assert(cobbles != 0, errors::INVALID_COBBLES);
            // [Interaction] The cobbles, to the purse
            let balance = Purse::credit(ref contract, player_id, cobbles.into());
            self
                .emit(
                    CobblesClaimed {
                        player_id, kind, id: league.into(), period: season.into(), cobbles, balance,
                    },
                );
            balance
        }

        /// A game over's report (`Herald`, #1190), from an allowlisted reporter only. A Challenge
        /// game's (`MODE_CHALLENGE`, #1191) carries its tally (`paved::quests::encode`): the
        /// entries `report` takes, built here (a free game's, its achievements only). An attack's
        /// (`MODE_ATTACK`, `Matchmaker`'s) counts the PvP missions of its stars (0 to 3) and
        /// flags, and the tutorial's steps 3 and 4. The other modes are refused until their issues
        /// build them.
        #[inline(always)]
        fn herald(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            outcome: Outcome,
            rival_id: felt252,
        ) {
            // [Check] Caller is a reporter (`Matchmaker`), an attack, at most three stars
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            if outcome.mode == MODE_CHALLENGE {
                let tally = decode(outcome.tally, player_id);
                let quests = if is_free(outcome.tally) {
                    array![]
                } else {
                    quest_entries(tally)
                };
                self.progress(player_id, quests.span(), achievement_entries(tally).span());
                return;
            }
            assert(outcome.mode == MODE_ATTACK, errors::INVALID_MODE);
            let stars = outcome.stars;
            assert(stars <= 3, errors::INVALID_STARS);
            // [Effect] The league groups either player reached (#917), in the same call (#1190)
            if outcome.league != 0 {
                self.reach_league(player_id, outcome.league);
            }
            if outcome.rival_league != 0 {
                self.reach_league(rival_id, outcome.rival_league);
            }
            if outcome.flags & FLAG_UNCOUNTED != 0 {
                return;
            }
            // [Effect] quiver's progress, for the player the reporter names
            let mut quests: Array<QuestProgress> = array![
                QuestProgress { task_id: constants::TASK_PVP_ATTACK, count: 1 },
            ];
            if stars != 0 {
                quests
                    .append(
                        QuestProgress { task_id: constants::TASK_PVP_STARS, count: stars.into() },
                    );
            }
            if outcome.flags & FLAG_WON != 0 {
                quests.append(QuestProgress { task_id: constants::TASK_PVP_WIN, count: 1 });
            }
            if outcome.flags & FLAG_THREE_STARS != 0 {
                quests.append(QuestProgress { task_id: constants::TASK_PVP_THREE_STARS, count: 1 });
            }
            let mut quest = Quest::get_component_mut(ref contract);
            quest.progress_many(player_id, quests.span(), QuestMode::Event);
            // [Effect] The tutorial's steps 3 and 4, written once in a player's life
            let steps = if outcome.flags & FLAG_WON != 0 {
                STEP_ATTACK | STEP_WIN
            } else {
                STEP_ATTACK
            };
            self.reach_steps(player_id, steps);
            // [Effect] The PvP ledger of the day and of the week (from week 0)
            let time = get_block_timestamp();
            let key = (player_id, time / DAY);
            let mut day = self.pvp_days.read(key);
            day.add(stars);
            self.pvp_days.write(key, day);
            if let Option::Some(week) = week_of(time) {
                let key = (player_id, week);
                let mut week = self.pvp_weeks.read(key);
                week.add(stars);
                self.pvp_weeks.write(key, week);
            }
        }

        /// Adds `steps` to the tutorial steps known completed of `player_id`; writes only when one
        /// is new.
        fn reach_steps(ref self: ComponentState<TContractState>, player_id: felt252, steps: u8) {
            let mut tutorial = self.tutorials.read(player_id);
            if tutorial.reached & steps != steps {
                tutorial.reached = tutorial.reached | steps;
                self.tutorials.write(player_id, tutorial);
            }
        }

        #[inline(always)]
        fn pvp_progress(
            self: @ComponentState<TContractState>, player_id: felt252, kind: u8, period: u64,
        ) -> PvpProgress {
            if kind == WEEKLY {
                self.pvp_weeks.read((player_id, period))
            } else {
                self.pvp_days.read((player_id, period))
            }
        }

        /// `player_id` reached `league` in a settlement (#917), from an allowlisted reporter only.
        #[inline(always)]
        fn report_league(ref self: ComponentState<TContractState>, player_id: felt252, league: u8) {
            // [Check] Caller is a reporter (`Matchmaker`); `groups_of` refuses a league past Legend
            let contract = self.get_contract();
            Access::assert_reporter(contract, get_caller_address());
            self.reach_league(player_id, league);
        }

        /// `player_id` reached `league`: when its group passes the most the player has reached
        /// in a lifetime, that count rises to it, with quiver's progress of task 23. The caller
        /// has checked the reporter.
        fn reach_league(ref self: ComponentState<TContractState>, player_id: felt252, league: u8) {
            // `groups_of` refuses a league past Legend
            let groups = groups_of(league);
            // [Effect] A group never reached before: the lifetime count, then quiver's progress
            let had = self.league_groups.read(player_id);
            if groups <= had {
                return;
            }
            self.league_groups.write(player_id, groups);
            let mut contract = self.get_contract_mut();
            let mut achievement = Achievement::get_component_mut(ref contract);
            achievement.progress(player_id, constants::TASK_LEAGUE_REACHED, (groups - had).into());
        }

        #[inline(always)]
        fn league_groups(self: @ComponentState<TContractState>, player_id: felt252) -> u8 {
            self.league_groups.read(player_id)
        }
    }

    #[generate_trait]
    impl PrivateImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Purse: PursePort<TContractState>,
        +Drop<TContractState>,
    > of PrivateTrait<TContractState> {
        /// The cobbles of a quest claimed: credited to the purse, with `CobblesClaimed`.
        #[inline(always)]
        fn credit_quest(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            quest_id: u32,
            period: u64,
            cobbles: u8,
        ) {
            let mut contract = self.get_contract_mut();
            let balance = Purse::credit(ref contract, player_id, cobbles.into());
            self
                .emit(
                    CobblesClaimed {
                        player_id, kind: CLAIM_QUEST, id: quest_id, period, cobbles, balance,
                    },
                );
        }

        /// The claim of a PvP mission (#644), from the PvP ledger: as `claim_quest`.
        fn claim_pvp_quest(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            quest_id: u32,
            period: u64,
            entry: QuestCobbles,
        ) {
            let key = (player_id, period);
            let mut progress = if entry.kind == WEEKLY {
                self.pvp_weeks.read(key)
            } else {
                self.pvp_days.read(key)
            };
            assert(progress.count(entry.task) >= entry.total, errors::NOT_COMPLETED);
            let flag = bit(quest_id);
            assert(progress.claimed & flag == 0, errors::CLAIMED);
            // [Effect] Claimed in the same write, then the cobbles
            progress.claimed = progress.claimed | flag;
            if entry.kind == WEEKLY {
                self.pvp_weeks.write(key, progress);
            } else {
                self.pvp_days.write(key, progress);
            }
            self.credit_quest(player_id, quest_id, period, entry.cobbles);
        }

        /// Removes the cobbles of a quest, or its listing: its copy, and its id from its kind's
        /// list.
        fn clear_quest_cobbles(ref self: ComponentState<TContractState>, quest_id: u32) {
            let entry = self.quest_cobbles.read(quest_id);
            if entry.kind != 0 {
                let mut kept: Array<u32> = array![];
                for id in list_ids(self.quest_lists.read(entry.kind)) {
                    if id != quest_id {
                        kept.append(id);
                    }
                }
                self.quest_lists.write(entry.kind, list_word(kept.span()));
                self.quest_cobbles.write(quest_id, Default::default());
            }
            self.emit(QuestCobblesSet { quest_id, cobbles: 0, kind: entry.kind });
        }
    }
}

/// quiver's hooks of a host of `MissionsComponent` (#1181): apart from the component, whose own
/// impls take the hooks as a parameter.
pub mod hooks {
    use paved::ports::access::AccessPort;
    use quiver_achievement::component::AchievementComponent;
    use quiver_quest::component::QuestComponent;
    use starknet::ContractAddress;

    /// quiver's quest hooks of a host of this component: the external layer is not embedded; were
    /// it embedded, its admin would be the owner (`Access` port).
    pub impl QuestHooks<
        TContractState,
        +QuestComponent::HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        +Drop<TContractState>,
    > of QuestComponent::QuestHooksTrait<TContractState> {
        fn authorize_admin(
            self: @QuestComponent::ComponentState<TContractState>, caller: ContractAddress,
        ) -> bool {
            caller == Access::owner(self.get_contract())
        }
        fn authorize_player(
            self: @QuestComponent::ComponentState<TContractState>,
            caller: ContractAddress,
            player_id: felt252,
        ) -> bool {
            false
        }
        fn on_quest_complete(
            ref self: QuestComponent::ComponentState<TContractState>,
            player_id: felt252,
            quest_id: u32,
            interval_id: u64,
            completions: u64,
        ) {}
        fn on_quest_claim(
            ref self: QuestComponent::ComponentState<TContractState>,
            player_id: felt252,
            quest_id: u32,
            interval_id: u64,
            claim_index: u64,
        ) {}
    }

    /// quiver's achievement hooks of a host of this component, as `QuestHooks`.
    pub impl AchievementHooks<
        TContractState,
        +AchievementComponent::HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        +Drop<TContractState>,
    > of AchievementComponent::AchievementHooksTrait<TContractState> {
        fn authorize_admin(
            self: @AchievementComponent::ComponentState<TContractState>, caller: ContractAddress,
        ) -> bool {
            caller == Access::owner(self.get_contract())
        }
    }
}
