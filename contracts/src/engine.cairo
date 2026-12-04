//! The engine as one declared class (#1180, A2; `docs/architecture/class-headroom.md`, "The engine
//! as one class (A2)").
//!
//! `Engine` (`systems/engine.cairo`) is declared, never deployed. A contract that plays (a host)
//! reaches it by library call (`IEngineLibraryDispatcher`, the class hash in
//! `EngineHostComponent`), so the engine's code runs on the host's storage: the games under
//! `selector!("paved")` (`store.cairo`), the caller and the events are the host's. Each entry point
//! is a whole operation, one library call whatever the work inside: a host never makes a library
//! call inside a loop.
//!
//! - `start`: a played game for the caller, its seed and first tiles from the host's VRF word;
//! - `build`, `discard`: one move of a played game (the caller is its player);
//! - `finish`: a played game ended by its player (a surrender);
//! - `replay`: a whole list of moves on a board (a Story run, an attack, a village's tiles), the
//!   loop inside the engine.
//!
//! What differs between the hosts is data: the board (a new game or one of the host's, its starter
//! and the tiles it places, its tile limit), the checks of a replayed move, whether the game is
//! kept, the kind of a move's draw. There is no callback from the engine to the host. The VRF
//! provider and the one-draw-per-transaction guard are the host's storage (`DrawableComponent`,
//! flat): the host draws a spawn and passes the word; a move's draw is the engine's, after its one
//! read of the game (`MoveRandom::Drawn`).

use paved::models::game::{Game, GameImpl};
use paved::models::tile::{TileImpl, TilePositionAssert};
use paved::store::{Store, StoreImpl};
use paved::structure::placement::{self, NeighborhoodTrait};
use paved::structure::state::StructuresTrait;
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;
use paved::types::plan::Plan;

/// What `Engine.version` answers. A host's owner sets the class only if it answers this
/// (`EngineHostComponent::set_class`): a class hash of another class is refused. 2 since #1193:
/// `start` takes a `Seeding`, so a host built for version 1 cannot take this class, nor the
/// reverse.
pub const ENGINE_VERSION: felt252 = 'PAVED_ENGINE_2';

/// The id of the first tile a board places before its moves (Story's and Arena's `PLACED_ID`).
pub const PLACED_ID: u32 = 200;

pub mod errors {
    pub const INVALID_ORIENTATION: felt252 = 'Engine: invalid orientation';
    pub const INVALID_POSITION: felt252 = 'Engine: invalid position';
}

/// A tile a board writes before its moves (its starter, the tiles it places): a plan code (1 to
/// 19 shipped; A6: a code is read as it is, never through the `Plan` enum), an orientation code (1
/// North to 4 West) and a position.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct BoardTile {
    pub plan: u8,
    pub orientation: u8,
    pub x: u32,
    pub y: u32,
}

/// The board a replay plays on.
///
/// - `game_id` 0: a new game of `player_id`, its `starter` (tile 1) and `placed` tiles (from
///   `PLACED_ID`) written first, nothing checked or scored; otherwise a game of the host, read as
///   it is (`starter`, `placed` and `tile_limit` ignored).
/// - `checked`: each built tile has an orientation (1 to 4), a position with its 8 neighbours in
///   `u32`, and a free cell. `fits`: each built tile fits its neighbours.
/// - `kept`: the game is written (a new game's config, then its state): a village's. A run's or an
///   attack's game is not: only its tiles and structures are.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Board {
    pub game_id: u32,
    pub player_id: felt252,
    pub tile_limit: u16,
    pub starter: BoardTile,
    pub placed: Span<BoardTile>,
    pub checked: bool,
    pub fits: bool,
    pub kept: bool,
}

/// One move of a replay: the tile `plan` discarded (`discard`; the discard penalty, at most the
/// score), or built with `orientation` at `(x, y)`, placed and assessed as a move.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct ReplayMove {
    pub plan: u8,
    pub discard: bool,
    pub orientation: u8,
    pub x: u32,
    pub y: u32,
}

/// The outcome of a replay: its game, the score, and the id of the last tile it added (0 with no
/// move).
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Replayed {
    pub game_id: u32,
    pub score: u32,
    pub last_tile: u32,
}

/// What makes a played game a seeded one (#1193, `Trial`): the seed its deck's extra cards are
/// withdrawn with (`GameImpl::start_on`; 0: the game's own seed, every game of `Challenge`), its
/// context (`paved::trial::context`, kept in `GameConfig`) and the first second it takes no move
/// (`GameImpl::expires_at`; 0: 24 h from its start), and its boost. `Default`: none of it, a
/// Challenge game.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Seeding {
    pub deck_seed: felt252,
    pub context: u64,
    pub ends_at: u64,
    /// The structure the game doubles (`BOOST_*`, a Joust's): kept in `GameConfig`, read by the
    /// scoring of every closed road and city (`structure::assessment::score_generic`).
    pub boost: u8,
}

/// The boosts of a seeded game (game-core's `ScoreBoost`): none; `roads`, a closed road scores on
/// the city's base points; `cities`, a closed city scores double.
pub const BOOST_NONE: u8 = 0;
pub const BOOST_ROADS: u8 = 1;
pub const BOOST_CITIES: u8 = 2;

/// Where the random of a move comes from (#645, D-30): `Given` by the host, which drew it before
/// the move (none when the move does not draw), or `Drawn` by the engine from the host's VRF
/// provider under the host's draw kind (`paved::vrf::draw_salt`), once the game is read: one read
/// of the game per move instead of two (`class-headroom.md`, "The VRF"). Both give the same random:
/// its salt depends on the game only.
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub enum MoveRandom {
    Given: Option<felt252>,
    Drawn: felt252,
}

/// The engine's entry points. A host calls them through `IEngineLibraryDispatcher` only: a deployed
/// `Engine` would play on its own storage, which nothing reads.
#[starknet::interface]
pub trait IEngine<TContractState> {
    /// `ENGINE_VERSION`.
    fn version(self: @TContractState) -> felt252;
    /// A played game of `mode` for the caller (`HostableComponent::spawn_with`), its seed from the
    /// host's VRF word `random` (the host draws a spawn: its salt is the host's); a `free` game
    /// carries the free mark; `seeding`, a seeded game's deck seed, context and end (#1193; the
    /// default for any other). Returns the game and the price of one stake unit.
    fn start(
        ref self: TContractState, mode: Mode, random: felt252, free: bool, seeding: Seeding,
    ) -> (u32, u256);
    /// A move of a played game (`PlayableComponent::build`); `random`: where the move's VRF word
    /// comes from when the game draws (`GameImpl::move_draw`). Returns the tally of the game over
    /// (`quests::encode`), 0 while the game goes on.
    fn build(
        ref self: TContractState,
        game_id: u32,
        orientation: Orientation,
        x: u32,
        y: u32,
        random: MoveRandom,
    ) -> u128;
    /// The tile in hand discarded (`PlayableComponent::discard`); returns as `build`.
    fn discard(ref self: TContractState, game_id: u32, random: MoveRandom) -> u128;
    /// A played game ended by its player (`PlayableComponent::surrender`); returns as `build`.
    fn finish(ref self: TContractState, game_id: u32) -> u128;
    /// `moves` replayed on `board`, in one call (`replay`).
    fn replay(ref self: TContractState, board: Board, moves: Span<ReplayMove>) -> Replayed;
}

/// The owner's call of a host (`EngineHostComponent`): the class of the engine it reaches, set by
/// its owner only, never zero, and only a class whose `version` is `ENGINE_VERSION`. Emits
/// `EngineClassSet`.
#[starknet::interface]
pub trait IEngineHost<TContractState> {
    fn set_engine_class(ref self: TContractState, class_hash: starknet::ClassHash);
    fn engine_class(self: @TContractState) -> starknet::ClassHash;
}

/// The usual starter: `RFFFRFCFR` facing South at `CENTER` (`Game::start`), whose words come from
/// constants (`placement::place_starter`).
fn is_usual_starter(tile: BoardTile) -> bool {
    let plan: u8 = Plan::RFFFRFCFR.into();
    let south: u8 = Orientation::South.into();
    tile.plan == plan
        && tile.orientation == south
        && tile.x == paved::constants::CENTER
        && tile.y == paved::constants::CENTER
}

/// The position has its 8 neighbours in `u32` (0 and `u32::MAX` never have).
pub fn assert_position(x: u32, y: u32) {
    let max = core::num::traits::Bounded::<u32>::MAX;
    assert(x != 0 && y != 0 && x != max && y != max, errors::INVALID_POSITION);
}

/// Replays `moves` on `board` (`Board`): the loop of a Story run, an attack's check and a village's
/// tiles, as `PlayableComponent::build` and `discard` play a move (the same placement, assessment
/// and discard penalty), with no hand and no draw. Its events are the assessment's (`Scored`), as
/// in the replays it replaces; no `Built` or `Discarded`.
pub fn replay(board: Board, moves: Span<ReplayMove>) -> Replayed {
    let mut store = StoreImpl::new();
    let mut game = if board.game_id == 0 {
        start_board(store, board)
    } else {
        store.live_game(board.game_id)
    };
    let mut last_tile: u32 = 0;
    for move in moves {
        let move = *move;
        let id = game.add_tile();
        last_tile = id;
        if move.discard {
            // [Effect] A discard: the penalty, at most the score
            let mut malus = paved::constants::DISCARD_POINTS;
            game.sub_score(ref malus);
            game.discarded += 1;
            continue;
        }
        if board.checked {
            // [Check] An orientation, a free position with the 8 neighbours in `u32`
            assert(move.orientation >= 1 && move.orientation <= 4, errors::INVALID_ORIENTATION);
            assert_position(move.x, move.y);
            store.tile_position(game, move.x, move.y).assert_not_exists();
        }
        // [Effect] Built (if it fits its neighbours), placed, assessed when it closes a structure
        let around = NeighborhoodTrait::read(game.id, move.x, move.y);
        let mut tile = TileImpl::of_code(game.id, id, move.plan);
        let orientation: Orientation = move.orientation.into();
        tile.settle(orientation, move.x, move.y);
        if board.fits {
            placement::assert_fits(tile, @around);
        }
        let mut structures = StructuresTrait::new(game.id);
        let (refs, closes) = placement::place_move(ref structures, tile, @around);
        structures.track(tile, refs);
        if closes {
            game.assess(tile, refs, @around, ref structures, ref store);
        }
        structures.flush(store);
        game.built += 1;
    }
    if board.kept {
        store.set_game_state(game);
    }
    Replayed { game_id: game.id, score: game.score, last_tile }
}

/// A new game for `board`: its starter (tile 1) and placed tiles written, its config written if it
/// is kept.
fn start_board(store: Store, board: Board) -> Game {
    let time = starknet::get_block_timestamp();
    let game_id = store.uuid();
    let mut game = GameImpl::new(game_id, time, Mode::Challenge, board.player_id);
    game.tile_limit = board.tile_limit;
    let id = game.add_tile();
    if is_usual_starter(board.starter) {
        let mut tile = TileImpl::new(game_id, id, Plan::RFFFRFCFR);
        tile.settle(Orientation::South, board.starter.x, board.starter.y);
        placement::place_starter(store, tile);
    } else {
        write_tile(store, game_id, id, board.starter);
    }
    let mut index: u32 = 0;
    for tile in board.placed {
        write_tile(store, game_id, PLACED_ID + index, *tile);
        index += 1;
    }
    if board.kept {
        game.start_time = time;
        store.set_game_config(game);
    }
    game
}

/// Writes a tile of a board before its moves: placed on the structure state with its neighbours,
/// nothing checked or scored (`Store::set_tile`, `place_alone`).
fn write_tile(store: Store, game_id: u32, id: u32, tile: BoardTile) {
    let mut written = TileImpl::of_code(game_id, id, tile.plan);
    let orientation: Orientation = tile.orientation.into();
    written.settle(orientation, tile.x, tile.y);
    store.set_tile(written);
}
