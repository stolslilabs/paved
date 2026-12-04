//! An organiser of another contract for the tests (#1193): the remote side of the `Organiser` port
//! (`IOrganiser`), as the Tournament's and the Joust's will serve `Trial`. It admits every entry
//! unless told to refuse, answers a fixed end, and keeps the last entry and result it got, and how
//! many calls it took.

#[starknet::interface]
pub trait IOrganiserMock<TContractState> {
    fn set_refuse(ref self: TContractState, refuse: bool);
    fn set_ends_at(ref self: TContractState, ends_at: u64);
    /// The calls taken (`enter` and `record`), the last entry and the last result.
    fn seen(self: @TContractState) -> (u32, felt252, felt252);
}

#[starknet::contract]
pub mod OrganiserMock {
    use paved::ports::organiser::IOrganiser;
    use starknet::ContractAddress;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use super::IOrganiserMock;

    #[storage]
    struct Storage {
        refuse: bool,
        ends_at: u64,
        calls: u32,
        entry: felt252,
        result: felt252,
    }

    #[constructor]
    fn constructor(ref self: ContractState, ends_at: u64) {
        self.ends_at.write(ends_at);
    }

    #[abi(embed_v0)]
    impl OrganiserImpl of IOrganiser<ContractState> {
        fn enter(ref self: ContractState, player: ContractAddress, entry: felt252) -> u64 {
            assert(!self.refuse.read(), 'Organiser: refused');
            self.calls.write(self.calls.read() + 1);
            self.entry.write(entry);
            self.ends_at.read()
        }

        fn record(ref self: ContractState, player: ContractAddress, result: felt252) {
            self.calls.write(self.calls.read() + 1);
            self.result.write(result);
        }
    }

    #[abi(embed_v0)]
    impl OrganiserMockImpl of IOrganiserMock<ContractState> {
        fn set_refuse(ref self: ContractState, refuse: bool) {
            self.refuse.write(refuse);
        }

        fn set_ends_at(ref self: ContractState, ends_at: u64) {
            self.ends_at.write(ends_at);
        }

        fn seen(self: @ContractState) -> (u32, felt252, felt252) {
            (self.calls.read(), self.entry.read(), self.result.read())
        }
    }
}
