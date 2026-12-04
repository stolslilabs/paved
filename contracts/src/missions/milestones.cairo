//! The milestones of a day and of a week, and the bonus Cobbles of a week (#1191, B7; game-core's
//! `rules/quests.ts`, #869, #976, #738). Pure: no storage. A period's milestones are claimed once
//! each, a bit per step in the player's `MilestonePeriod` of that kind, and pay through the purse.

use paved::missions::rules::{DAILY, WEEKLY};
use paved::purse::errors;

/// The steps of each period's milestones (`DAILY_MILESTONES`, `WEEKLY_MILESTONES`): two.
pub const MILESTONE_STEPS: u8 = 2;
/// The bonus Cobbles of a week whose live weeklies are all done, paid in place of the free-game
/// credit when the deployment has no `Challenge` (`QUEST_BONUS_COBBLES.weekly`, #738 open point
/// 1; #1191 open point 2's default). The day has none (#869).
pub const BONUS_COBBLES: u32 = 60;

/// A player's day or week for its milestones, in one reusable slot a kind (key `(player_id,
/// kind)`, #1178's gas rule 3: no new key a period): the period it holds, the quests done in it,
/// counted by the reports that complete them, and the milestones claimed (bit `step`). It is
/// written only when a quest is counted or a milestone claimed: the first report of a later
/// period that completes a quest starts it again (`in_period`), and until then the period it holds
/// stays claimable. Layout: `period` [0, 64) · `done` [64, 72) · `claimed`
/// [72, 80).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct MilestonePeriod {
    pub period: u64,
    pub done: u8,
    pub claimed: u8,
}

const TWO_POW_64: u128 = 0x10000000000000000;
const TWO_POW_72: u128 = 0x1000000000000000000;

pub impl MilestonePeriodPacking of starknet::storage_access::StorePacking<MilestonePeriod, u128> {
    fn pack(value: MilestonePeriod) -> u128 {
        value.period.into() + value.done.into() * TWO_POW_64 + value.claimed.into() * TWO_POW_72
    }

    fn unpack(value: u128) -> MilestonePeriod {
        MilestonePeriod {
            period: (value % TWO_POW_64).try_into().unwrap(),
            done: ((value / TWO_POW_64) % 0x100).try_into().unwrap(),
            claimed: (value / TWO_POW_72).try_into().unwrap(),
        }
    }
}

/// The slot `entry` as period `period`: itself when it holds that period, else that period with
/// nothing done or claimed (the slot held an earlier one, or none).
pub fn in_period(entry: MilestonePeriod, period: u64) -> MilestonePeriod {
    if entry.period == period {
        entry
    } else {
        MilestonePeriod { period, done: 0, claimed: 0 }
    }
}

/// `done` quests more, stopped at 255.
pub fn add_done(done: u8, count: u8) -> u8 {
    let sum: u16 = done.into() + count.into();
    if sum > 255 {
        255
    } else {
        sum.try_into().unwrap()
    }
}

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
    use super::{
        MILESTONE_STEPS, MilestonePeriod, MilestonePeriodPacking, add_done, in_period, milestone,
    };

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

    #[test]
    fn test_period_packing_and_saturation() {
        let period = MilestonePeriod { period: 0xffffffffffffffff, done: 255, claimed: 3 };
        assert_eq!(MilestonePeriodPacking::unpack(MilestonePeriodPacking::pack(period)), period);
        let small = MilestonePeriod { period: 20437, done: 4, claimed: 1 };
        assert_eq!(MilestonePeriodPacking::unpack(MilestonePeriodPacking::pack(small)), small);
        assert_eq!(add_done(254, 1), 255);
        assert_eq!(add_done(255, 3), 255);
        assert_eq!(add_done(2, 3), 5);
    }

    #[test]
    fn test_a_new_period_starts_the_slot_again() {
        let held = MilestonePeriod { period: 13, done: 4, claimed: 1 };
        assert_eq!(in_period(held, 13), held);
        assert_eq!(in_period(held, 14), MilestonePeriod { period: 14, done: 0, claimed: 0 });
        assert_eq!(in_period(Default::default(), 0), Default::default());
    }
}
