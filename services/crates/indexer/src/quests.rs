//! The quest and achievement rules of quiver 0.2.0 (event mode), ported from `@paved/indexer`'s `quests.ts`, whose
//! header states them: an event counts for a quest when its block's time is in the quest's schedule, in the interval of
//! that time, and before the quest's retirement; for an achievement when its time is in the window and before the
//! retirement. Per task the counts are summed, saturated at the task's total; complete once every task is at its total,
//! and complete for good. Pure functions; the SQL is in `players`.

use serde_json::Value;

use crate::api::Failure;

/// The task the game never reports and the indexer credits from the podium (quests.md, "On the Podium").
pub const PODIUM_TASK: i64 = 8;

/// A quest's schedule: `end` 0 never ends, `duration` and `period` 0 one-off. Wide integers: no overflow on any value
/// the chain holds.
#[derive(Debug, Clone, Copy)]
pub struct Schedule {
    pub start: i128,
    pub end: i128,
    pub duration: i128,
    pub period: i128,
}

/// `ScheduleTrait::interval_id`: None when the schedule is not active at `time`, 0 for a one-off quest.
pub fn interval_id(s: Schedule, time: i128) -> Option<i128> {
    if time < s.start || (s.end != 0 && time >= s.end) {
        return None;
    }
    if s.period == 0 {
        return Some(0);
    }
    let offset = (time - s.start) % s.period;
    (offset < s.duration).then(|| (time - s.start) / s.period)
}

/// The first second of `[from, to)` at which the schedule is active, or None when it is never.
pub fn first_active(s: Schedule, from: i128, to: i128) -> Option<i128> {
    let time = from.max(s.start);
    if time >= to || (s.end != 0 && time >= s.end) {
        return None;
    }
    if s.period == 0 {
        return Some(time);
    }
    let offset = (time - s.start) % s.period;
    if offset < s.duration {
        return Some(time);
    }
    let next = time - offset + s.period;
    (next < to && (s.end == 0 || next < s.end)).then_some(next)
}

/// The largest integer a JavaScript number holds exactly: the end of an interval that has none.
pub const UNBOUNDED: i128 = (1 << 53) - 1;

/// The seconds `[from, to)` of one interval of the schedule.
pub fn interval_span(s: Schedule, id: i128) -> (i128, i128) {
    if s.period == 0 {
        return (s.start, if s.end == 0 { UNBOUNDED } else { s.end });
    }
    let from = s.start + id * s.period;
    let to = from + s.duration;
    (from, if s.end == 0 { to } else { to.min(s.end) })
}

/// `WindowTrait::is_active`.
pub fn in_window(start: i64, end: i64, time: i64) -> bool {
    start <= time && (end == 0 || time < end)
}

/// A definition's tasks, `[{taskId, total}]` as the store writes them.
pub fn tasks_of(text: &str) -> Result<Vec<(i64, i64)>, Failure> {
    let tasks: Value = serde_json::from_str(text)?;
    let number = |task: &Value, key: &str| {
        task[key]
            .as_i64()
            .ok_or_else(|| Failure::Internal(format!("a task without {key}: {task}")))
    };
    tasks
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default()
        .iter()
        .map(|task| Ok((number(task, "taskId")?, number(task, "total")?)))
        .collect()
}

/// A report that counts: its task, its count and its block's time.
#[derive(Debug, Clone, Copy)]
pub struct Report {
    pub task: i64,
    pub count: i64,
    pub time: i64,
}

/// The progress of one quest interval or one achievement: per task `(task_id, total, count)`, and the time of the
/// report that completed it.
pub struct Progress {
    pub tasks: Vec<(i64, i64, i64)>,
    pub completed: bool,
    pub completed_at: Option<i64>,
}

/// The progress from the reports that count, in chain order.
pub fn replay(tasks: &[(i64, i64)], reports: impl IntoIterator<Item = Report>) -> Progress {
    let mut counts: Vec<i64> = vec![0; tasks.len()];
    let reached = |counts: &[i64]| tasks.iter().zip(counts).all(|((_, total), count)| count >= total);
    let mut completed = reached(&counts);
    let mut completed_at = None;
    for report in reports {
        let Some(at) = tasks.iter().position(|(task, _)| *task == report.task) else {
            continue;
        };
        if completed {
            continue;
        }
        counts[at] = tasks[at].1.min(counts[at] + report.count);
        if reached(&counts) {
            completed = true;
            completed_at = Some(report.time);
        }
    }
    Progress {
        tasks: tasks
            .iter()
            .zip(counts)
            .map(|((task, total), count)| (*task, *total, count))
            .collect(),
        completed,
        completed_at,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const DAILY: Schedule = Schedule {
        start: 0,
        end: 0,
        duration: 3600,
        period: 86_400,
    };

    #[test]
    fn a_schedule_is_active_in_its_intervals() {
        assert_eq!(interval_id(DAILY, 86_400 + 10), Some(1));
        assert_eq!(interval_id(DAILY, 86_400 + 3600), None);
        assert_eq!(first_active(DAILY, 5000, 86_400), None);
        assert_eq!(first_active(DAILY, 5000, 90_000), Some(86_400));
        assert_eq!(interval_span(DAILY, 2), (172_800, 176_400));
        let once = Schedule {
            period: 0,
            duration: 0,
            start: 10,
            end: 0,
        };
        assert_eq!(interval_span(once, 0), (10, UNBOUNDED));
    }

    #[test]
    fn a_replay_saturates_and_keeps_the_completion() {
        let report = |task, count, time| Report { task, count, time };
        let progress = replay(
            &[(1, 2), (2, 1)],
            [report(1, 5, 1), report(3, 1, 2), report(2, 1, 3), report(1, 1, 4)],
        );
        assert_eq!(progress.tasks, vec![(1, 2, 2), (2, 1, 1)]);
        assert_eq!((progress.completed, progress.completed_at), (true, Some(3)));
    }
}
