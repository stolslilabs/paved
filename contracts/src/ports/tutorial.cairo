//! The ports of the tutorial (#1191, B7): `Tutorial`, what the features that hold a step's action
//! tell `TutorialComponent` (an attack settled or won, a day's milestone claimed), once in a
//! player's life; `Games`, what it reads of the lifetime games (a Challenge game finished, the
//! record of `MissionsComponent`). Both local in `Missions`.

pub trait TutorialPort<TContractState> {
    /// Marks `steps` (bits, `paved::missions::tutorial::STEP_*`) completed for `player_id`.
    fn reach(ref self: TContractState, player_id: felt252, steps: u8);
}

pub trait GamesPort<TContractState> {
    /// The lifetime games finished of `player_id`.
    fn games(self: @TContractState, player_id: felt252) -> u32;
}
