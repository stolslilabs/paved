//! The `Replay` port (#1211, A7): a whole run replayed on a new board, one library call to the
//! host's `Engine` class (`EngineHostComponent`, its class read once), implemented locally by
//! `Story` (`ReplayLocal`). Reverts while the host has no class (`'Engine: class not set'`).

use paved::engine::{Board, ReplayMove, Replayed};

pub trait ReplayPort<TContractState> {
    /// `moves` replayed on `board`: the game's id and score.
    fn replay(ref self: TContractState, board: Board, moves: Span<ReplayMove>) -> Replayed;
}
