//! The packing of the missions' records (moved from `systems/setup.cairo`, #1181): a player's day
//! and week (`Progress`, `PvpProgress`), the cobbles of a quest and of an achievement, and the
//! quest lists, and a player's record (its XP, lifetime counts, credits and claimed achievements,
//! #1182), with the sums the reports make in them. The records themselves are in
//! `paved::systems::missions`, whose ABI names them.

use paved::constants;
use paved::helpers::packing::{
    MASK_16, MASK_32, MASK_64, MASK_8, TWO_POW_16, TWO_POW_32, TWO_POW_40, TWO_POW_48, TWO_POW_64,
    TWO_POW_64_NZ, TWO_POW_8, TWO_POW_80, add_u16, add_u32, field, halves, word,
};
use paved::missions::rules::{DAY, MAX_LISTED, WEEK, WEEKLY, WEEK_START, is_pvp_task};
use paved::systems::missions::{AchievementCobbles, Progress, PvpProgress, QuestCobbles, Record};
use quiver_achievement::types::batch::TaskProgress as AchievementProgress;
use quiver_quest::types::batch::TaskProgress as QuestProgress;

/// Layout: `credits` [0, 16) · `games` [16, 32) · `forests` [32, 48) · `wonders` [48, 64) ·
/// `big`
/// [64, 80) · `high` [80, 96) · `achievements_claimed` [128, 192).
pub impl RecordPacking of starknet::storage_access::StorePacking<Record, felt252> {
    fn pack(value: Record) -> felt252 {
        let low: u128 = value.credits.into()
            + value.games.into() * TWO_POW_16
            + value.forests.into() * TWO_POW_32
            + value.wonders.into() * TWO_POW_48
            + value.big.into() * TWO_POW_64
            + value.high.into() * TWO_POW_80;
        word(low, value.achievements_claimed.into())
    }

    fn unpack(value: felt252) -> Record {
        let (low, high) = halves(value);
        Record {
            credits: (low & MASK_16).try_into().unwrap(),
            games: field(low, TWO_POW_16, MASK_16).try_into().unwrap(),
            forests: field(low, TWO_POW_32, MASK_16).try_into().unwrap(),
            wonders: field(low, TWO_POW_48, MASK_16).try_into().unwrap(),
            big: field(low, TWO_POW_64, MASK_16).try_into().unwrap(),
            high: field(low, TWO_POW_80, MASK_16).try_into().unwrap(),
            achievements_claimed: (high & MASK_64).try_into().unwrap(),
        }
    }
}

#[generate_trait]
pub impl RecordImpl of RecordTrait {
    /// Adds the achievement entries of a game over to the lifetime counts (tasks 1, 4, 5, 6, 7).
    fn add(ref self: Record, entries: Span<AchievementProgress>) {
        for entry in entries {
            let count = *entry.count;
            match *entry.task_id {
                0 => {},
                1 => { self.games = add_u16(self.games, count); },
                2 | 3 => {},
                4 => { self.forests = add_u16(self.forests, count); },
                5 => { self.wonders = add_u16(self.wonders, count); },
                6 => { self.big = add_u16(self.big, count); },
                7 => { self.high = add_u16(self.high, count); },
                _ => {},
            }
        }
    }

    /// The lifetime count of an achievement task (1, 4, 5, 6 or 7); 0 for any other. Task 10 (the
    /// tutorial) is read from `tutorial_claims`, task 23 (the groups reached) from `league_groups`,
    /// by the claim.
    fn count(self: @Record, task: u32) -> u32 {
        match task {
            0 => 0,
            1 => (*self.games).into(),
            2 | 3 => 0,
            4 => (*self.forests).into(),
            5 => (*self.wonders).into(),
            6 => (*self.big).into(),
            7 => (*self.high).into(),
            _ => 0,
        }
    }
}

pub impl ProgressPacking of starknet::storage_access::StorePacking<Progress, felt252> {
    fn pack(value: Progress) -> felt252 {
        let credit: u128 = if value.credit {
            TWO_POW_80
        } else {
            0
        };
        let low: u128 = value.games.into()
            + value.structures.into() * TWO_POW_16
            + value.forests.into() * TWO_POW_32
            + value.points.into() * TWO_POW_48
            + credit;
        word(low, value.claimed.into())
    }

    fn unpack(value: felt252) -> Progress {
        let (low, high) = halves(value);
        Progress {
            games: (low & MASK_16).try_into().unwrap(),
            structures: field(low, TWO_POW_16, MASK_16).try_into().unwrap(),
            forests: field(low, TWO_POW_32, MASK_16).try_into().unwrap(),
            points: field(low, TWO_POW_48, MASK_32).try_into().unwrap(),
            claimed: high.try_into().unwrap(),
            credit: low / TWO_POW_80 != 0,
        }
    }
}

pub impl PvpProgressPacking of starknet::storage_access::StorePacking<PvpProgress, felt252> {
    fn pack(value: PvpProgress) -> felt252 {
        let low: u128 = value.attacks.into()
            + value.stars.into() * TWO_POW_16
            + value.wins.into() * TWO_POW_32
            + value.three_stars.into() * TWO_POW_48;
        word(low, value.claimed.into())
    }

    fn unpack(value: felt252) -> PvpProgress {
        let (low, high) = halves(value);
        PvpProgress {
            attacks: (low & MASK_16).try_into().unwrap(),
            stars: field(low, TWO_POW_16, MASK_16).try_into().unwrap(),
            wins: field(low, TWO_POW_32, MASK_16).try_into().unwrap(),
            three_stars: field(low, TWO_POW_48, MASK_16).try_into().unwrap(),
            claimed: high.try_into().unwrap(),
        }
    }
}

pub impl QuestCobblesPacking of starknet::storage_access::StorePacking<QuestCobbles, felt252> {
    fn pack(value: QuestCobbles) -> felt252 {
        let low: u128 = value.cobbles.into()
            + value.kind.into() * TWO_POW_8
            + value.task.into() * TWO_POW_16
            + value.total.into() * TWO_POW_48
            + value.interval.into() * TWO_POW_80;
        word(low, value.start.into())
    }

    fn unpack(value: felt252) -> QuestCobbles {
        let (low, high) = halves(value);
        QuestCobbles {
            cobbles: (low & MASK_8).try_into().unwrap(),
            kind: field(low, TWO_POW_8, MASK_8).try_into().unwrap(),
            task: field(low, TWO_POW_16, MASK_32).try_into().unwrap(),
            total: field(low, TWO_POW_48, MASK_32).try_into().unwrap(),
            start: high.try_into().unwrap(),
            interval: field(low, TWO_POW_80, MASK_32).try_into().unwrap(),
        }
    }
}

pub impl AchievementCobblesPacking of starknet::storage_access::StorePacking<
    AchievementCobbles, felt252,
> {
    fn pack(value: AchievementCobbles) -> felt252 {
        let low: u128 = value.cobbles.into()
            + value.task.into() * TWO_POW_8
            + value.total.into() * TWO_POW_40;
        low.into()
    }

    fn unpack(value: felt252) -> AchievementCobbles {
        let (low, _) = halves(value);
        AchievementCobbles {
            cobbles: (low & MASK_8).try_into().unwrap(),
            task: field(low, TWO_POW_8, MASK_32).try_into().unwrap(),
            total: field(low, TWO_POW_40, MASK_32).try_into().unwrap(),
        }
    }
}

/// The ids of a quest list (`quest_lists`, one slot per kind): up to `MAX_LISTED` non-zero ids,
/// `u16` each, from bit 0 of the low half (8) then of the high half (7); 0 is an empty place.
pub fn list_ids(value: felt252) -> Array<u32> {
    let (mut low, mut high) = halves(value);
    let mut ids: Array<u32> = array![];
    let mut i: u32 = 0;
    while i < MAX_LISTED {
        // Nothing left in either half: no id further on (#1191: a report reads the list)
        if low == 0 && high == 0 {
            break;
        }
        let id: u32 = if i < 8 {
            let id = low & MASK_16;
            low = low / TWO_POW_16;
            id.try_into().unwrap()
        } else {
            let id = high & MASK_16;
            high = high / TWO_POW_16;
            id.try_into().unwrap()
        };
        if id != 0 {
            ids.append(id);
        }
        i += 1;
    }
    ids
}

/// A quest list from its ids (at most `MAX_LISTED`, each at most `MAX_COBBLE_ID`).
pub fn list_word(ids: Span<u32>) -> felt252 {
    assert(ids.len() <= MAX_LISTED, 'Setup: list full');
    let mut low: u128 = 0;
    let mut high: u128 = 0;
    let mut unit_low: u128 = 1;
    let mut unit_high: u128 = 1;
    let mut i: u32 = 0;
    for id in ids {
        let id: u128 = (*id).into();
        if i < 8 {
            low += id * unit_low;
            if i < 7 {
                unit_low *= TWO_POW_16;
            }
        } else {
            high += id * unit_high;
            unit_high *= TWO_POW_16;
        }
        i += 1;
    }
    word(low, high)
}

#[generate_trait]
pub impl ProgressImpl of ProgressTrait {
    /// Adds the quest entries of a paid game over (tasks 1 to 4; any other is not summed).
    fn add(ref self: Progress, entries: Span<QuestProgress>) {
        for entry in entries {
            let count = *entry.count;
            match *entry.task_id {
                0 => {},
                1 => { self.games = add_u16(self.games, count); },
                2 => { self.structures = add_u16(self.structures, count); },
                3 => { self.points = add_u32(self.points, count); },
                4 => { self.forests = add_u16(self.forests, count); },
                _ => {},
            }
        }
    }

    /// The sum of a quest task (1 to 4) in this period; 0 for any other.
    fn count(self: @Progress, task: u32) -> u32 {
        match task {
            0 => 0,
            1 => (*self.games).into(),
            2 => (*self.structures).into(),
            3 => *self.points,
            4 => (*self.forests).into(),
            _ => 0,
        }
    }
}

#[generate_trait]
pub impl PvpProgressImpl of PvpProgressTrait {
    /// Adds a settlement of `stars` (0 to 3): an attack, its stars, a win, three stars.
    fn add(ref self: PvpProgress, stars: u8) {
        self.attacks = add_u16(self.attacks, 1);
        if stars != 0 {
            self.stars = add_u16(self.stars, stars.into());
            self.wins = add_u16(self.wins, 1);
        }
        if stars == 3 {
            self.three_stars = add_u16(self.three_stars, 1);
        }
    }

    /// The sum of a PvP task (19 to 22) in this period; 0 for any other.
    fn count(self: @PvpProgress, task: u32) -> u32 {
        if task == constants::TASK_PVP_ATTACK {
            (*self.attacks).into()
        } else if task == constants::TASK_PVP_STARS {
            (*self.stars).into()
        } else if task == constants::TASK_PVP_WIN {
            (*self.wins).into()
        } else if task == constants::TASK_PVP_THREE_STARS {
            (*self.three_stars).into()
        } else {
            0
        }
    }
}

#[generate_trait]
pub impl QuestCobblesImpl of QuestCobblesTrait {
    /// The first second of `period` for a quest of this kind: the day `period` (daily) or the week
    /// `period` (weekly).
    fn period_start(self: @QuestCobbles, period: u64) -> u64 {
        if *self.kind == WEEKLY {
            WEEK_START + period * WEEK
        } else {
            period * DAY
        }
    }

    /// Whether the copied schedule is active at `time`: quiver's `ScheduleTrait::is_active` with
    /// the kind's duration and no end.
    fn is_active(self: @QuestCobbles, time: u64) -> bool {
        let start = *self.start;
        if time < start || *self.interval == 0 {
            return false;
        }
        let duration = if *self.kind == WEEKLY {
            WEEK
        } else {
            DAY
        };
        (time - start) % (*self.interval).into() < duration
    }
}

/// The most live quests of one kind a period counts towards its milestones (#1191): a day has 5
/// in game-core (#869), a week 5 (#976). Past it, the list's first ones count.
pub const MAX_LIVE: u32 = 6;

/// The live quests of a kind in a period, each `(task, total)` (#1191: the reports count the ones
/// they complete). Packed in one felt: the low half holds the count plus one (`[0, 8)`; 0: not
/// computed yet) and entries 0 to 2, the high half entries 3 to 5, 40 bits each (`task` [0, 8),
/// `total` [8, 40)).
pub fn pack_live(entries: Span<(u32, u32)>) -> felt252 {
    let mut low: u128 = 0;
    let mut high: u128 = 0;
    let mut unit_low: u128 = TWO_POW_8;
    let mut unit_high: u128 = 1;
    let mut count: u32 = 0;
    for (task, total) in entries {
        if count == MAX_LIVE {
            break;
        }
        let entry: u128 = (*task).into() + (*total).into() * TWO_POW_8;
        if count < 3 {
            low += entry * unit_low;
            if count < 2 {
                unit_low *= TWO_POW_40;
            }
        } else {
            high += entry * unit_high;
            if count < 5 {
                unit_high *= TWO_POW_40;
            }
        }
        count += 1;
    }
    word(low + (count + 1).into(), high)
}

/// The entries of `pack_live`; `None` for a period not computed yet.
pub fn unpack_live(value: felt252) -> Option<Array<(u32, u32)>> {
    let (mut low, mut high) = halves(value);
    let stored = low & MASK_8;
    if stored == 0 {
        return Option::None;
    }
    low = low / TWO_POW_8;
    let count: u32 = (stored - 1).try_into().unwrap();
    let mut entries: Array<(u32, u32)> = array![];
    let mut i: u32 = 0;
    while i < count {
        let entry = if i < 3 {
            let entry = low & MASK_40;
            low = low / TWO_POW_40;
            entry
        } else {
            let entry = high & MASK_40;
            high = high / TWO_POW_40;
            entry
        };
        entries
            .append(
                ((entry & MASK_8).try_into().unwrap(), (entry / TWO_POW_8).try_into().unwrap()),
            );
        i += 1;
    }
    Option::Some(entries)
}

const MASK_40: u128 = 0xffffffffff;

/// The live quests of `live` a game over completed in its period: its sum of the task was under
/// the total before (`before`) and reaches it after (`after`); the PvP tasks are the PvP
/// ledger's (`pvp_crossed`).
pub fn crossed(live: Span<(u32, u32)>, before: @Progress, after: @Progress) -> u8 {
    let mut count: u8 = 0;
    for (task, total) in live {
        if !is_pvp_task(*task) && before.count(*task) < *total && after.count(*task) >= *total {
            count += 1;
        }
    }
    count
}

/// `crossed` for the PvP tasks of an attack's report.
pub fn pvp_crossed(live: Span<(u32, u32)>, before: @PvpProgress, after: @PvpProgress) -> u8 {
    let mut count: u8 = 0;
    for (task, total) in live {
        if is_pvp_task(*task) && before.count(*task) < *total && after.count(*task) >= *total {
            count += 1;
        }
    }
    count
}

#[cfg(test)]
mod live_tests {
    use super::{pack_live, unpack_live};

    #[test]
    fn test_live_round_trip() {
        assert_eq!(unpack_live(0), Option::None);
        let none: Array<(u32, u32)> = array![];
        assert_eq!(unpack_live(pack_live(none.span())), Option::Some(array![]));
        let six = array![(1, 1), (2, 8), (3, 4294967295), (4, 3), (19, 10), (20, 15)];
        assert_eq!(unpack_live(pack_live(six.span())), Option::Some(six.clone()));
        let mut seven = six.clone();
        seven.append((1, 2));
        assert_eq!(unpack_live(pack_live(seven.span())), Option::Some(six));
    }
}
