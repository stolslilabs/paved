//! The `Standing` port (#1194, C2; `docs/architecture/contracts-v2.md`, section 3): a player's
//! league, which `Matchmaker` owns. The Tournament reads it once, at registration (open point 1 of
//! #1194: by a call, not sent by the client).
//!
//! As built, its remote side is `Matchmaker`'s view `IMatchmaker::league` (`LeagueStatus`, the
//! league as it would be after a roll into the current season), so `Matchmaker` does not change:
//! a view checks no caller. The section 3 table's `standing(player) -> felt252` (the league, the
//! crowns and the season packed) is not built: the Tournament needs the league only, a guild's
//! requirements the crowns only (#1195, C3), each one read of the same view.

use starknet::ContractAddress;

pub trait StandingPort<TContractState> {
    /// The league of `player` now (`paved::matchmaker::leagues::league_of`: 0 Unranked, 1 to 21,
    /// 22 the highest); 0 for a player `Matchmaker` does not know.
    fn league(self: @TContractState, player: ContractAddress) -> u8;
    /// The crowns of `player` now (`LeagueStatus::crowns`); 0 for a player `Matchmaker` does not
    /// know.
    fn crowns(self: @TContractState, player: ContractAddress) -> u32;
}
