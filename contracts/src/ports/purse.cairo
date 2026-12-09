//! The `Purse` port (#1182, A4; `docs/architecture/contracts-v2.md`, section 3): what a feature
//! needs from the Cobbles ledger, which `Account` owns (`PurseComponent`).
//!
//! `Account` implements it locally (`PurseLocal`, its own `PurseComponent`); `Missions` (a claim,
//! a Story star, a season's reward) and `Avatar` (an item, a skin, a rename) implement it remotely
//! (`PurseRemote`), one call to `IPurse` at the address of their wiring. The remote side checks its
//! caller: a credit is a reporter's (`IAccount::set_reporter`), a spend a spender's
//! (`IAccount::set_spender`), two allow-lists, so a contract that may only spend can never raise
//! a balance. The XP shares the purse's slot; it is granted through `paved::ports::spoils` (#1185).

pub trait PursePort<TContractState> {
    /// Credits `player_id` `cobbles` in one write of its account slot. Returns the cobbles after
    /// it.
    fn credit(ref self: TContractState, player_id: felt252, cobbles: u32) -> u64;
    /// Spends `cobbles` (not 0) of `player_id`'s balance for `reason`; reverts if the balance is
    /// short (`'Setup: not enough cobbles'`). Returns the cobbles after it.
    fn spend(ref self: TContractState, player_id: felt252, cobbles: u32, reason: felt252) -> u64;
}

/// The remote side: the entry points `Account` exposes for the port.
#[starknet::interface]
pub trait IPurse<TContractState> {
    /// `PursePort::credit`, from an allowlisted reporter only (`'Quest: not reporter'`), which it
    /// trusts for whom and how much. The caller emits what the cobbles are for (`CobblesClaimed`).
    fn credit(ref self: TContractState, player_id: felt252, cobbles: u32) -> u64;
    /// `PursePort::spend`, from an allowlisted spender only (`'Setup: not spender'`), which it
    /// trusts for whom. Emits `CobblesSpent`.
    fn spend_cobbles(
        ref self: TContractState, player_id: felt252, cobbles: u32, reason: felt252,
    ) -> u64;
}

/// The purse's level read (#1195, C3): the level a player's XP gives (`paved::level::curve::
/// level_of`), which a guild's requirements and its creation check. A trait of its own, so a host
/// that never reads a level implements nothing. Its remote side is `Account`'s view
/// `IAccountLevel::player_level` (a view checks no caller): one call, made only when a rule needs
/// it.
pub trait PurseLevelPort<TContractState> {
    /// The level of `player`, 1 at 0 XP.
    fn level(self: @TContractState, player: starknet::ContractAddress) -> u16;
}

/// A credit that asks a level (#1197, C5): an event's tier claimed at a minimum player level, the
/// level read from the same slot that the credit writes, so the claim makes one call
/// (`docs/architecture/contracts-v2.md`, section 3: the `Purse` order's minimum level). Its remote
/// side is `Account`'s `IPurseClaim::credit_at_level`, from a reporter only.
pub trait PurseClaimPort<TContractState> {
    /// Credits `player_id` `cobbles` if its level is at least `level`; reverts otherwise
    /// (`'Purse: level too low'`). Returns the cobbles after it.
    fn credit_at_level(
        ref self: TContractState, player_id: felt252, cobbles: u32, level: u16,
    ) -> u64;
}

/// The remote side of `PurseClaimPort`.
#[starknet::interface]
pub trait IPurseClaim<TContractState> {
    /// `PurseClaimPort::credit_at_level`, from an allowlisted reporter only (`'Quest: not
    /// reporter'`): one read and one write of the player's slot.
    fn credit_at_level(
        ref self: TContractState, player_id: felt252, cobbles: u32, level: u16,
    ) -> u64;
}
