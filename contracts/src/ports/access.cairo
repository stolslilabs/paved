//! The `Access` port (#1181, A3): who may call what in `Setup`'s components. The owner (the
//! contract's `OwnableComponent`) and the allowlisted reporters (quiver's reporter map, set by
//! `set_reporter`), implemented locally in `Setup` (`AccessLocal`).
//! `docs/architecture/contracts-v2.md`
//! (section 4) replaces the reporters with `Callers` where #1182 (A4) decides it.

use starknet::ContractAddress;

pub trait AccessPort<TContractState> {
    /// The owner of the contract.
    fn owner(self: @TContractState) -> ContractAddress;
    /// Reverts unless the caller is the owner.
    fn assert_owner(self: @TContractState);
    /// Reverts unless `caller` is an allowlisted reporter (`'Quest: not reporter'`).
    fn assert_reporter(self: @TContractState, caller: ContractAddress);
}
