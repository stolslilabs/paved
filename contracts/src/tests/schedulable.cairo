//! Schedulable (#1183): the packed felt, the pure clock, the parity with game-core's `clock.ts`
//! (`parity_cases` are the cases of `packages/game-core/__tests__/fixtures/clock-parity.json`,
//! which `clock.test.ts` checks against this file), and the component on a test host: the defaults,
//! the owner's change at the boundary second, the switch to the next schedule in the same felt, and
//! the past answers kept across a change.

use paved::components::ownable::{IOwnableDispatcher, IOwnableDispatcherTrait};
use paved::components::schedulable::SchedulableComponent::{Event as ScheduleEvent, ScheduleSet};
use paved::components::schedulable::{
    ISchedulableAdminDispatcher, ISchedulableAdminDispatcherTrait, ISchedulableDispatcher,
    ISchedulableDispatcherTrait,
};
use paved::mocks::schedule_host::{
    IScheduleProbeDispatcher, IScheduleProbeDispatcherTrait, ScheduleHost,
};
use paved::schedule::clock::{
    DAY_S, FIRST_MONDAY_S, KIND_COLOSSUS, KIND_EXPEDITION, KIND_JOUST, KIND_TOURNAMENT, Schedule,
    WEEK_S, day_in_period, default_of, ends_at, is_open, is_valid, period_at, phase_at, starts_at,
    variant,
};
use paved::schedule::packing::{Slot, SlotPacking, schedule_at, schedule_of_period};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, load,
    map_entry_address, spy_events, start_cheat_block_timestamp_global, start_cheat_caller_address,
    stop_cheat_caller_address,
};
use starknet::ContractAddress;

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn OTHER() -> ContractAddress {
    'OTHER'.try_into().unwrap()
}

/// An event every 13 weeks, in week 3 of 13 (index 2), open 5 days, a phase from Friday (day 4).
fn season_calendar() -> Schedule {
    Schedule {
        origin: 345600,
        since: 0,
        period: 604800,
        window_days: 5,
        phase_day_1: 4,
        phase_day_2: 0,
        phase_day_3: 0,
        phase_day_4: 0,
        every: 13,
        phase_of_cycle: 2,
    }
}
// End of season_calendar

fn calendar(id: u8) -> Schedule {
    if id == 6 {
        season_calendar()
    } else {
        default_of(id)
    }
}

#[derive(Copy, Drop)]
struct Case {
    calendar: u8,
    now: u64,
    period: u32,
    phase: u8,
    day: u32,
    open: bool,
    variant: u32,
}

fn case(
    calendar: u8, now: u64, period: u32, phase: u8, day: u32, open: bool, variant: u32,
) -> Case {
    Case { calendar, now, period, phase, day, open, variant }
}

/// period % 4)`; calendars 1 to 5 are the kinds' defaults, 6 is `season_calendar`.
fn parity_cases() -> Array<Case> {
    array![
        case(1, 0, 0, 0, 0, false, 0), case(1, 345599, 0, 0, 0, false, 0),
        case(1, 345600, 0, 0, 0, true, 0), case(1, 431999, 0, 0, 0, true, 0),
        case(1, 432000, 0, 0, 1, true, 0), case(1, 691199, 0, 0, 3, true, 0),
        case(1, 691200, 0, 1, 4, true, 0), case(1, 777600, 0, 1, 5, true, 0),
        case(1, 950399, 0, 1, 6, true, 0), case(1, 950400, 1, 0, 0, true, 1),
        case(1, 1796083200, 2969, 0, 1, true, 1), case(1, 1796428799, 2969, 1, 4, true, 1),
        case(1, 1796342400, 2969, 1, 4, true, 1), case(1, 1794182399, 2965, 1, 6, true, 1),
        case(1, 1794182400, 2966, 0, 0, true, 2), case(1, 1794614399, 2966, 1, 4, true, 2),
        case(1, 1794614400, 2966, 1, 5, true, 2), case(1, 1794787200, 2967, 0, 0, true, 3),
        case(1, 1802390400, 2979, 1, 4, true, 3), case(2, 0, 0, 0, 0, false, 0),
        case(2, 345599, 0, 0, 0, false, 0), case(2, 345600, 0, 0, 0, true, 0),
        case(2, 431999, 0, 0, 0, true, 0), case(2, 432000, 0, 1, 1, true, 0),
        case(2, 691199, 0, 1, 3, true, 0), case(2, 691200, 0, 1, 4, true, 0),
        case(2, 777600, 0, 1, 5, true, 0), case(2, 950399, 0, 1, 6, true, 0),
        case(2, 950400, 1, 0, 0, true, 1), case(2, 1796083200, 2969, 1, 1, true, 1),
        case(2, 1796428799, 2969, 1, 4, true, 1), case(2, 1796342400, 2969, 1, 4, true, 1),
        case(2, 1794182399, 2965, 1, 6, true, 1), case(2, 1794182400, 2966, 0, 0, true, 2),
        case(2, 1794614399, 2966, 1, 4, true, 2), case(2, 1794614400, 2966, 1, 5, true, 2),
        case(2, 1794787200, 2967, 0, 0, true, 3), case(2, 1802390400, 2979, 1, 4, true, 3),
        case(3, 0, 0, 0, 0, false, 0), case(3, 345599, 0, 0, 0, false, 0),
        case(3, 345600, 0, 0, 0, true, 0), case(3, 431999, 0, 0, 0, true, 0),
        case(3, 432000, 0, 0, 1, true, 0), case(3, 691199, 0, 0, 3, true, 0),
        case(3, 691200, 0, 0, 4, true, 0), case(3, 777600, 0, 0, 5, true, 0),
        case(3, 950399, 0, 0, 6, true, 0), case(3, 950400, 1, 0, 0, true, 1),
        case(3, 1796083200, 2969, 0, 1, true, 1), case(3, 1796428799, 2969, 0, 4, true, 1),
        case(3, 1796342400, 2969, 0, 4, true, 1), case(3, 1794182399, 2965, 0, 6, true, 1),
        case(3, 1794182400, 2966, 0, 0, true, 2), case(3, 1794614399, 2966, 0, 4, true, 2),
        case(3, 1794614400, 2966, 0, 5, true, 2), case(3, 1794787200, 2967, 0, 0, true, 3),
        case(3, 1802390400, 2979, 0, 4, true, 3), case(4, 0, 0, 0, 0, false, 0),
        case(4, 345599, 0, 0, 0, false, 0), case(4, 345600, 0, 0, 0, true, 0),
        case(4, 431999, 0, 0, 0, true, 0), case(4, 432000, 0, 0, 1, true, 0),
        case(4, 691199, 0, 0, 3, true, 0), case(4, 691200, 0, 0, 4, true, 0),
        case(4, 777600, 0, 0, 5, true, 0), case(4, 950399, 0, 0, 6, true, 0),
        case(4, 950400, 1, 0, 0, true, 1), case(4, 1796083200, 2969, 0, 1, true, 1),
        case(4, 1796428799, 2969, 0, 4, true, 1), case(4, 1796342400, 2969, 0, 4, true, 1),
        case(4, 1794182399, 2965, 0, 6, true, 1), case(4, 1794182400, 2966, 0, 0, true, 2),
        case(4, 1794614399, 2966, 0, 4, true, 2), case(4, 1794614400, 2966, 0, 5, true, 2),
        case(4, 1794787200, 2967, 0, 0, true, 3), case(4, 1802390400, 2979, 0, 4, true, 3),
        case(5, 0, 0, 0, 0, false, 0), case(5, 345599, 0, 0, 0, false, 0),
        case(5, 345600, 0, 0, 0, true, 0), case(5, 431999, 0, 0, 0, true, 0),
        case(5, 432000, 0, 0, 1, true, 0), case(5, 691199, 0, 0, 3, true, 0),
        case(5, 691200, 0, 0, 4, true, 0), case(5, 777600, 0, 0, 5, true, 0),
        case(5, 950399, 0, 0, 6, true, 0), case(5, 950400, 1, 0, 0, true, 1),
        case(5, 1796083200, 2969, 0, 1, true, 1), case(5, 1796428799, 2969, 0, 4, true, 1),
        case(5, 1796342400, 2969, 0, 4, true, 1), case(5, 1794182399, 2965, 0, 6, true, 1),
        case(5, 1794182400, 2966, 0, 0, true, 2), case(5, 1794614399, 2966, 0, 4, true, 2),
        case(5, 1794614400, 2966, 0, 5, true, 2), case(5, 1794787200, 2967, 0, 0, true, 3),
        case(5, 1802390400, 2979, 0, 4, true, 3), case(6, 0, 0, 0, 0, false, 0),
        case(6, 345599, 0, 0, 0, false, 0), case(6, 345600, 0, 0, 0, false, 0),
        case(6, 431999, 0, 0, 0, false, 0), case(6, 432000, 0, 0, 1, false, 0),
        case(6, 691199, 0, 0, 3, false, 0), case(6, 691200, 0, 1, 4, false, 0),
        case(6, 777600, 0, 1, 5, false, 0), case(6, 950399, 0, 1, 6, false, 0),
        case(6, 950400, 1, 0, 0, false, 1), case(6, 1796083200, 2969, 0, 1, false, 1),
        case(6, 1796428799, 2969, 1, 4, false, 1), case(6, 1796342400, 2969, 1, 4, false, 1),
        case(6, 1794182399, 2965, 1, 6, false, 1), case(6, 1794182400, 2966, 0, 0, true, 2),
        case(6, 1794614399, 2966, 1, 4, true, 2), case(6, 1794614400, 2966, 1, 5, false, 2),
        case(6, 1794787200, 2967, 0, 0, false, 3), case(6, 1802390400, 2979, 1, 4, true, 3),
    ]
}
// End of parity_cases

#[test]
fn test_clock_parity() {
    for c in parity_cases() {
        let s = calendar(c.calendar);
        assert_eq!(period_at(s, c.now), c.period);
        assert_eq!(phase_at(s, c.now), c.phase);
        assert_eq!(day_in_period(s, c.now), c.day);
        assert_eq!(is_open(s, c.now), c.open);
        assert_eq!(variant(c.period, 4), c.variant);
    }
}

#[test]
fn test_clock_parity_through_the_component() {
    let host = deploy();
    for c in parity_cases() {
        if c.calendar != 6 {
            assert_eq!(host.period_at(c.calendar, c.now), c.period);
            assert_eq!(host.phase_at(c.calendar, c.now), c.phase);
            assert_eq!(host.day_in_period(c.calendar, c.now), c.day);
            assert_eq!(host.is_open(c.calendar, c.now), c.open);
            assert_eq!(views(host).clock_at(c.calendar, c.now), (c.period, c.phase, c.day, c.open));
        }
    }
}

/// The season calendar stored as the next schedule from its period 0: the felt reads it there.
#[test]
fn test_clock_parity_of_the_season_through_the_felt() {
    // Period 0 from the epoch, 4 days long: period 1 starts on Monday 1970-01-05
    let before = Schedule { origin: 0, period: 345600, phase_day_1: 0, ..default_of(KIND_JOUST) };
    let word = SlotPacking::pack(Slot { current: before, until: 1, next: season_from_origin() });
    for c in parity_cases() {
        if c.calendar == 6 && c.now >= FIRST_MONDAY_S {
            let s = schedule_at(word, c.now);
            assert_eq!(s, season_from_origin());
            assert_eq!(period_at(s, c.now), c.period + 1);
            assert_eq!(is_open(s, c.now), c.open);
        }
    }
}

/// `season_calendar` numbered from 1, to sit behind a weekly schedule numbered from 0.
fn season_from_origin() -> Schedule {
    Schedule { since: 1, phase_of_cycle: 3, ..season_calendar() }
}

// Packing

fn full_schedule(origin: u64, since: u32, base: u8) -> Schedule {
    Schedule {
        origin,
        since,
        period: 0xffffff - base.into(),
        window_days: 0xff - base,
        phase_day_1: 0xf1 - base,
        phase_day_2: 0xf2 - base,
        phase_day_3: 0xf3 - base,
        phase_day_4: 0xf4 - base,
        every: 0xff - base,
        phase_of_cycle: 0xfe - base,
    }
}

fn full() -> Slot {
    let current = full_schedule(0xffffffffff, 0xfffff0, 0);
    let until = 0xfffff2;
    let next = full_schedule(starts_at(current, until), until, 3);
    Slot { current, until, next }
}

#[test]
fn test_packing_round_trips() {
    let slot = full();
    assert_eq!(SlotPacking::unpack(SlotPacking::pack(slot)), slot);
    let current = default_of(KIND_JOUST);
    let next = Schedule { origin: starts_at(current, 7), since: 7, ..season_calendar() };
    let small = Slot { current, until: 7, next };
    assert_eq!(SlotPacking::unpack(SlotPacking::pack(small)), small);
    let alone = Slot { current, until: 0, next: current };
    assert_eq!(SlotPacking::unpack(SlotPacking::pack(alone)), alone);
}

#[test]
fn test_packing_fields_do_not_overlap() {
    // Each field alone at its maximum reads back alone
    let zero = Schedule {
        origin: 0,
        since: 0,
        period: 0,
        window_days: 0,
        phase_day_1: 0,
        phase_day_2: 0,
        phase_day_3: 0,
        phase_day_4: 0,
        every: 0,
        phase_of_cycle: 0,
    };
    let f = full_schedule(0xffffffffff, 0xffffff, 0);
    let singles = array![
        Schedule { origin: f.origin, ..zero }, Schedule { since: f.since, ..zero },
        Schedule { period: f.period, ..zero }, Schedule { window_days: f.window_days, ..zero },
        Schedule { phase_day_1: f.phase_day_1, ..zero },
        Schedule { phase_day_2: f.phase_day_2, ..zero },
        Schedule { phase_day_3: f.phase_day_3, ..zero },
        Schedule { phase_day_4: f.phase_day_4, ..zero }, Schedule { every: f.every, ..zero },
        Schedule { phase_of_cycle: f.phase_of_cycle, ..zero },
    ];
    for s in singles {
        let current = Slot { current: s, until: 0, next: s };
        assert_eq!(SlotPacking::unpack(SlotPacking::pack(current)), current);
        // As the next schedule, behind a current one of period 1 from 0 (its origin is `until`)
        let base = Schedule { period: 1, ..zero };
        let next = Schedule { origin: 0xffffff, since: 0xffffff, ..s };
        let behind = Slot { current: base, until: 0xffffff, next };
        assert_eq!(SlotPacking::unpack(SlotPacking::pack(behind)), behind);
    }
    assert_eq!(SlotPacking::unpack(0).current.period, 0);
}

#[test]
fn test_packing_reads_pick_the_schedule_in_force() {
    let slot = full();
    let word = SlotPacking::pack(slot);
    let switch = slot.next.origin;
    assert_eq!(schedule_at(word, switch - 1), slot.current);
    assert_eq!(schedule_at(word, switch), slot.next);
    assert_eq!(schedule_of_period(word, slot.until - 1), slot.current);
    assert_eq!(schedule_of_period(word, slot.until), slot.next);
}

/// A slot and its felt: the current schedule's fields, `until`, the next one's stored fields (its
/// origin and since follow from `until`; with `until` 0 they repeat the current one's).
fn felt_case(
    origin: u64,
    since: u32,
    period: u32,
    window_days: u8,
    phase_day_1: u8,
    phase_day_2: u8,
    phase_day_3: u8,
    phase_day_4: u8,
    every: u8,
    phase_of_cycle: u8,
    until: u32,
    next_period: u32,
    next_window_days: u8,
    next_phase_day_1: u8,
    next_phase_day_2: u8,
    next_phase_day_3: u8,
    next_phase_day_4: u8,
    next_every: u8,
    next_phase_of_cycle: u8,
    felt: felt252,
) -> (Slot, felt252) {
    let current = Schedule {
        origin,
        since,
        period,
        window_days,
        phase_day_1,
        phase_day_2,
        phase_day_3,
        phase_day_4,
        every,
        phase_of_cycle,
    };
    let (next_origin, next_since) = if until == 0 {
        (origin, since)
    } else {
        (starts_at(current, until), until)
    };
    let next = Schedule {
        origin: next_origin,
        since: next_since,
        period: next_period,
        window_days: next_window_days,
        phase_day_1: next_phase_day_1,
        phase_day_2: next_phase_day_2,
        phase_day_3: next_phase_day_3,
        phase_day_4: next_phase_day_4,
        every: next_every,
        phase_of_cycle: next_phase_of_cycle,
    };
    (Slot { current, until, next }, felt)
}

/// The felts game-core's decoder reads (`packages/game-core/__tests__/schedule-felt.test.ts`
/// parses this list): the Joust's default alone, the Expedition's default with the season calendar
/// from week 2980, the season behind a 4-day period 0, and every field at its maximum.
fn felt_cases() -> Array<(Slot, felt252)> {
    array![
        felt_case(
            345600,
            0,
            604800,
            0,
            4,
            0,
            0,
            0,
            1,
            0,
            0,
            604800,
            0,
            4,
            0,
            0,
            0,
            1,
            0,
            0x10000000400093a8000000000040100093a800000000000000000054600,
        ),
        felt_case(
            345600,
            0,
            604800,
            0,
            0,
            0,
            0,
            0,
            1,
            0,
            2980,
            604800,
            5,
            4,
            0,
            0,
            0,
            13,
            2,
            0x20d0000000405093a8000000000000100093a80000ba40000000000054600,
        ),
        felt_case(
            0,
            0,
            345600,
            0,
            0,
            0,
            0,
            0,
            1,
            0,
            1,
            604800,
            5,
            4,
            0,
            0,
            0,
            13,
            3,
            0x30d0000000405093a80000000000001000546000000010000000000000000,
        ),
        felt_case(
            0xffffffffff,
            0xfffff0,
            0xffffff,
            0xff,
            0xf1,
            0xf2,
            0xf3,
            0xf4,
            0xff,
            0xfe,
            0xfffff2,
            0xfffffc,
            0xfc,
            0xee,
            0xef,
            0xf0,
            0xf1,
            0xfc,
            0xfb,
            0xfbfcf1f0efeefcfffffcfef4f3f2f1fffffffffffffff2fffff0ffffffffff,
        ),
    ]
}
// End of felt_cases

#[test]
fn test_felt_cases() {
    for (slot, felt) in felt_cases() {
        assert_eq!(SlotPacking::pack(slot), felt);
        assert_eq!(SlotPacking::unpack(felt), slot);
    }
    // The Expedition's case is the felt `set_schedule` writes (`test_one_felt_per_kind`)
    let cases = felt_cases();
    let (slot, _) = *cases.at(1);
    assert_eq!(
        slot, Slot { current: default_of(KIND_EXPEDITION), until: 2_980, next: season_from(2_980) },
    );
}

// The pure clock

#[test]
fn test_defaults_are_valid_weekly_calendars() {
    let mut kind = 1;
    while kind <= 5 {
        let s = default_of(kind);
        assert!(is_valid(s));
        assert_eq!(s.origin, FIRST_MONDAY_S);
        assert_eq!(s.period, WEEK_S);
        assert_eq!(s.window_days, 0);
        kind += 1;
    }
    assert!(is_valid(season_calendar()));
}

#[test]
#[should_panic(expected: 'Schedule: unknown kind')]
fn test_default_of_unknown_kind() {
    default_of(6);
}

#[test]
fn test_validity() {
    let s = season_calendar();
    assert!(!is_valid(Schedule { period: 0, ..s }));
    assert!(!is_valid(Schedule { period: 0x1000000, ..s }));
    assert!(!is_valid(Schedule { window_days: 8, ..s }));
    assert!(is_valid(Schedule { window_days: 7, ..s }));
    assert!(is_valid(Schedule { window_days: 0, ..s }));
    assert!(!is_valid(Schedule { every: 0, phase_of_cycle: 0, ..s }));
    assert!(!is_valid(Schedule { phase_of_cycle: 13, ..s }));
    assert!(!is_valid(Schedule { origin: 0x10000000000, ..s }));
    assert!(!is_valid(Schedule { since: 0x1000000, ..s }));
    // Phases: increasing, inside the period, no gap
    assert!(!is_valid(Schedule { phase_day_1: 7, ..s }));
    assert!(!is_valid(Schedule { phase_day_2: 3, ..s }));
    assert!(!is_valid(Schedule { phase_day_1: 0, phase_day_2: 3, ..s }));
    assert!(!is_valid(Schedule { phase_day_2: 5, phase_day_3: 0, phase_day_4: 6, ..s }));
    assert!(
        is_valid(Schedule { phase_day_1: 1, phase_day_2: 2, phase_day_3: 3, phase_day_4: 6, ..s }),
    );
    // A period shorter than a day: open all of it, no phase
    let hourly = Schedule { period: 3600, window_days: 0, phase_day_1: 0, ..s };
    assert!(is_valid(hourly));
    assert!(!is_valid(Schedule { window_days: 1, ..hourly }));
}

#[test]
fn test_four_phases() {
    let s = Schedule {
        phase_day_1: 1, phase_day_2: 2, phase_day_3: 3, phase_day_4: 6, ..season_calendar(),
    };
    let start = starts_at(s, 10);
    assert_eq!(phase_at(s, start), 0);
    assert_eq!(phase_at(s, start + DAY_S - 1), 0);
    assert_eq!(phase_at(s, start + DAY_S), 1);
    assert_eq!(phase_at(s, start + 2 * DAY_S), 2);
    assert_eq!(phase_at(s, start + 6 * DAY_S - 1), 3);
    assert_eq!(phase_at(s, start + 6 * DAY_S), 4);
    assert_eq!(phase_at(s, ends_at(s, 10)), 0);
}

#[test]
fn test_starts_and_ends_carry_the_numbering() {
    let s = Schedule { origin: 1_000_000, since: 40, ..season_calendar() };
    assert_eq!(starts_at(s, 40), 1_000_000);
    assert_eq!(ends_at(s, 40), 1_000_000 + WEEK_S.into());
    assert_eq!(period_at(s, 1_000_000 - 1), 40);
    assert!(!is_open(s, 1_000_000 - 1));
    assert_eq!(period_at(s, ends_at(s, 41) - 1), 41);
    assert_eq!(period_at(s, ends_at(s, 41)), 42);
    // Period 41 is index 2 of 13: open its first 5 days
    assert!(is_open(s, starts_at(s, 41)));
    assert!(is_open(s, starts_at(s, 41) + 5 * DAY_S - 1));
    assert!(!is_open(s, starts_at(s, 41) + 5 * DAY_S));
    assert!(!is_open(s, starts_at(s, 42)));
}

#[test]
#[should_panic(expected: 'Schedule: before since')]
fn test_starts_at_before_since() {
    starts_at(Schedule { since: 40, ..season_calendar() }, 39);
}

#[test]
#[should_panic(expected: 'Schedule: zero count')]
fn test_variant_of_zero_count() {
    variant(3, 0);
}

// The component on a test host

fn deploy() -> IScheduleProbeDispatcher {
    let class = declare("ScheduleHost").unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into()]).unwrap();
    IScheduleProbeDispatcher { contract_address: address }
}

fn views(host: IScheduleProbeDispatcher) -> ISchedulableDispatcher {
    ISchedulableDispatcher { contract_address: host.contract_address }
}

fn admin(host: IScheduleProbeDispatcher) -> ISchedulableAdminDispatcher {
    ISchedulableAdminDispatcher { contract_address: host.contract_address }
}

fn set_as_owner(host: IScheduleProbeDispatcher, kind: u8, schedule: Schedule) {
    start_cheat_caller_address(host.contract_address, OWNER());
    admin(host).set_schedule(kind, schedule);
    stop_cheat_caller_address(host.contract_address);
}

/// The season calendar from period `since` of the weekly default (the same boundaries).
fn season_from(since: u32) -> Schedule {
    Schedule { origin: starts_at(default_of(KIND_EXPEDITION), since), since, ..season_calendar() }
}

/// Every answer of `kind` at `t`, and the bounds of its period.
fn answers(host: IScheduleProbeDispatcher, kind: u8, t: u64) -> (u32, u8, u32, bool, u64, u64) {
    let (period, phase, day, open) = views(host).clock_at(kind, t);
    (period, phase, day, open, host.starts_at(kind, period), host.ends_at(kind, period))
}

#[test]
fn test_unset_kinds_read_the_defaults() {
    let host = deploy();
    assert_eq!(views(host).schedule(KIND_JOUST), 0);
    assert_eq!(host.schedule_at(KIND_JOUST, 1_800_000_000), default_of(KIND_JOUST));
    assert_eq!(host.starts_at(KIND_TOURNAMENT, 2_900), FIRST_MONDAY_S + 2_900 * WEEK_S.into());
    assert_eq!(host.ends_at(KIND_TOURNAMENT, 2_900), FIRST_MONDAY_S + 2_901 * WEEK_S.into());
    assert_eq!(IOwnableDispatcher { contract_address: host.contract_address }.owner(), OWNER());
}

#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_set_schedule_owner_only() {
    let host = deploy();
    start_cheat_block_timestamp_global(1_800_000_000);
    start_cheat_caller_address(host.contract_address, OTHER());
    admin(host).set_schedule(KIND_EXPEDITION, season_from(3_000));
}

#[test]
#[should_panic(expected: 'Schedule: unknown kind')]
fn test_set_schedule_unknown_kind() {
    let host = deploy();
    set_as_owner(host, 6, season_from(3_000));
}

#[test]
#[should_panic(expected: 'Schedule: invalid')]
fn test_set_schedule_invalid() {
    let host = deploy();
    set_as_owner(host, KIND_EXPEDITION, Schedule { window_days: 8, ..season_from(3_000) });
}

#[test]
#[should_panic(expected: 'Schedule: not a boundary')]
fn test_set_schedule_off_a_boundary() {
    let host = deploy();
    start_cheat_block_timestamp_global(1_800_000_000);
    let s = season_from(3_000);
    set_as_owner(host, KIND_EXPEDITION, Schedule { origin: s.origin + 1, ..s });
}

/// One felt per kind: the storage of a kind is one slot, and nothing else is written.
#[test]
fn test_one_felt_per_kind() {
    let host = deploy();
    start_cheat_block_timestamp_global(1_800_000_000);
    set_as_owner(host, KIND_EXPEDITION, season_from(2_980));
    let felt = views(host).schedule(KIND_EXPEDITION);
    let stored = load(
        host.contract_address, map_entry_address(selector!("schedules"), array![3].span()), 1,
    );
    assert_eq!(*stored.at(0), felt);
    let unpacked: Slot = SlotPacking::unpack(felt);
    assert_eq!(unpacked.current, default_of(KIND_EXPEDITION));
    assert_eq!(unpacked.until, 2_980);
    assert_eq!(unpacked.next, season_from(2_980));
}

/// The boundary second: one second before period `p + 1` starts, a change from `p + 1` passes,
/// and period `p` keeps its end; at its first second, it is refused.
#[test]
fn test_change_at_the_boundary_second() {
    let host = deploy();
    let weekly = default_of(KIND_EXPEDITION);
    let p = 2_967;
    let boundary = ends_at(weekly, p);
    start_cheat_block_timestamp_global(boundary - 1);
    let mut spy = spy_events();
    set_as_owner(host, KIND_EXPEDITION, season_from(p + 1));
    let slot = SlotPacking::pack(Slot { current: weekly, until: p + 1, next: season_from(p + 1) });
    spy
        .assert_emitted(
            @array![
                (
                    host.contract_address,
                    ScheduleHost::Event::SchedulableEvent(
                        ScheduleEvent::ScheduleSet(ScheduleSet { kind: KIND_EXPEDITION, slot }),
                    ),
                ),
            ],
        );
    // Period p is untouched: same start, same end, still open (weekly), its last second
    assert_eq!(host.period_at(KIND_EXPEDITION, boundary - 1), p);
    assert_eq!(host.starts_at(KIND_EXPEDITION, p), starts_at(weekly, p));
    assert_eq!(host.ends_at(KIND_EXPEDITION, p), boundary);
    assert!(host.is_open(KIND_EXPEDITION, boundary - 1));
    assert_eq!(host.day_in_period(KIND_EXPEDITION, boundary - 1), 6);
    // From the boundary, the season calendar: period p + 1 = 2968 is index 4 of 13, closed
    assert_eq!(host.period_at(KIND_EXPEDITION, boundary), p + 1);
    assert_eq!(host.starts_at(KIND_EXPEDITION, p + 1), boundary);
    assert!(!host.is_open(KIND_EXPEDITION, boundary));
    assert_eq!(host.schedule_at(KIND_EXPEDITION, boundary), season_from(p + 1));
    // The Joust, another kind, is untouched
    assert!(host.is_open(KIND_JOUST, boundary));
}

#[test]
#[should_panic(expected: 'Schedule: period started')]
fn test_change_refused_once_the_period_started() {
    let host = deploy();
    let p = 2_967;
    start_cheat_block_timestamp_global(ends_at(default_of(KIND_EXPEDITION), p));
    set_as_owner(host, KIND_EXPEDITION, season_from(p + 1));
}

/// The review's regressions: after the switch (its first second and later), the past keeps the
/// answers it had, and the last period of the schedule before stays readable.
#[test]
fn test_the_past_keeps_its_answers_across_the_switch() {
    let host = deploy();
    let weekly = default_of(KIND_EXPEDITION);
    let boundary = starts_at(weekly, 2_968);
    start_cheat_block_timestamp_global(starts_at(weekly, 2_967));
    let before = (
        answers(host, KIND_EXPEDITION, boundary - 1),
        answers(host, KIND_EXPEDITION, starts_at(weekly, 2_967)),
    );
    set_as_owner(host, KIND_EXPEDITION, season_from(2_968));
    assert_eq!(before.0, (2_967, 0, 6, true, starts_at(weekly, 2_967), boundary));
    let mut t = boundary;
    for _ in 0..3_u8 {
        start_cheat_block_timestamp_global(t);
        assert_eq!(answers(host, KIND_EXPEDITION, boundary - 1), before.0);
        assert_eq!(answers(host, KIND_EXPEDITION, starts_at(weekly, 2_967)), before.1);
        assert_eq!(host.ends_at(KIND_EXPEDITION, 2_967), boundary);
        t += 40 * DAY_S;
    }
}

#[test]
fn test_a_later_period_and_a_replaced_change() {
    let host = deploy();
    let weekly = default_of(KIND_COLOSSUS);
    start_cheat_block_timestamp_global(starts_at(weekly, 2_967));
    set_as_owner(host, KIND_COLOSSUS, season_from(2_980));
    // Not started: replaced by a change from an earlier period, still not started
    set_as_owner(host, KIND_COLOSSUS, season_from(2_970));
    assert_eq!(host.period_at(KIND_COLOSSUS, starts_at(weekly, 2_970) - 1), 2_969);
    assert!(host.is_open(KIND_COLOSSUS, starts_at(weekly, 2_970) - 1));
    assert_eq!(host.schedule_at(KIND_COLOSSUS, starts_at(weekly, 2_970)), season_from(2_970));
    // 2_970 % 13 == 6: closed; 2_979 % 13 == 2: open, its phase 1 from day 4
    assert!(!host.is_open(KIND_COLOSSUS, starts_at(weekly, 2_970)));
    assert!(host.is_open(KIND_COLOSSUS, starts_at(weekly, 2_979)));
    assert_eq!(host.phase_at(KIND_COLOSSUS, starts_at(weekly, 2_979) + 4 * DAY_S), 1);
}

/// A change made once the next schedule has started: that one becomes the schedule in force, its
/// periods keep their answers, and the new one follows at its boundary.
#[test]
fn test_a_change_after_a_started_one() {
    let host = deploy();
    let weekly = default_of(KIND_EXPEDITION);
    start_cheat_block_timestamp_global(starts_at(weekly, 2_967));
    set_as_owner(host, KIND_EXPEDITION, season_from(2_968));
    // In 2_990, back to the weekly calendar from 2_991, at the season calendar's boundary
    let now = starts_at(weekly, 2_990);
    start_cheat_block_timestamp_global(now);
    let kept = answers(host, KIND_EXPEDITION, starts_at(weekly, 2_979));
    let back = Schedule { origin: starts_at(weekly, 2_991), since: 2_991, ..weekly };
    set_as_owner(host, KIND_EXPEDITION, back);
    let slot: Slot = SlotPacking::unpack(views(host).schedule(KIND_EXPEDITION));
    assert_eq!(slot, Slot { current: season_from(2_968), until: 2_991, next: back });
    assert_eq!(answers(host, KIND_EXPEDITION, starts_at(weekly, 2_979)), kept);
    assert_eq!(kept, (2_979, 0, 0, true, starts_at(weekly, 2_979), starts_at(weekly, 2_980)));
    assert!(!host.is_open(KIND_EXPEDITION, now));
    assert!(host.is_open(KIND_EXPEDITION, starts_at(weekly, 2_991)));
    assert_eq!(host.period_at(KIND_EXPEDITION, starts_at(weekly, 2_991)), 2_991);
}

/// The weekly schedule before 2_968 left the felt at the second change (in 2_990): a time in its
/// last period reverts (the indexer holds it, from `ScheduleSet`), and so does that period's end.
fn dropped_after_a_second_change() -> IScheduleProbeDispatcher {
    let host = deploy();
    let weekly = default_of(KIND_EXPEDITION);
    start_cheat_block_timestamp_global(starts_at(weekly, 2_967));
    set_as_owner(host, KIND_EXPEDITION, season_from(2_968));
    start_cheat_block_timestamp_global(starts_at(weekly, 2_990));
    let back = Schedule { origin: starts_at(weekly, 2_991), since: 2_991, ..weekly };
    set_as_owner(host, KIND_EXPEDITION, back);
    host
}

#[test]
#[should_panic(expected: 'Schedule: before its felt')]
fn test_a_time_before_the_felt_reverts() {
    let host = dropped_after_a_second_change();
    views(host).clock_at(KIND_EXPEDITION, starts_at(default_of(KIND_EXPEDITION), 2_967));
}

#[test]
#[should_panic(expected: 'Schedule: before since')]
fn test_a_period_before_the_felt_reverts() {
    let host = dropped_after_a_second_change();
    host.ends_at(KIND_EXPEDITION, 2_967);
}

/// The Joust in `Guild` and in `Trial`: set from one source, the views compare equal.
#[test]
fn test_two_contracts_set_from_one_source_compare_equal() {
    let guild = deploy();
    let trial = deploy();
    start_cheat_block_timestamp_global(1_800_000_000);
    let joust = default_of(KIND_JOUST);
    let p = period_at(joust, 1_800_000_000) + 1;
    let source = Schedule { origin: starts_at(joust, p), since: p, every: 2, ..joust };
    set_as_owner(guild, KIND_JOUST, source);
    assert_ne!(views(guild).schedule(KIND_JOUST), views(trial).schedule(KIND_JOUST));
    set_as_owner(trial, KIND_JOUST, source);
    assert_eq!(views(guild).schedule(KIND_JOUST), views(trial).schedule(KIND_JOUST));
}
