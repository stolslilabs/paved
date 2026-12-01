//! The events' calendar as configuration (#1183): the pure arithmetic of one schedule, no storage.
//! `SchedulableComponent` stores one per event kind and answers with these functions; game-core's
//! `clock.ts` holds the same ones, checked by the parity fixture (`tests/schedulable.cairo`).
//!
//! A schedule cuts time into periods of `period` seconds from `origin`, the first second of period
//! `since`: period `p` starts at `origin + (p - since) * period`. Numbering carries over a change,
//! so an event's records keyed by period stay keyed. Inside a period the event is open during its
//! first `window` seconds, in the periods where `p % every == phase_of_cycle` (1 and 0: every
//! period). Up to four phase offsets split a period: the phase is the number of offsets reached (0
//! from the start); an offset of 0 is unused and ends the list. Before `origin`, a time reads as
//! period `since`, closed.

/// A day: `day_in_period` counts them from a period's start.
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

/// The bounds of the packed felt (`schedule::packing`): `origin` below 2^40, the lengths and
/// offsets below 2^24 seconds (194 days), `since` below 2^24 periods.
pub const ORIGIN_BOUND: u64 = 0x10000000000;
pub const SECONDS_BOUND: u32 = 0x1000000;
pub const PERIOD_BOUND: u32 = 0x1000000;

pub mod errors {
    pub const UNKNOWN_KIND: felt252 = 'Schedule: unknown kind';
    pub const INVALID: felt252 = 'Schedule: invalid';
    pub const BEFORE_SINCE: felt252 = 'Schedule: before since';
    pub const ZERO_COUNT: felt252 = 'Schedule: zero count';
}

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct Schedule {
    /// The first second of period `since`.
    pub origin: u64,
    /// A period's length, in seconds.
    pub period: u32,
    /// How long the event is open from a period's start, in seconds.
    pub window: u32,
    /// The phases' offsets from a period's start, increasing; 0: unused, and so are the next ones.
    pub phase_1: u32,
    pub phase_2: u32,
    pub phase_3: u32,
    pub phase_4: u32,
    /// The event runs in the periods `p` where `p % every == phase_of_cycle`.
    pub every: u8,
    pub phase_of_cycle: u8,
    /// The index of the period that starts at `origin`.
    pub since: u32,
}

/// A weekly event from Monday 1970-01-05, open all week, one phase offset (0: none).
fn weekly(phase_1: u32) -> Schedule {
    Schedule {
        origin: FIRST_MONDAY_S,
        period: WEEK_S,
        window: WEEK_S,
        phase_1,
        phase_2: 0,
        phase_3: 0,
        phase_4: 0,
        every: 1,
        phase_of_cycle: 0,
        since: 0,
    }
}

/// The client's test calendar: every event every week. The Joust registers Monday to Thursday and
/// plays from Friday (phase 1 at 4 days); the Tournament registers on Monday and plays one round a
/// day from Tuesday (phase 1 at 1 day, the round is `day_in_period`); the others have no phase.
pub fn default_of(kind: u8) -> Schedule {
    assert(kind != 0 && kind <= KIND_COUNT, errors::UNKNOWN_KIND);
    if kind == KIND_JOUST {
        weekly(4 * 86_400)
    } else if kind == KIND_TOURNAMENT {
        weekly(86_400)
    } else {
        weekly(0)
    }
}

/// Whether `s` fits its felt and reads consistently.
pub fn is_valid(s: Schedule) -> bool {
    if s.origin >= ORIGIN_BOUND || s.since >= PERIOD_BOUND {
        return false;
    }
    if s.period == 0 || s.period >= SECONDS_BOUND || s.window == 0 || s.window > s.period {
        return false;
    }
    if s.every == 0 || s.phase_of_cycle >= s.every {
        return false;
    }
    // Increasing inside the period; a 0 ends the list
    let (a, b, c, d) = (s.phase_1, s.phase_2, s.phase_3, s.phase_4);
    if a == 0 {
        return b == 0 && c == 0 && d == 0;
    }
    if a >= s.period {
        return false;
    }
    if b == 0 {
        return c == 0 && d == 0;
    }
    if b <= a || b >= s.period {
        return false;
    }
    if c == 0 {
        return d == 0;
    }
    if c <= b || c >= s.period {
        return false;
    }
    d == 0 || (d > c && d < s.period)
}

/// The period of `now` and the seconds since its start (0 before `origin`). One division.
#[inline]
pub fn position(s: Schedule, now: u64) -> (u32, u64) {
    if now < s.origin {
        return (s.since, 0);
    }
    let (index, offset) = DivRem::div_rem(
        now - s.origin, Into::<u32, u64>::into(s.period).try_into().unwrap(),
    );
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

pub fn is_open(s: Schedule, now: u64) -> bool {
    let (index, offset) = position(s, now);
    now >= s.origin && runs(s, index) && offset < s.window.into()
}

/// The phase of `offset` seconds into a period: the number of offsets reached, 0 to 4. No loop.
pub fn phase_of(s: Schedule, offset: u64) -> u8 {
    if s.phase_1 == 0 || offset < s.phase_1.into() {
        return 0;
    }
    if s.phase_2 == 0 || offset < s.phase_2.into() {
        return 1;
    }
    if s.phase_3 == 0 || offset < s.phase_3.into() {
        return 2;
    }
    if s.phase_4 == 0 || offset < s.phase_4.into() {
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
