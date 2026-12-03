//! The `Matchup` port (#1190, B6): what an attack needs from the matchmaker, implemented remotely
//! by `Arena` (`MatchupRemote`) at the `Matchmaker` of its wiring, where it is an operator. One
//! call at the start, one at the end.

use paved::matchmaker::crowns::Settlement;
use paved::systems::matchmaker::Match;
use starknet::ContractAddress;

pub trait MatchupPort<TContractState> {
    /// The attack of `attacker` on `defender`, its drawn opponent, started on `matchmaker` (the
    /// shield, the hold), or its match cancelled if not `playable`. Returns the match.
    fn start(
        ref self: TContractState,
        matchmaker: ContractAddress,
        attacker: ContractAddress,
        defender: ContractAddress,
        playable: bool,
    ) -> Match;
    /// The started attack of `attacker` settled at `stars` on `matchmaker`.
    fn settle(
        ref self: TContractState, matchmaker: ContractAddress, attacker: ContractAddress, stars: u8,
    ) -> Settlement;
}
