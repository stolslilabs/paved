//! The `Access` port (#1181, A3): who may call what in a contract's features. The owner (the
//! contract's `OwnableComponent`) and the allowlisted reporters, implemented locally by each host
//! (`AccessLocal`): in `Missions` quiver's reporter map (`IMissions::set_reporter`), in `Account`
//! the purse's reporters, who may credit (`IAccount::set_reporter`, #1182).

use starknet::ContractAddress;

pub trait AccessPort<TContractState> {
    /// The owner of the contract.
    fn owner(self: @TContractState) -> ContractAddress;
    /// Reverts unless the caller is the owner.
    fn assert_owner(self: @TContractState);
    /// Reverts unless `caller` is an allowlisted reporter (`'Quest: not reporter'`).
    fn assert_reporter(self: @TContractState, caller: ContractAddress);
}
