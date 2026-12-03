//! The `Missions` port (#1211, A7): what a game host tells `Missions` (D-24), implemented remotely
//! in `Challenge` (`MissionsRemote`) at the `Missions` of its wiring: a game over, and the credit a
//! free game spends. `Missions` checks that the host is an allowlisted reporter. The game over
//! goes through the `Herald` (#1191): one packed felt, `Missions` builds the tasks' entries.

use starknet::ContractAddress;

pub trait MissionsPort<TContractState> {
    /// Reports `player_id`'s game over to `missions`: `over`, its tally (`paved::quests::encode`,
    /// a free game's flagged).
    fn report(ref self: TContractState, missions: ContractAddress, player_id: felt252, over: u128);
    /// Spends one free-game credit of `player_id` for `game_id` on `missions` (`'Setup: no
    /// credit'` without one).
    fn spend_credit(
        ref self: TContractState, missions: ContractAddress, player_id: felt252, game_id: u32,
    );
}
