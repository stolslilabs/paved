//! The felt of a schedule (#1183). A `Slot` is the schedule in force with `until`, the period from
//! which the next schedule applies (0: none), so a read in steady state is this one felt.
//!
//! Low 128 bits: `origin` [0, 40), `period` [40, 64), `window` [64, 88), `phase_1` [88, 112),
//! `every` [112, 120), `phase_of_cycle` [120, 128). High: `phase_2` [0, 24), `phase_3` [24, 48),
//! `phase_4` [48, 72), `since` [72, 96), `until` [96, 120). 248 bits. The felt 0 is an unset
//! schedule (its period is 0).

use paved::schedule::clock::Schedule;

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct Slot {
    pub schedule: Schedule,
    /// The first period of the next schedule; 0: none.
    pub until: u32,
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

pub impl SlotPacking of starknet::storage_access::StorePacking<Slot, felt252> {
    fn pack(value: Slot) -> felt252 {
        let s = value.schedule;
        let mut low: u128 = s.phase_of_cycle.into();
        low = low * P8 + s.every.into();
        low = low * P24 + s.phase_1.into();
        low = low * P24 + s.window.into();
        low = low * P24 + s.period.into();
        low = low * P40 + s.origin.into();
        let mut high: u128 = value.until.into();
        high = high * P24 + s.since.into();
        high = high * P24 + s.phase_4.into();
        high = high * P24 + s.phase_3.into();
        high = high * P24 + s.phase_2.into();
        u256 { low, high }.try_into().unwrap()
    }

    fn unpack(value: felt252) -> Slot {
        let word: u256 = value.into();
        let mut low = word.low;
        let mut high = word.high;
        let origin = take(ref low, P40_NZ).try_into().unwrap();
        let period = take(ref low, P24_NZ).try_into().unwrap();
        let window = take(ref low, P24_NZ).try_into().unwrap();
        let phase_1 = take(ref low, P24_NZ).try_into().unwrap();
        let every = take(ref low, P8_NZ).try_into().unwrap();
        let phase_of_cycle = low.try_into().unwrap();
        let phase_2 = take(ref high, P24_NZ).try_into().unwrap();
        let phase_3 = take(ref high, P24_NZ).try_into().unwrap();
        let phase_4 = take(ref high, P24_NZ).try_into().unwrap();
        let since = take(ref high, P24_NZ).try_into().unwrap();
        let until = high.try_into().unwrap();
        Slot {
            schedule: Schedule {
                origin,
                period,
                window,
                phase_1,
                phase_2,
                phase_3,
                phase_4,
                every,
                phase_of_cycle,
                since,
            },
            until,
        }
    }
}

/// A schedule alone: the slot's felt with `until` 0.
pub impl SchedulePacking of starknet::storage_access::StorePacking<Schedule, felt252> {
    fn pack(value: Schedule) -> felt252 {
        SlotPacking::pack(Slot { schedule: value, until: 0 })
    }

    fn unpack(value: felt252) -> Schedule {
        SlotPacking::unpack(value).schedule
    }
}
