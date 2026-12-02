//! The `Experience` port (#1182, A4): a player's XP, which `Missions` owns in its record
//! (`MissionsComponent`), in the slot a game over writes anyway: the XP of a game over and of a
//! Story star costs no call and no second slot.
//!
//! `LevelComponent` reads it for the level and forwards a grant's XP through it (#1185). `Missions`
//! implements it locally; `Account`, which hosts the level, remotely (`ExperienceRemote`, one call
//! to `IExperience` at the `Missions` of its wiring, `Account` a reporter there).

pub trait ExperiencePort<TContractState> {
    /// The XP of `player_id`.
    fn xp(self: @TContractState, player_id: felt252) -> u32;
    /// Adds `xp` XP to `player_id` from `source`, stopped at `XP_CAP`; emits `XpGained` with the
    /// XP kept.
    fn add_xp(ref self: TContractState, player_id: felt252, xp: u32, source: u8);
}

/// The remote side: the entry points `Missions` exposes for the port.
#[starknet::interface]
pub trait IExperience<TContractState> {
    /// The XP of `player_id`.
    fn xp(self: @TContractState, player_id: felt252) -> u32;
    /// `ExperiencePort::add_xp`, from an allowlisted reporter only (`'Quest: not reporter'`).
    fn add_xp(ref self: TContractState, player_id: felt252, xp: u32, source: u8);
}
