//! The `Engine` port (#1211, A7): a game's moves, each one library call to the host's `Engine`
//! class (`EngineHostComponent`, its class hash in the host's storage), implemented locally by
//! each host (`EngineLocal`). The engine runs on the host's storage and keeps the caller.

use paved::engine::{MoveRandom, Seeding};
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;

pub trait EnginePort<TContractState> {
    /// A new game of `mode` from the spawn's VRF word `random` (`free`: a free game; `seeding`, a
    /// seeded game's deck seed, context and end, #1193). Returns its id and its unit price. Every
    /// entry reads the host's class once and reverts while it has none (`'Engine: class not
    /// set'`).
    fn start(
        ref self: TContractState, mode: Mode, random: felt252, free: bool, seeding: Seeding,
    ) -> (u32, u256);
    /// A build of `game_id` by the caller; returns the tally of the game over (`quests::encode`),
    /// 0 while the game goes on.
    fn build(
        ref self: TContractState,
        game_id: u32,
        orientation: Orientation,
        x: u32,
        y: u32,
        random: MoveRandom,
    ) -> u128;
    /// A discard of `game_id` by the caller; returns as `build`.
    fn discard(ref self: TContractState, game_id: u32, random: MoveRandom) -> u128;
    /// `game_id` ended by its player; returns as `build`.
    fn finish(ref self: TContractState, game_id: u32) -> u128;
}
