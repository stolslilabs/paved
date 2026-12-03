//! The milestones of a day and of a week, and the bonus Cobbles of a week (#1191, B7; game-core's
//! `rules/quests.ts`, #869, #976, #738). Pure: no storage. A period's milestones are claimed once
//! each, a bit per step in the period's `Progress` (`milestones`), and pay through the purse.

use paved::missions::rules::{DAILY, WEEKLY};
use paved::purse::errors;

/// The steps of each period's milestones (`DAILY_MILESTONES`, `WEEKLY_MILESTONES`): two.
pub const MILESTONE_STEPS: u8 = 2;
/// The bonus Cobbles of a week whose live weeklies are all done, paid in place of the free-game
/// credit when the deployment has no `Challenge` (`QUEST_BONUS_COBBLES.weekly`, #738 open point
/// 1; #1191 open point 2's default). The day has none (#869).
pub const BONUS_COBBLES: u32 = 60;

/// Milestone `step` of a period of `kind`: the quests of that period to have done, and the Cobbles
/// it pays. `None`: no such milestone. Daily: 3 done give 10, 5 give 15; weekly: 3 give 50, 5 give
/// 100.
pub fn milestone(kind: u8, step: u8) -> Option<(u32, u32)> {
    if kind == DAILY {
        match step {
            0 => Option::Some((3, 10)),
            1 => Option::Some((5, 15)),
            _ => Option::None,
        }
    } else if kind == WEEKLY {
        match step {
            0 => Option::Some((3, 50)),
            1 => Option::Some((5, 100)),
            _ => Option::None,
        }
    } else {
        Option::None
    }
}

/// Bit `step` of a period's claimed milestones.
pub fn milestone_bit(step: u8) -> u8 {
    if step == 0 {
        1
    } else {
        2
    }
}

/// Why milestone `step` of a period of `kind` with `done` quests done and `claimed` (bit `step`
/// per milestone) cannot be claimed, in game-core's order (`dailyMilestoneRefusal`): no such
/// milestone, claimed, not reached; 0 when it can.
pub fn milestone_refusal(kind: u8, step: u8, done: u32, claimed: u8) -> felt252 {
    match milestone(kind, step) {
        Option::None => errors::NO_MILESTONE,
        Option::Some((
            count, _,
        )) => {
            if claimed & milestone_bit(step) != 0 {
                errors::MILESTONE_CLAIMED
            } else if done < count {
                errors::NOT_REACHED
            } else {
                0
            }
        },
    }
}

#[cfg(test)]
mod tests {
    use paved::missions::rules::{DAILY, WEEKLY};
    use super::{MILESTONE_STEPS, milestone};

    #[test]
    fn test_milestones_of_game_core() {
        assert_eq!(milestone(DAILY, 0), Option::Some((3, 10)));
        assert_eq!(milestone(DAILY, 1), Option::Some((5, 15)));
        assert_eq!(milestone(WEEKLY, 0), Option::Some((3, 50)));
        assert_eq!(milestone(WEEKLY, 1), Option::Some((5, 100)));
        assert_eq!(milestone(DAILY, MILESTONE_STEPS), Option::None);
        assert_eq!(milestone(WEEKLY, MILESTONE_STEPS), Option::None);
        assert_eq!(milestone(0, 0), Option::None);
        assert_eq!(milestone(3, 0), Option::None);
    }
}
