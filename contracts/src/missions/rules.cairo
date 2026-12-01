//! The pure rules of the missions (moved from `systems/setup.cairo`, #1181): the ledger's
//! calendar, the kinds of a claim, the bounds of the cobbles a quest or an achievement may carry,
//! and which schedules and tasks can carry them.

use paved::constants;
use paved::systems::setup::Setup::errors;
use quiver_quest::types::schedule::QuestSchedule;

/// The calendar of the ledger (cobbles v1, 1.2): a day is Paved's day id, `t / DAY`; a week runs
/// Monday to Sunday UTC, week 0 from `WEEK_START` (Monday 1970-01-05, where the weekly quests
/// start). `t` is the block time of the report: a game counts for the day and week it ends in.
pub const DAY: u64 = 86400;
pub const WEEK: u64 = 604800;
pub const WEEK_START: u64 = 345600;
/// The kinds of a quest with cobbles, and of a credit: daily and weekly.
pub const DAILY: u8 = 1;
pub const WEEKLY: u8 = 2;
/// The kinds of a cobble claim (`CobblesClaimed.kind`).
pub const CLAIM_QUEST: u8 = 1;
pub const CLAIM_ACHIEVEMENT: u8 = 2;
/// A star of a Story level (#548): `id` the level, `(campaign_id << 8) | level_id`; `period` the
/// star, 1 to 3. Paid once per star, level and account (`ISetupStory::credit_story`).
pub const CLAIM_STORY: u8 = 3;
/// A league reached for the first time in a season (#644): retired with the league bonus (#917,
/// a lifetime league mission instead); kept so the kind is never given to another claim, and
/// refused by `credit_league`.
pub const CLAIM_LEAGUE: u8 = 4;
/// A season's reward by the league held at its end (#644): `id` the league, `period` the season.
pub const CLAIM_SEASON: u8 = 5;
/// A village reward taken as Cobbles (#642, `docs/architecture/village-rewards.md`): `id` 0,
/// `period` the reward's index. Paid by `Rewards`, an allowlisted reporter.
pub const CLAIM_REWARD: u8 = 6;
/// The cobbles of the first, second and third star of a Story level (#548): 30 per level at most.
pub const STAR_COBBLES: u8 = 5;
/// The ids that can carry cobbles: 1 to 63, one bit each in the claim bitmaps (`u64`).
pub const MAX_COBBLE_ID: u32 = 63;
/// The most quests of one kind with cobbles: the ids of a list are 15 `u16` in one slot.
pub const MAX_LISTED: u32 = 15;
/// The cobbles of a quest, and of an achievement, when set (0 removes them).
pub const QUEST_COBBLES_MIN: u8 = 5;
pub const QUEST_COBBLES_MAX: u8 = 15;
pub const ACHIEVEMENT_COBBLES_MIN: u8 = 10;
pub const ACHIEVEMENT_COBBLES_MAX: u8 = 90;
/// The highest total an achievement with cobbles may have: its lifetime count saturates at `u16`.
pub const MAX_ACHIEVEMENT_TOTAL: u32 = 65535;
/// The highest total a quest with cobbles may have on a task whose day and week sums are `u16`
/// (tasks 1, 2 and 4; task 3, the points, sums in `u32`): a saturated sum can never sit under it.
pub const MAX_QUEST_TOTAL: u32 = 65535;

/// Bit `id` of a claim bitmap (`id` 1 to `MAX_COBBLE_ID`).
pub fn bit(id: u32) -> u64 {
    let mut bit: u64 = 1;
    let mut i: u32 = 0;
    while i < id {
        bit *= 2;
        i += 1;
    }
    bit
}

/// The kind of a quest's schedule that can carry cobbles, or 0 when it is neither shape (cobbles
/// v1, 3.2): daily, a day in every whole number of days from 00:00 UTC; weekly, every week from a
/// Monday 00:00 UTC. A quest with an end is neither.
pub fn schedule_kind(schedule: QuestSchedule) -> u8 {
    if schedule.end != 0 {
        return 0;
    }
    let duration: u64 = schedule.duration.into();
    let interval: u64 = schedule.interval.into();
    if duration == DAY && interval != 0 && interval % DAY == 0 && schedule.start % DAY == 0 {
        return DAILY;
    }
    if duration == WEEK && interval == WEEK && schedule.start % WEEK == WEEK_START {
        return WEEKLY;
    }
    0
}

/// The week of `time`, `None` before week 0.
pub fn week_of(time: u64) -> Option<u64> {
    if time < WEEK_START {
        Option::None
    } else {
        Option::Some((time - WEEK_START) / WEEK)
    }
}

/// Whether `task` is one of the PvP tasks a settlement reports (19 to 22, #644).
pub fn is_pvp_task(task: u32) -> bool {
    task >= constants::TASK_PVP_ATTACK && task <= constants::TASK_PVP_THREE_STARS
}

/// A definition the indexer can serve: no task total of 0 (complete before any report) and no
/// task id twice (two entries under one key). Tasks are at most 3 (quiver `MAX_TASKS`).
pub fn assert_tasks(tasks: Span<(u32, u32)>) {
    let mut i = 0;
    while i < tasks.len() {
        let (task_id, total) = *tasks.at(i);
        assert(total != 0, errors::TASK_TOTAL_ZERO);
        let mut j = i + 1;
        while j < tasks.len() {
            let (other, _) = *tasks.at(j);
            assert(other != task_id, errors::TASK_REPEATED);
            j += 1;
        }
        i += 1;
    }
}
