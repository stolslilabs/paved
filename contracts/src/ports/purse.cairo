//! The `Purse` port (#1182, A4; `docs/architecture/contracts-v2.md`, section 3): what a feature
//! needs from the Cobbles ledger, which `Account` owns (`PurseComponent`).
//!
//! `Account` implements it locally (`PurseLocal`, its own `PurseComponent`); `Missions` (a claim,
//! a report's XP, a Story star, a season's reward) and `Avatar` (a skin) implement it remotely
//! (`PurseRemote`), one call to `IPurse` at the address of their wiring. The remote side checks its
//! caller: a credit is a reporter's (`IAccount::set_reporter`), a spend a spender's
//! (`IAccount::set_spender`), two allow-lists, so a contract that may only spend can never raise
//! a balance.

pub trait PursePort<TContractState> {
    /// Credits `player_id` `cobbles` and `xp` XP from `source` (an `XpGained` source, used when
    /// `xp` is not 0) in one write of its account slot. Returns the cobbles after it.
    fn credit(
        ref self: TContractState, player_id: felt252, cobbles: u32, xp: u32, source: u8,
    ) -> u64;
    /// Spends `cobbles` (not 0) of `player_id`'s balance for `reason`; reverts if the balance is
    /// short (`'Setup: not enough cobbles'`). Returns the cobbles after it.
    fn spend(ref self: TContractState, player_id: felt252, cobbles: u32, reason: felt252) -> u64;
}

/// The remote side: the entry points `Account` exposes for the port.
#[starknet::interface]
pub trait IPurse<TContractState> {
    /// `PursePort::credit`, from an allowlisted reporter only (`'Quest: not reporter'`), which it
    /// trusts for whom and how much. Emits `XpGained` when `xp` is not 0; the caller emits what
    /// the cobbles are for (`CobblesClaimed`).
    fn credit(
        ref self: TContractState, player_id: felt252, cobbles: u32, xp: u32, source: u8,
    ) -> u64;
    /// `PursePort::spend`, from an allowlisted spender only (`'Setup: not spender'`), which it
    /// trusts for whom. Emits `CobblesSpent`.
    fn spend_cobbles(
        ref self: TContractState, player_id: felt252, cobbles: u32, reason: felt252,
    ) -> u64;
}
