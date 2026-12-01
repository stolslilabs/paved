//! Schedulable component: the events' calendar as configuration (#1183). Each contract that runs an
//! event embeds it and reads its schedule with no call: one storage read and the arithmetic of
//! `paved::schedule::clock`. The same kind may be configured in two contracts (the Joust in `Guild`
//! and `Trial`): the deployment sets both from one source, and `schedule` lets a test compare them.
//!
//! Storage, per kind: `schedules`, the schedule in force and `until`, the first period of the next
//! one (`schedule::packing::Slot`, one felt); `schedules_next`, that next schedule. A read takes
//! the slot alone until period `until` has started, then also the next schedule, until
//! `set_schedule` or `settle_schedule` moves it into the slot. An unset kind reads the client's
//! test calendar (`clock::default_of`). Why two felts: a schedule takes 224 bits, so two do not fit
//! one felt, and refusing a change while a period is open would refuse it for ever on a calendar
//! open all the time, as the default is.
//!
//! The features read the internal functions (`period_at`, `is_open`, `phase_at`, `day_in_period`,
//! `starts_at`, `ends_at`, and `clock::variant`). The ABI is small on purpose, as it is in every
//! host: the stored felts, one view of now, the owner's change and the settling.
//!
//! The owner's change applies from a period that has not started, at a boundary of the schedule in
//! force, so it never moves a started period.

#[starknet::interface]
pub trait ISchedulable<TContractState> {
    /// The stored felts of `kind`: the slot (schedule in force and `until`) and the next schedule
    /// (`schedule::packing`); 0 and 0 while unset (the default applies).
    fn schedule(self: @TContractState, kind: u8) -> (felt252, felt252);
    /// `kind` at `now`: its period, phase, day in the period, and whether it is open.
    fn clock_at(self: @TContractState, kind: u8, now: u64) -> (u32, u8, u32, bool);
}

#[starknet::interface]
pub trait ISchedulableAdmin<TContractState> {
    /// Owner only: `schedule` (packed, `schedule::packing::SchedulePacking`) applies from its
    /// period `since`, which has not started and starts at a boundary of the schedule in force
    /// (its `origin`). It replaces a next one not started.
    fn set_schedule(ref self: TContractState, kind: u8, schedule: felt252);
    /// Anyone: moves a next schedule whose first period has started into the slot, so that reads
    /// take one felt again. Changes no answer.
    fn settle_schedule(ref self: TContractState, kind: u8);
}

#[starknet::component]
pub mod SchedulableComponent {
    use paved::components::ownable::OwnableComponent;
    use paved::components::ownable::OwnableComponent::InternalTrait as OwnableInternalTrait;
    use paved::schedule::clock::{
        DAY_S, KIND_COUNT, Schedule, day_in_period, default_of, ends_at, is_open, is_valid,
        period_at, phase_at, phase_of, position, runs, starts_at,
    };
    use paved::schedule::packing::{SchedulePacking, Slot, SlotPacking};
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
        /// Per kind: the schedule in force and the first period of the next one.
        pub schedules: Map<u8, Slot>,
        /// Per kind: the next schedule, read once period `until` has started.
        pub schedules_next: Map<u8, Schedule>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        ScheduleSet: ScheduleSet,
    }

    /// `kind`'s schedule from period `since` (the packed schedule, `schedule::packing`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ScheduleSet {
        #[key]
        pub kind: u8,
        pub schedule: felt252,
    }

    #[embeddable_as(SchedulableImpl)]
    pub impl Schedulable<
        TContractState, +HasComponent<TContractState>,
    > of ISchedulable<ComponentState<TContractState>> {
        fn schedule(self: @ComponentState<TContractState>, kind: u8) -> (felt252, felt252) {
            (
                SlotPacking::pack(self.schedules.read(kind)),
                SchedulePacking::pack(self.schedules_next.read(kind)),
            )
        }

        fn clock_at(
            self: @ComponentState<TContractState>, kind: u8, now: u64,
        ) -> (u32, u8, u32, bool) {
            let s = self.at(kind, now);
            let (period, offset) = position(s, now);
            let day: u32 = (offset / DAY_S).try_into().unwrap();
            (
                period,
                phase_of(s, offset),
                day,
                now >= s.origin && runs(s, period) && offset < s.window.into(),
            )
        }
    }

    #[embeddable_as(SchedulableAdminImpl)]
    pub impl SchedulableAdmin<
        TContractState,
        +HasComponent<TContractState>,
        +Drop<TContractState>,
        impl Owner: OwnableComponent::HasComponent<TContractState>,
    > of ISchedulableAdmin<ComponentState<TContractState>> {
        fn set_schedule(ref self: ComponentState<TContractState>, kind: u8, schedule: felt252) {
            get_dep_component!(@self, Owner).assert_only_owner();
            // [Check] A schedule's own felt: no bit outside its fields (`until` is the slot's)
            let unpacked = SchedulePacking::unpack(schedule);
            assert(SchedulePacking::pack(unpacked) == schedule, errors::INVALID);
            self.set(kind, unpacked);
        }

        fn settle_schedule(ref self: ComponentState<TContractState>, kind: u8) {
            let now = get_block_timestamp();
            let slot = self.slot(kind);
            if slot.until != 0 && now >= starts_at(slot.schedule, slot.until) {
                self.settle(kind);
            }
        }
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        /// The schedule of `kind` that applies at `now`: one read, two after a change has started
        /// and before it is settled.
        fn at(self: @ComponentState<TContractState>, kind: u8, now: u64) -> Schedule {
            let slot = self.slot(kind);
            if slot.until != 0 && now >= starts_at(slot.schedule, slot.until) {
                return self.schedules_next.read(kind);
            }
            slot.schedule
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

        /// The schedule of `kind` that numbers period `period`.
        fn of_period(self: @ComponentState<TContractState>, kind: u8, period: u32) -> Schedule {
            let slot = self.slot(kind);
            if slot.until != 0 && period >= slot.until {
                return self.schedules_next.read(kind);
            }
            slot.schedule
        }

        /// The slot of `kind`, the default while unset.
        fn slot(self: @ComponentState<TContractState>, kind: u8) -> Slot {
            let slot = self.schedules.read(kind);
            if slot.schedule.period == 0 {
                return Slot { schedule: default_of(kind), until: 0 };
            }
            slot
        }

        /// Moves the next schedule into the slot.
        fn settle(ref self: ComponentState<TContractState>, kind: u8) {
            self.schedules.write(kind, Slot { schedule: self.schedules_next.read(kind), until: 0 });
        }

        /// Sets `kind`'s next schedule, with no access check (the host's or the admin's).
        fn set(ref self: ComponentState<TContractState>, kind: u8, schedule: Schedule) {
            // [Check] A known kind, a valid schedule
            assert(kind != 0 && kind <= KIND_COUNT, errors::UNKNOWN_KIND);
            assert(is_valid(schedule), errors::INVALID);
            // [Check] From a period not started, at a boundary of the schedule in force
            let now = get_block_timestamp();
            let mut slot = self.slot(kind);
            if slot.until != 0 && now >= starts_at(slot.schedule, slot.until) {
                slot = Slot { schedule: self.schedules_next.read(kind), until: 0 };
            }
            let current = slot.schedule;
            assert(schedule.since > period_at(current, now), errors::STARTED);
            assert(schedule.origin == starts_at(current, schedule.since), errors::NOT_A_BOUNDARY);
            // [Effect] The slot keeps the schedule in force until `since`
            self.schedules.write(kind, Slot { schedule: current, until: schedule.since });
            self.schedules_next.write(kind, schedule);
            self.emit(ScheduleSet { kind, schedule: SchedulePacking::pack(schedule) });
        }
    }
}
