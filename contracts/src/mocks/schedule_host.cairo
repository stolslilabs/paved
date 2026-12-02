// TEST ONLY: never deploy this contract. It embeds `SchedulableComponent` the way an event's
// contract will (`Trial`, `Guild`, `Tournament`, `Voyage`, `Colossus`), for the snforge tests and
// the gas of its reads (#1183). `IScheduleProbe` exposes the internal reads the features use; an
// event's contract does not.

use paved::schedule::clock::Schedule;

#[starknet::interface]
pub trait IScheduleProbe<TContractState> {
    fn schedule_at(self: @TContractState, kind: u8, now: u64) -> Schedule;
    fn period_at(self: @TContractState, kind: u8, now: u64) -> u32;
    fn is_open(self: @TContractState, kind: u8, now: u64) -> bool;
    fn phase_at(self: @TContractState, kind: u8, now: u64) -> u8;
    fn day_in_period(self: @TContractState, kind: u8, now: u64) -> u32;
    fn starts_at(self: @TContractState, kind: u8, period: u32) -> u64;
    fn ends_at(self: @TContractState, kind: u8, period: u32) -> u64;
}

#[starknet::contract]
pub mod ScheduleHost {
    use paved::components::ownable::OwnableComponent;
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::schedulable::SchedulableComponent::InternalTrait;
    use paved::schedule::clock::Schedule;
    use starknet::ContractAddress;
    use super::IScheduleProbe;

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    component!(path: SchedulableComponent, storage: schedulable, event: SchedulableEvent);

    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    #[abi(embed_v0)]
    impl SchedulableImpl = SchedulableComponent::SchedulableImpl<ContractState>;
    #[abi(embed_v0)]
    impl SchedulableAdminImpl =
        SchedulableComponent::SchedulableAdminImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        schedulable: SchedulableComponent::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        SchedulableEvent: SchedulableComponent::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    #[abi(embed_v0)]
    impl ScheduleProbeImpl of IScheduleProbe<ContractState> {
        fn schedule_at(self: @ContractState, kind: u8, now: u64) -> Schedule {
            self.schedulable.at(kind, now)
        }

        fn period_at(self: @ContractState, kind: u8, now: u64) -> u32 {
            self.schedulable.period_at(kind, now)
        }

        fn is_open(self: @ContractState, kind: u8, now: u64) -> bool {
            self.schedulable.is_open(kind, now)
        }

        fn phase_at(self: @ContractState, kind: u8, now: u64) -> u8 {
            self.schedulable.phase_at(kind, now)
        }

        fn day_in_period(self: @ContractState, kind: u8, now: u64) -> u32 {
            self.schedulable.day_in_period(kind, now)
        }

        fn starts_at(self: @ContractState, kind: u8, period: u32) -> u64 {
            self.schedulable.starts_at(kind, period)
        }

        fn ends_at(self: @ContractState, kind: u8, period: u32) -> u64 {
            self.schedulable.ends_at(kind, period)
        }
    }
}
