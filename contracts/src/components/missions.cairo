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
//!   purse is a sibling component). The XP is the record's, written with the counts of a game over
//!   (`Experience` port's owner, #1182).

#[starknet::component]
pub mod MissionsComponent {
    use paved::constants;
    use paved::level::curve::{STAR_XP, XP_CHALLENGE, XP_STORY, level_of, report_xp};
    use paved::matchmaker::leagues::{LEAGUE_GROUPS, groups_of};
    use paved::missions::packing::{
        AchievementCobblesPacking, ProgressPacking, ProgressTrait, PvpProgressPacking,
        PvpProgressTrait, QuestCobblesPacking, QuestCobblesTrait, RecordPacking, RecordTrait,
        list_ids, list_word,
    };
    use paved::missions::rules::{
        ACHIEVEMENT_COBBLES_MAX, ACHIEVEMENT_COBBLES_MIN, CLAIM_ACHIEVEMENT, CLAIM_QUEST,
        CLAIM_REWARD, CLAIM_SEASON, CLAIM_STORY, DAY, MAX_ACHIEVEMENT_TOTAL, MAX_COBBLE_ID,
        MAX_QUEST_TOTAL, QUEST_COBBLES_MAX, QUEST_COBBLES_MIN, STAR_COBBLES, WEEKLY, assert_tasks,
        bit, is_pvp_task, schedule_kind, week_of,
    };
    use paved::ports::access::AccessPort;
    use paved::ports::purse::PursePort;
    use paved::ports::rewards::RewardsPort;
    use paved::purse::errors;
    use paved::systems::missions::{AchievementCobbles, Progress, PvpProgress, QuestCobbles, Record};
    use paved::systems::rewards::{
        GRANTS_CHALLENGE, GRANTS_PVP, GRANTS_STORY, SOURCE_CHALLENGE, SOURCE_PVP, SOURCE_STORY,
    };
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
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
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
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        QuestCobblesSet: QuestCobblesSet,
        AchievementCobblesSet: AchievementCobblesSet,
        CobblesClaimed: CobblesClaimed,
        CreditClaimed: CreditClaimed,
        CreditSpent: CreditSpent,
        XpGained: XpGained,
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

    /// XP credited to a player (#641): `source` 1 a Challenge game over, 2 Story stars (one event
    /// per `credit_story`), 3 a PvP attack, 4 a PvP defence; `xp` the XP added (0 at the
    /// ceiling), `total` and `level` the player's after it. The XP is in the record (#1182).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct XpGained {
        #[key]
        pub player_id: felt252,
        pub source: u8,
        pub xp: u32,
        pub total: u32,
        pub level: u16,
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
        impl Rewards: RewardsPort<TContractState>,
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
            // [Effect] A retired quest has no cobbles (cobbles v1, 3.2)
            if self.quest_cobbles.read(quest_id).cobbles != 0 {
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
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            // [Effect] The progress, for the player the reporter names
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
                // [Effect] The XP of the game over (#641), in the same write
                let xp = report_xp(achievements);
                if xp != 0 {
                    let added = record.add_xp(xp);
                    self.emit(xp_gained(player_id, XP_CHALLENGE, added, record.xp));
                }
                self.records.write(player_id, record);
            }
            // [Interaction] The village reward of the game over (#642)
            if GRANTS_CHALLENGE {
                Rewards::grant(ref contract, player_id, SOURCE_CHALLENGE);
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
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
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
            // [Check] A defined, live quest of one task the ledger sums, daily or weekly
            let quest = Quest::get_component(@contract);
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
            self.emit(QuestCobblesSet { quest_id, cobbles, kind });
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
        /// claimed yet.
        fn claim_credit(ref self: ComponentState<TContractState>, kind: u8, period: u64) {
            let player_id: felt252 = get_caller_address().into();
            let key = (player_id, period);
            let mut progress = if kind == WEEKLY {
                self.weeks.read(key)
            } else {
                self.days.read(key)
            };
            // [Check] Not claimed yet
            assert(!progress.credit, errors::CREDIT_CLAIMED);
            // [Check] Every live quest of the list completed, at least one live
            let mut live: u32 = 0;
            for id in list_ids(self.quest_lists.read(kind)) {
                let entry = self.quest_cobbles.read(id);
                // A PvP mission is not part of the credit: it never depends on PvP (#644)
                if !is_pvp_task(entry.task) && entry.is_active(entry.period_start(period)) {
                    assert(progress.count(entry.task) >= entry.total, errors::NOT_COMPLETED);
                    live += 1;
                }
            }
            assert(live != 0, errors::NO_LIVE_QUEST);
            // [Effect] Claimed, then the credit
            progress.credit = true;
            if kind == WEEKLY {
                self.weeks.write(key, progress);
            } else {
                self.days.write(key, progress);
            }
            let mut record = self.records.read(player_id);
            record.credits += 1;
            self.records.write(player_id, record);
            self.emit(CreditClaimed { player_id, kind, period, credits: record.credits });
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

        /// The XP of `player_id` (the `Experience` port's read).
        #[inline(always)]
        fn xp(self: @ComponentState<TContractState>, player_id: felt252) -> u32 {
            self.records.read(player_id).xp
        }

        /// Adds `xp` XP to `player_id` from `source`, saturating, in one write of its record (the
        /// `Experience` port's credit, its caller checked by the host). Emits `XpGained`.
        #[inline(always)]
        fn add_xp(
            ref self: ComponentState<TContractState>, player_id: felt252, xp: u32, source: u8,
        ) {
            let mut record = self.records.read(player_id);
            let added = record.add_xp(xp);
            self.records.write(player_id, record);
            self.emit(xp_gained(player_id, source, added, record.xp));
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
        /// and their XP, in one call to the purse: an allowlisted reporter only. Returns the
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
            // [Effect] The XP of the stars (#641), in the record
            let xp = (stars - paid).into() * STAR_XP;
            let mut record = self.records.read(player_id);
            let added = record.add_xp(xp);
            self.records.write(player_id, record);
            self.emit(xp_gained(player_id, XP_STORY, added, record.xp));
            // [Interaction] The cobbles of the stars, to the purse in one call
            let id: u32 = campaign_id.into() * 0x100 + level_id.into();
            let mut total: u32 = 0;
            let mut star = paid + 1;
            while star <= stars {
                total += (star * STAR_COBBLES).into();
                star += 1;
            }
            let balance = Purse::credit(ref contract, player_id, total);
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
            // [Interaction] The village reward of a run that gained a star (#642)
            if GRANTS_STORY {
                Rewards::grant(ref contract, player_id, SOURCE_STORY);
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

        /// The PvP missions' progress of `player_id`'s attack settled with `stars` (0 to 3), from
        /// an allowlisted reporter only.
        #[inline(always)]
        fn report_pvp(ref self: ComponentState<TContractState>, player_id: felt252, stars: u8) {
            // [Check] Caller is a reporter (`Matchmaker`), at most three stars
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(stars <= 3, errors::INVALID_STARS);
            // [Effect] quiver's progress, for the player the reporter names
            let mut quests: Array<QuestProgress> = array![
                QuestProgress { task_id: constants::TASK_PVP_ATTACK, count: 1 },
            ];
            if stars != 0 {
                quests
                    .append(
                        QuestProgress { task_id: constants::TASK_PVP_STARS, count: stars.into() },
                    );
                quests.append(QuestProgress { task_id: constants::TASK_PVP_WIN, count: 1 });
            }
            if stars == 3 {
                quests.append(QuestProgress { task_id: constants::TASK_PVP_THREE_STARS, count: 1 });
            }
            let mut quest = Quest::get_component_mut(ref contract);
            quest.progress_many(player_id, quests.span(), QuestMode::Event);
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
            // [Interaction] The village reward of the attack (#642)
            if GRANTS_PVP {
                Rewards::grant(ref contract, player_id, SOURCE_PVP);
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
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            let groups = groups_of(league);
            // [Effect] A group never reached before: the lifetime count, then quiver's progress
            let had = self.league_groups.read(player_id);
            if groups <= had {
                return;
            }
            self.league_groups.write(player_id, groups);
            let mut achievement = Achievement::get_component_mut(ref contract);
            achievement.progress(player_id, constants::TASK_LEAGUE_REACHED, (groups - had).into());
        }

        #[inline(always)]
        fn league_groups(self: @ComponentState<TContractState>, player_id: felt252) -> u8 {
            self.league_groups.read(player_id)
        }

        // The village rewards (`IMissionsRewards`)

        /// Credits `player_id` `cobbles` (not 0) for its reward `index` taken as Cobbles: an
        /// allowlisted reporter only. Returns the balance after it.
        #[inline(always)]
        fn credit_reward(
            ref self: ComponentState<TContractState>, player_id: felt252, index: u32, cobbles: u8,
        ) -> u64 {
            // [Check] Caller is a reporter (`Rewards`), cobbles to credit
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(cobbles != 0, errors::INVALID_COBBLES);
            // [Interaction] The cobbles, to the purse
            let balance = Purse::credit(ref contract, player_id, cobbles.into());
            self
                .emit(
                    CobblesClaimed {
                        player_id,
                        kind: CLAIM_REWARD,
                        id: 0,
                        period: index.into(),
                        cobbles,
                        balance,
                    },
                );
            balance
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

        /// Removes the cobbles of a quest: its copy, and its id from its kind's list.
        fn clear_quest_cobbles(ref self: ComponentState<TContractState>, quest_id: u32) {
            let entry = self.quest_cobbles.read(quest_id);
            if entry.cobbles != 0 {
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

    /// The `XpGained` of a credit: `xp` added, `total` the player's XP after it.
    pub fn xp_gained(player_id: felt252, source: u8, xp: u32, total: u32) -> XpGained {
        XpGained { player_id, source, xp, total, level: level_of(total) }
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
