//! The `Missions` port (#1211, A7): what a game host tells `Missions` (D-24), implemented remotely
//! in `Challenge` (`MissionsRemote`) at the `Missions` of its wiring: a game over's progress, and
//! the credit a free game spends. `Missions` checks that the host is an allowlisted reporter.

use quiver_achievement::types::batch::TaskProgress as AchievementProgress;
use quiver_quest::types::batch::TaskProgress as QuestProgress;
use starknet::ContractAddress;

pub trait MissionsPort<TContractState> {
    /// Reports `player_id`'s progress of a game over to `missions`.
    fn report(
        ref self: TContractState,
        missions: ContractAddress,
        player_id: felt252,
        quests: Span<QuestProgress>,
        achievements: Span<AchievementProgress>,
    );
    /// Spends one free-game credit of `player_id` for `game_id` on `missions` (`'Setup: no
    /// credit'` without one).
    fn spend_credit(
        ref self: TContractState, missions: ContractAddress, player_id: felt252, game_id: u32,
    );
}
