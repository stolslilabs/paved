//! The one felt of an event kind (#1183): the schedule in force, and the next one from period
//! `until` (0: none). The next schedule starts at a boundary of the one in force, so its `origin`
//! (`starts_at(current, until)`) and its `since` (`until`) are not stored.
//!
//! Low 128 bits: `origin` [0, 40), `since` [40, 64), `until` [64, 88), the current `period`
//! [88, 112), `window_days` [112, 120), `every` [120, 128). High: the current phases (days, 8 bits
//! each) [0, 32), `phase_of_cycle` [32, 40); the next `period` [40, 64), `window_days` [64, 72),
//! phases [72, 104), `every` [104, 112), `phase_of_cycle` [112, 120). 248 bits. The felt 0 is an
//! unset kind.
//!
//! A read decodes the low half, picks the schedule that applies, and decodes only its part of the
//! high half.

use paved::schedule::clock::Schedule;

pub mod errors {
    pub const BEFORE_FELT: felt252 = 'Schedule: before its felt';
}

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct Slot {
    pub current: Schedule,
    /// The first period of `next`; 0: none (`next` is then `current`).
    pub until: u32,
    pub next: Schedule,
}

const P8: u128 = 0x100;
const P24: u128 = 0x1000000;
const P40: u128 = 0x10000000000;
const P8_NZ: NonZero<u128> = 0x100;
const P24_NZ: NonZero<u128> = 0x1000000;
const P40_NZ: NonZero<u128> = 0x10000000000;

/// The low bits of `word` below `pow`, shifted out of it.
#[inline(always)]
fn take(ref word: u128, pow: NonZero<u128>) -> u128 {
    let (rest, value) = DivRem::div_rem(word, pow);
    word = rest;
    value
}

/// The schedule of `w`, the current one or (`next`) the next one: the low half's fields are
/// decoded by the caller, the chosen part of the high half here.
#[inline(always)]
fn decode(
    mut high: u128,
    origin: u64,
    since: u32,
    until: u32,
    period: u32,
    window_days: u8,
    every: u8,
    next: bool,
) -> Schedule {
    if !next {
        let phase_day_1 = take(ref high, P8_NZ).try_into().unwrap();
        let phase_day_2 = take(ref high, P8_NZ).try_into().unwrap();
        let phase_day_3 = take(ref high, P8_NZ).try_into().unwrap();
        let phase_day_4 = take(ref high, P8_NZ).try_into().unwrap();
        let phase_of_cycle = take(ref high, P8_NZ).try_into().unwrap();
        return Schedule {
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
    }
    let mut rest = high / P40;
    let next_period = take(ref rest, P24_NZ).try_into().unwrap();
    let next_window = take(ref rest, P8_NZ).try_into().unwrap();
    let phase_day_1 = take(ref rest, P8_NZ).try_into().unwrap();
    let phase_day_2 = take(ref rest, P8_NZ).try_into().unwrap();
    let phase_day_3 = take(ref rest, P8_NZ).try_into().unwrap();
    let phase_day_4 = take(ref rest, P8_NZ).try_into().unwrap();
    let next_every = take(ref rest, P8_NZ).try_into().unwrap();
    Schedule {
        origin: origin + Into::<u32, u64>::into(until - since) * period.into(),
        since: until,
        period: next_period,
        window_days: next_window,
        phase_day_1,
        phase_day_2,
        phase_day_3,
        phase_day_4,
        every: next_every,
        phase_of_cycle: rest.try_into().unwrap(),
    }
}

/// The schedule of `word` (not 0) that applies at `now`: the next one from its first second.
pub fn schedule_at(word: felt252, now: u64) -> Schedule {
    let w: u256 = word.into();
    let mut low = w.low;
    let origin: u64 = take(ref low, P40_NZ).try_into().unwrap();
    // Before the schedule in force: an earlier schedule, no longer in the felt (its events hold it)
    assert(now >= origin, errors::BEFORE_FELT);
    let since: u32 = take(ref low, P24_NZ).try_into().unwrap();
    let until: u32 = take(ref low, P24_NZ).try_into().unwrap();
    let period: u32 = take(ref low, P24_NZ).try_into().unwrap();
    let (every, window_days) = DivRem::div_rem(low, P8_NZ);
    let next = until != 0 && now >= origin + Into::<u32, u64>::into(until - since) * period.into();
    decode(
        w.high,
        origin,
        since,
        until,
        period,
        window_days.try_into().unwrap(),
        every.try_into().unwrap(),
        next,
    )
}

/// The schedule of `word` (not 0) that numbers period `index`.
pub fn schedule_of_period(word: felt252, index: u32) -> Schedule {
    let w: u256 = word.into();
    let mut low = w.low;
    let origin: u64 = take(ref low, P40_NZ).try_into().unwrap();
    let since: u32 = take(ref low, P24_NZ).try_into().unwrap();
    let until: u32 = take(ref low, P24_NZ).try_into().unwrap();
    let period: u32 = take(ref low, P24_NZ).try_into().unwrap();
    let (every, window_days) = DivRem::div_rem(low, P8_NZ);
    decode(
        w.high,
        origin,
        since,
        until,
        period,
        window_days.try_into().unwrap(),
        every.try_into().unwrap(),
        until != 0 && index >= until,
    )
}

/// The four phases of `s`, 32 bits, the first lowest.
fn phases_of(s: Schedule) -> u128 {
    let mut part: u128 = s.phase_day_4.into();
    part = part * P8 + s.phase_day_3.into();
    part = part * P8 + s.phase_day_2.into();
    part * P8 + s.phase_day_1.into()
}

pub impl SlotPacking of starknet::storage_access::StorePacking<Slot, felt252> {
    /// `next`'s `origin` and `since` are not stored: they must be `starts_at(current, until)` and
    /// `until` (`SchedulableComponent` checks it).
    fn pack(value: Slot) -> felt252 {
        let c = value.current;
        let n = value.next;
        let mut low: u128 = c.every.into();
        low = low * P8 + c.window_days.into();
        low = low * P24 + c.period.into();
        low = low * P24 + value.until.into();
        low = low * P24 + c.since.into();
        low = low * P40 + c.origin.into();
        let mut high: u128 = n.phase_of_cycle.into();
        high = high * P8 + n.every.into();
        high = high * 0x100000000 + phases_of(n);
        high = high * P8 + n.window_days.into();
        high = high * P24 + n.period.into();
        high = high * P8 + c.phase_of_cycle.into();
        high = high * 0x100000000 + phases_of(c);
        u256 { low, high }.try_into().unwrap()
    }

    fn unpack(value: felt252) -> Slot {
        let w: u256 = value.into();
        let mut low = w.low;
        let origin: u64 = take(ref low, P40_NZ).try_into().unwrap();
        let since: u32 = take(ref low, P24_NZ).try_into().unwrap();
        let until: u32 = take(ref low, P24_NZ).try_into().unwrap();
        let period: u32 = take(ref low, P24_NZ).try_into().unwrap();
        let (every, window_days) = DivRem::div_rem(low, P8_NZ);
        let (window_days, every) = (window_days.try_into().unwrap(), every.try_into().unwrap());
        let current = decode(w.high, origin, since, until, period, window_days, every, false);
        if until == 0 {
            return Slot { current, until: 0, next: current };
        }
        let next = decode(w.high, origin, since, until, period, window_days, every, true);
        Slot { current, until, next }
    }
}
