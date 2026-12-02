//! Schedulable component: the events' calendar as configuration (#1183). Each contract that runs an
//! event embeds it and reads its schedule with no call: one storage read and the arithmetic of
//! `paved::schedule::clock`. The same kind may be configured in two contracts (the Joust in `Guild`
//! and `Trial`): the deployment sets both from one source, and `schedule` lets a test compare them.
//!
//! Storage: one felt per kind, `schedules` (`schedule::packing`): the schedule in force and the
//! next one from period `until`. Every read is that one felt. An unset kind (0) reads the client's
//! test calendar (`clock::default_of`).
//!
//! The owner's change applies from a period that has not started, at a boundary of the schedule
//! that applies now, so it never moves a started period: every answer the schedule in force gave
//! stays, the past included. A change made once the next schedule has started makes that one the
//! schedule in force and drops the one before it from the felt. A query before the schedule in
//! force then reverts (a time: 'Schedule: before its felt'; a period: 'Schedule: before since').
//! This follows the owner's rules of #1178: "one packed felt per key", "no list in storage is
//! walked", and "logs, rankings and histories are events, read by the indexer". So no history is
//! stored: each change emits `ScheduleSet` with the whole felt, and the indexer holds every past
//! schedule.
//!
//! The features read the internal functions (`period_at`, `is_open`, `phase_at`, `day_in_period`,
//! `starts_at`, `ends_at`, and `clock::variant`). The ABI is small on purpose, as it is in every
//! host: the felt, one view of now, and the owner's change.

use paved::schedule::clock::Schedule;

#[starknet::interface]
pub trait ISchedulable<TContractState> {
    /// The stored felt of `kind` (`schedule::packing`); 0 while unset (the default applies).
    fn schedule(self: @TContractState, kind: u8) -> felt252;
    /// `kind` at `now`: its period, phase, day in the period, and whether it is open.
    fn clock_at(self: @TContractState, kind: u8, now: u64) -> (u32, u8, u32, bool);
}

#[starknet::interface]
pub trait ISchedulableAdmin<TContractState> {
    /// Owner only: `schedule` applies from its period `since`, which has not started and starts at
    /// a boundary of the schedule that applies now (its `origin`). It replaces a next one that has
    /// not started.
    fn set_schedule(ref self: TContractState, kind: u8, schedule: Schedule);
}

#[starknet::component]
pub mod SchedulableComponent {
    use paved::components::ownable::OwnableComponent;
    use paved::components::ownable::OwnableComponent::InternalTrait as OwnableInternalTrait;
    use paved::schedule::clock::{
        DAY_S, KIND_COUNT, Schedule, day_in_period, default_of, ends_at, is_open, is_valid, open_at,
        period_at, phase_at, phase_of, position, starts_at,
    };
    use paved::schedule::packing::{Slot, SlotPacking, schedule_at, schedule_of_period};
    use starknet::get_block_timestamp;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use super::{ISchedulable, ISchedulableAdmin};

    pub mod errors {
        pub const UNKNOWN_KIND: felt252 = 'Schedule: unknown kind';
        pub const INVALID: felt252 = 'Schedule: invalid';
        pub const STARTED: felt252 = 'Schedule: period started';
        pub const NOT_A_BOUNDARY: felt252 = 'Schedule: not a boundary';
    }

    #[storage]
    pub struct Storage {
        /// Per kind: the schedule in force and the next one (`schedule::packing`), 0 while unset.
        pub schedules: Map<u8, felt252>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        ScheduleSet: ScheduleSet,
    }

    /// `kind`'s felt after a change: the schedule in force and the next one.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ScheduleSet {
        #[key]
        pub kind: u8,
        pub slot: felt252,
    }

    #[embeddable_as(SchedulableImpl)]
    pub impl Schedulable<
        TContractState, +HasComponent<TContractState>,
    > of ISchedulable<ComponentState<TContractState>> {
        fn schedule(self: @ComponentState<TContractState>, kind: u8) -> felt252 {
            self.schedules.read(kind)
        }

        fn clock_at(
            self: @ComponentState<TContractState>, kind: u8, now: u64,
        ) -> (u32, u8, u32, bool) {
            let s = self.at(kind, now);
            let (period, offset) = position(s, now);
            let day: u32 = (offset / DAY_S).try_into().unwrap();
            (period, phase_of(s, offset), day, now >= s.origin && open_at(s, period, offset))
        }
    }

    #[embeddable_as(SchedulableAdminImpl)]
    pub impl SchedulableAdmin<
        TContractState,
        +HasComponent<TContractState>,
        +Drop<TContractState>,
        impl Owner: OwnableComponent::HasComponent<TContractState>,
    > of ISchedulableAdmin<ComponentState<TContractState>> {
        fn set_schedule(ref self: ComponentState<TContractState>, kind: u8, schedule: Schedule) {
            get_dep_component!(@self, Owner).assert_only_owner();
            self.set(kind, schedule);
        }
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        /// The schedule of `kind` that applies at `now`: one read.
        fn at(self: @ComponentState<TContractState>, kind: u8, now: u64) -> Schedule {
            let word = self.schedules.read(kind);
            if word == 0 {
                return default_of(kind);
            }
            schedule_at(word, now)
        }

        /// The schedule of `kind` that numbers period `period`: one read.
        fn of_period(self: @ComponentState<TContractState>, kind: u8, period: u32) -> Schedule {
            let word = self.schedules.read(kind);
            if word == 0 {
                return default_of(kind);
            }
            schedule_of_period(word, period)
        }

        fn period_at(self: @ComponentState<TContractState>, kind: u8, now: u64) -> u32 {
            period_at(self.at(kind, now), now)
        }

        fn is_open(self: @ComponentState<TContractState>, kind: u8, now: u64) -> bool {
            is_open(self.at(kind, now), now)
        }

        fn phase_at(self: @ComponentState<TContractState>, kind: u8, now: u64) -> u8 {
            phase_at(self.at(kind, now), now)
        }

        fn day_in_period(self: @ComponentState<TContractState>, kind: u8, now: u64) -> u32 {
            day_in_period(self.at(kind, now), now)
        }

        fn starts_at(self: @ComponentState<TContractState>, kind: u8, period: u32) -> u64 {
            starts_at(self.of_period(kind, period), period)
        }

        fn ends_at(self: @ComponentState<TContractState>, kind: u8, period: u32) -> u64 {
            ends_at(self.of_period(kind, period), period)
        }

        /// Sets `kind`'s next schedule, with no access check (the host's or the admin's).
        fn set(ref self: ComponentState<TContractState>, kind: u8, schedule: Schedule) {
            // [Check] A known kind, a valid schedule
            assert(kind != 0 && kind <= KIND_COUNT, errors::UNKNOWN_KIND);
            assert(is_valid(schedule), errors::INVALID);
            // [Check] The schedule that applies now: the next one once it has started
            let now = get_block_timestamp();
            let word = self.schedules.read(kind);
            let current = if word == 0 {
                default_of(kind)
            } else {
                schedule_at(word, now)
            };
            // [Check] From a period not started, at one of its boundaries
            assert(schedule.since > period_at(current, now), errors::STARTED);
            assert(schedule.origin == starts_at(current, schedule.since), errors::NOT_A_BOUNDARY);
            // [Effect] One felt: the schedule that applies now until `since`, then the new one
            let slot = SlotPacking::pack(Slot { current, until: schedule.since, next: schedule });
            self.schedules.write(kind, slot);
            self.emit(ScheduleSet { kind, slot });
        }
    }
}
