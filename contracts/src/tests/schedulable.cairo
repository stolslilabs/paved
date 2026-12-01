//! Schedulable (#1183): the packed felt, the pure clock, the parity with game-core's `clock.ts`
//! (`parity_cases` are the cases of `packages/game-core/__tests__/fixtures/clock-parity.json`,
//! which `clock.test.ts` checks against this file), and the component on a test host: the defaults,
//! the owner's change at the boundary second, the switch to the next schedule and its settling.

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
use paved::schedule::packing::{SchedulePacking, Slot, SlotPacking};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, spy_events,
    start_cheat_block_timestamp_global, start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn OTHER() -> ContractAddress {
    'OTHER'.try_into().unwrap()
}

/// An event every 13 weeks, in week 3 of 13 (index 2), open 5 days, a phase from Friday.
fn season_calendar() -> Schedule {
    Schedule {
        origin: 345600,
        period: 604800,
        window: 432000,
        phase_1: 345600,
        phase_2: 0,
        phase_3: 0,
        phase_4: 0,
        every: 13,
        phase_of_cycle: 2,
        since: 0,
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

/// The cases of `clock-parity.json`, in order: `case(calendar, now, period, phase, day, open,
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

// Packing

fn full() -> Slot {
    Slot {
        schedule: Schedule {
            origin: 0xffffffffff,
            period: 0xffffff,
            window: 0xfffffe,
            phase_1: 0xfffff1,
            phase_2: 0xfffff2,
            phase_3: 0xfffff3,
            phase_4: 0xfffff4,
            every: 0xff,
            phase_of_cycle: 0xfe,
            since: 0xfffffd,
        },
        until: 0xffffff,
    }
}

#[test]
fn test_packing_round_trips() {
    let slot = full();
    assert_eq!(SlotPacking::unpack(SlotPacking::pack(slot)), slot);
    let small = Slot { schedule: season_calendar(), until: 7 };
    assert_eq!(SlotPacking::unpack(SlotPacking::pack(small)), small);
    let s = default_of(KIND_JOUST);
    assert_eq!(SchedulePacking::unpack(SchedulePacking::pack(s)), s);
}

#[test]
fn test_packing_fields_do_not_overlap() {
    // Each field alone at its maximum reads back alone
    let zero = Schedule {
        origin: 0,
        period: 0,
        window: 0,
        phase_1: 0,
        phase_2: 0,
        phase_3: 0,
        phase_4: 0,
        every: 0,
        phase_of_cycle: 0,
        since: 0,
    };
    let f = full().schedule;
    let singles = array![
        Schedule { origin: f.origin, ..zero }, Schedule { period: f.period, ..zero },
        Schedule { window: f.window, ..zero }, Schedule { phase_1: f.phase_1, ..zero },
        Schedule { phase_2: f.phase_2, ..zero }, Schedule { phase_3: f.phase_3, ..zero },
        Schedule { phase_4: f.phase_4, ..zero }, Schedule { every: f.every, ..zero },
        Schedule { phase_of_cycle: f.phase_of_cycle, ..zero }, Schedule { since: f.since, ..zero },
    ];
    for s in singles {
        assert_eq!(SchedulePacking::unpack(SchedulePacking::pack(s)), s);
    }
    let until = Slot { schedule: zero, until: 0xffffff };
    assert_eq!(SlotPacking::unpack(SlotPacking::pack(until)), until);
    assert_eq!(SlotPacking::unpack(0).schedule.period, 0);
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
        assert_eq!(s.window, WEEK_S);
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
    assert!(!is_valid(Schedule { period: 0x1000000, window: 1, phase_1: 0, ..s }));
    assert!(!is_valid(Schedule { window: 0, ..s }));
    assert!(!is_valid(Schedule { window: s.period + 1, ..s }));
    assert!(!is_valid(Schedule { every: 0, phase_of_cycle: 0, ..s }));
    assert!(!is_valid(Schedule { phase_of_cycle: 13, ..s }));
    assert!(!is_valid(Schedule { origin: 0x10000000000, ..s }));
    assert!(!is_valid(Schedule { since: 0x1000000, ..s }));
    // Phases: increasing, inside the period, no gap
    assert!(!is_valid(Schedule { phase_1: s.period, ..s }));
    assert!(!is_valid(Schedule { phase_2: 100, ..s }));
    assert!(!is_valid(Schedule { phase_1: 0, phase_2: 100, ..s }));
    assert!(!is_valid(Schedule { phase_2: 400000, phase_3: 0, phase_4: 500000, ..s }));
    assert!(is_valid(Schedule { phase_1: 1, phase_2: 2, phase_3: 3, phase_4: s.period - 1, ..s }));
}

#[test]
fn test_four_phases() {
    let s = Schedule {
        phase_1: DAY_S.try_into().unwrap(),
        phase_2: 2 * 86400,
        phase_3: 3 * 86400,
        phase_4: 6 * 86400,
        ..season_calendar(),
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
    admin(host).set_schedule(kind, SchedulePacking::pack(schedule));
    stop_cheat_caller_address(host.contract_address);
}

/// The season calendar from period `since` of the weekly default (the same boundaries).
fn season_from(since: u32) -> Schedule {
    Schedule { origin: starts_at(default_of(KIND_EXPEDITION), since), since, ..season_calendar() }
}

#[test]
fn test_unset_kinds_read_the_defaults() {
    let host = deploy();
    assert_eq!(views(host).schedule(KIND_JOUST), (0, 0));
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
    admin(host).set_schedule(KIND_EXPEDITION, SchedulePacking::pack(season_from(3_000)));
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
    set_as_owner(host, KIND_EXPEDITION, Schedule { window: 0, ..season_from(3_000) });
}

#[test]
#[should_panic(expected: 'Schedule: invalid')]
fn test_set_schedule_refuses_a_felt_with_until() {
    let host = deploy();
    let felt = SlotPacking::pack(Slot { schedule: season_from(3_000), until: 3_001 });
    start_cheat_caller_address(host.contract_address, OWNER());
    admin(host).set_schedule(KIND_EXPEDITION, felt);
}

#[test]
#[should_panic(expected: 'Schedule: not a boundary')]
fn test_set_schedule_off_a_boundary() {
    let host = deploy();
    start_cheat_block_timestamp_global(1_800_000_000);
    let s = season_from(3_000);
    set_as_owner(host, KIND_EXPEDITION, Schedule { origin: s.origin + 1, ..s });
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
    spy
        .assert_emitted(
            @array![
                (
                    host.contract_address,
                    ScheduleHost::Event::SchedulableEvent(
                        ScheduleEvent::ScheduleSet(
                            ScheduleSet {
                                kind: KIND_EXPEDITION,
                                schedule: SchedulePacking::pack(season_from(p + 1)),
                            },
                        ),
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
    // 2_970 % 13 == 6: closed; 2_978 % 13 == 1; 2_979 % 13 == 2: open
    assert!(!host.is_open(KIND_COLOSSUS, starts_at(weekly, 2_970)));
    assert!(host.is_open(KIND_COLOSSUS, starts_at(weekly, 2_979)));
    assert_eq!(host.phase_at(KIND_COLOSSUS, starts_at(weekly, 2_979) + 4 * DAY_S), 1);
}

#[test]
fn test_settle_moves_a_started_change_and_changes_no_answer() {
    let host = deploy();
    let weekly = default_of(KIND_EXPEDITION);
    start_cheat_block_timestamp_global(starts_at(weekly, 2_967));
    set_as_owner(host, KIND_EXPEDITION, season_from(2_968));
    // Settling before the switch changes nothing
    admin(host).settle_schedule(KIND_EXPEDITION);
    let (slot, next) = views(host).schedule(KIND_EXPEDITION);
    assert_eq!(SlotPacking::unpack(slot), Slot { schedule: weekly, until: 2_968 });
    assert_eq!(next, SchedulePacking::pack(season_from(2_968)));
    // After the switch: anyone settles; every read answers the same
    let later = starts_at(weekly, 2_979) + 4 * DAY_S;
    start_cheat_block_timestamp_global(later);
    let before = (
        host.period_at(KIND_EXPEDITION, later),
        host.phase_at(KIND_EXPEDITION, later),
        host.is_open(KIND_EXPEDITION, later),
        host.starts_at(KIND_EXPEDITION, 2_979),
    );
    start_cheat_caller_address(host.contract_address, OTHER());
    admin(host).settle_schedule(KIND_EXPEDITION);
    stop_cheat_caller_address(host.contract_address);
    let (slot, _) = views(host).schedule(KIND_EXPEDITION);
    assert_eq!(SlotPacking::unpack(slot), Slot { schedule: season_from(2_968), until: 0 });
    let after = (
        host.period_at(KIND_EXPEDITION, later),
        host.phase_at(KIND_EXPEDITION, later),
        host.is_open(KIND_EXPEDITION, later),
        host.starts_at(KIND_EXPEDITION, 2_979),
    );
    assert_eq!(before, after);
    assert_eq!(after, (2_979, 1, true, starts_at(weekly, 2_979)));
}

#[test]
fn test_a_change_after_a_started_one_settles_it_first() {
    let host = deploy();
    let weekly = default_of(KIND_EXPEDITION);
    start_cheat_block_timestamp_global(starts_at(weekly, 2_967));
    set_as_owner(host, KIND_EXPEDITION, season_from(2_968));
    // In 2_990, back to the weekly calendar from 2_991, at the season calendar's boundary
    start_cheat_block_timestamp_global(starts_at(weekly, 2_990));
    let back = Schedule { origin: starts_at(weekly, 2_991), since: 2_991, ..weekly };
    set_as_owner(host, KIND_EXPEDITION, back);
    let (slot, _) = views(host).schedule(KIND_EXPEDITION);
    assert_eq!(SlotPacking::unpack(slot), Slot { schedule: season_from(2_968), until: 2_991 });
    assert!(!host.is_open(KIND_EXPEDITION, starts_at(weekly, 2_990)));
    assert!(host.is_open(KIND_EXPEDITION, starts_at(weekly, 2_991)));
    assert_eq!(host.period_at(KIND_EXPEDITION, starts_at(weekly, 2_991)), 2_991);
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
