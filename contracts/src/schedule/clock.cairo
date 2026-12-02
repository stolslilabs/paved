//! The events' calendar as configuration (#1183): the pure arithmetic of one schedule, no storage.
//! `SchedulableComponent` stores one per event kind and answers with these functions; game-core's
//! `clock.ts` holds the same ones, checked by the parity fixture (`tests/schedulable.cairo`).
//!
//! A schedule cuts time into periods of `period` seconds from `origin`, the first second of period
//! `since`: period `p` starts at `origin + (p - since) * period`. Numbering carries over a change,
//! so an event's records keyed by period stay keyed. Inside a period the event is open during its
//! first `window_days` days (0: the whole period), in the periods where `p % every ==
//! phase_of_cycle` (1 and 0: every period). Up to four phase offsets, in days from a period's
//! start, split it: the phase is the number of offsets reached (0 from the start); an offset of 0
//! is unused and ends the list. Before `origin`, a time reads as period `since`, closed, phase 0,
//! day 0.
//!
//! The window and the phases are whole days so that the schedule in force and the next one fit one
//! felt (`schedule::packing`): in seconds, one schedule takes 224 bits.

/// A day: the unit of the window, of the phases and of `day_in_period`.
pub const DAY_S: u64 = 86_400;
/// A week, the period of the client's test calendar.
pub const WEEK_S: u32 = 604_800;
/// Monday 1970-01-05 00:00 UTC, week 0 of the client (`FIRST_MONDAY_S` of game-core's events).
pub const FIRST_MONDAY_S: u64 = 345_600;

/// The event kinds (the `Organiser` port's `kind`). A kind may be configured in several contracts.
pub const KIND_JOUST: u8 = 1;
pub const KIND_TOURNAMENT: u8 = 2;
pub const KIND_EXPEDITION: u8 = 3;
pub const KIND_MASTERPIECE: u8 = 4;
pub const KIND_COLOSSUS: u8 = 5;
pub const KIND_COUNT: u8 = 5;

/// The bounds of the packed felt (`schedule::packing`): `origin` below 2^40 seconds, `period`
/// below 2^24 seconds (194 days), period indices below 2^24.
pub const ORIGIN_BOUND: u64 = 0x10000000000;
pub const SECONDS_BOUND: u32 = 0x1000000;
pub const PERIOD_BOUND: u32 = 0x1000000;

pub mod errors {
    pub const UNKNOWN_KIND: felt252 = 'Schedule: unknown kind';
    pub const BEFORE_SINCE: felt252 = 'Schedule: before since';
    pub const ZERO_COUNT: felt252 = 'Schedule: zero count';
}

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct Schedule {
    /// The first second of period `since`.
    pub origin: u64,
    /// The index of the period that starts at `origin`.
    pub since: u32,
    /// A period's length, in seconds.
    pub period: u32,
    /// How many days the event is open from a period's start; 0: the whole period.
    pub window_days: u8,
    /// The phases' offsets from a period's start, in days, increasing; 0: unused, and so are the
    /// next ones.
    pub phase_day_1: u8,
    pub phase_day_2: u8,
    pub phase_day_3: u8,
    pub phase_day_4: u8,
    /// The event runs in the periods `p` where `p % every == phase_of_cycle`.
    pub every: u8,
    pub phase_of_cycle: u8,
}

/// A weekly event from Monday 1970-01-05, open all week, one phase offset in days (0: none).
fn weekly(phase_day_1: u8) -> Schedule {
    Schedule {
        origin: FIRST_MONDAY_S,
        since: 0,
        period: WEEK_S,
        window_days: 0,
        phase_day_1,
        phase_day_2: 0,
        phase_day_3: 0,
        phase_day_4: 0,
        every: 1,
        phase_of_cycle: 0,
    }
}

/// The client's test calendar: every event every week. The Joust registers Monday to Thursday and
/// plays from Friday (phase 1 at day 4); the Tournament registers on Monday and plays one round a
/// day from Tuesday (phase 1 at day 1, the round is `day_in_period`); the others have no phase.
pub fn default_of(kind: u8) -> Schedule {
    assert(kind != 0 && kind <= KIND_COUNT, errors::UNKNOWN_KIND);
    if kind == KIND_JOUST {
        weekly(4)
    } else if kind == KIND_TOURNAMENT {
        weekly(1)
    } else {
        weekly(0)
    }
}

/// Whether `day` days fall inside a period of `period` seconds (strictly).
#[inline]
fn inside(day: u8, period: u32) -> bool {
    Into::<u8, u64>::into(day) * DAY_S < period.into()
}

/// Whether `s` fits its felt and reads consistently.
pub fn is_valid(s: Schedule) -> bool {
    if s.origin >= ORIGIN_BOUND || s.since >= PERIOD_BOUND {
        return false;
    }
    if s.period == 0 || s.period >= SECONDS_BOUND {
        return false;
    }
    if s.window_days != 0 && Into::<u8, u64>::into(s.window_days) * DAY_S > s.period.into() {
        return false;
    }
    if s.every == 0 || s.phase_of_cycle >= s.every {
        return false;
    }
    // Increasing inside the period; a 0 ends the list
    let (a, b, c, d) = (s.phase_day_1, s.phase_day_2, s.phase_day_3, s.phase_day_4);
    if a == 0 {
        return b == 0 && c == 0 && d == 0;
    }
    if !inside(a, s.period) {
        return false;
    }
    if b == 0 {
        return c == 0 && d == 0;
    }
    if b <= a || !inside(b, s.period) {
        return false;
    }
    if c == 0 {
        return d == 0;
    }
    if c <= b || !inside(c, s.period) {
        return false;
    }
    d == 0 || (d > c && inside(d, s.period))
}

/// The period of `now` and the seconds since its start (0 before `origin`). One division.
#[inline]
pub fn position(s: Schedule, now: u64) -> (u32, u64) {
    if now < s.origin {
        return (s.since, 0);
    }
    let period: NonZero<u64> = Into::<u32, u64>::into(s.period).try_into().unwrap();
    let (index, offset) = DivRem::div_rem(now - s.origin, period);
    (s.since + index.try_into().unwrap(), offset)
}

pub fn period_at(s: Schedule, now: u64) -> u32 {
    let (index, _) = position(s, now);
    index
}

/// Whether the event runs in period `index`.
#[inline]
pub fn runs(s: Schedule, index: u32) -> bool {
    index % s.every.into() == s.phase_of_cycle.into()
}

/// Whether the event is open `offset` seconds into period `index`.
#[inline]
pub fn open_at(s: Schedule, index: u32, offset: u64) -> bool {
    runs(s, index) && (s.window_days == 0 || offset < Into::<u8, u64>::into(s.window_days) * DAY_S)
}

pub fn is_open(s: Schedule, now: u64) -> bool {
    let (index, offset) = position(s, now);
    now >= s.origin && open_at(s, index, offset)
}

/// The phase of `offset` seconds into a period: the number of offsets reached, 0 to 4. No loop.
pub fn phase_of(s: Schedule, offset: u64) -> u8 {
    let day: u64 = offset / DAY_S;
    if s.phase_day_1 == 0 || day < s.phase_day_1.into() {
        return 0;
    }
    if s.phase_day_2 == 0 || day < s.phase_day_2.into() {
        return 1;
    }
    if s.phase_day_3 == 0 || day < s.phase_day_3.into() {
        return 2;
    }
    if s.phase_day_4 == 0 || day < s.phase_day_4.into() {
        return 3;
    }
    4
}

pub fn phase_at(s: Schedule, now: u64) -> u8 {
    let (_, offset) = position(s, now);
    phase_of(s, offset)
}

/// The day of `now` in its period, 0 on its first day.
pub fn day_in_period(s: Schedule, now: u64) -> u32 {
    let (_, offset) = position(s, now);
    (offset / DAY_S).try_into().unwrap()
}

/// The first second of period `index` (at least `since`).
pub fn starts_at(s: Schedule, index: u32) -> u64 {
    assert(index >= s.since, errors::BEFORE_SINCE);
    s.origin + Into::<u32, u64>::into(index - s.since) * s.period.into()
}

/// The first second after period `index`: the next one's start.
pub fn ends_at(s: Schedule, index: u32) -> u64 {
    starts_at(s, index) + s.period.into()
}

/// The content of period `index` among `count` turning ones (the client's `week % 4`).
pub fn variant(index: u32, count: u32) -> u32 {
    assert(count != 0, errors::ZERO_COUNT);
    index % count
}
