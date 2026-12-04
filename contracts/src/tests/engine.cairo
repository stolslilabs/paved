//! The engine as one declared class (#1180, A2; `paved::engine`, `systems/engine.cairo`), reached
//! by library call from a host (`mocks/engine_host.cairo`).
//!
//! - The class hash: the owner's only, never zero, only a class that answers `ENGINE_VERSION`; a
//!   host whose slot is zero plays nothing. (A hash of no declared class fails the whole
//!   transaction, which no test can catch: snforge, as the network, does not return that failure to
//!   the caller.)
//! - `replay` against `Story.submit_run`: the same scores on the five levels of the Story tests
//! (the
//!   client engine's scores), its checks, and a kept board played on (a village's pattern).
//! - `start`, `build`, `discard`, `finish` against `Challenge` on the same placements: the same
//!   score, counts and end after every move.
//! - `MoveRandom::Drawn`: the engine draws the same random as a host that draws before the move,
//!   and draws nothing on a move that does not draw.

use core::num::traits::Zero;
use paved::components::engine_host::EngineHostComponent;
use paved::constants::CENTER;
use paved::engine::{
    Board, BoardTile, ENGINE_VERSION, IEngineHostDispatcher, IEngineHostDispatcherTrait, MoveRandom,
    ReplayMove,
};
use paved::mocks::engine_host::{IEngineHostMockDispatcher, IEngineHostMockDispatcherTrait};
use paved::models::game::Game;
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait};
use paved::systems::story::{IStoryDispatcher, IStoryDispatcherTrait, StoryMove, StoryTile};
use paved::tests::ledger::deploy_ledger;
use paved::tests::setup::setup::{
    IChallengeDispatcherTrait, OWNER, PLAYER, TestStore, TestStoreTrait, next_tx, spawn_game,
};
use paved::tests::story::{
    at, deck_38_moves, deck_38_plans, deck_72_moves, deck_72_plans, first_stone, monastery,
    price_of_a_discard, starter,
};
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;
use paved::types::plan::Plan;
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, spy_events,
    start_cheat_caller_address, start_mock_call, stop_cheat_caller_address,
};
use starknet::{ClassHash, ContractAddress};

/// The draw kind of the host's moves.
const KIND: felt252 = 'ENGINE_TEST';

fn engine_class() -> ClassHash {
    *declare("Engine").unwrap().contract_class().class_hash
}

/// A host of the engine, owned by `OWNER`, its caller `PLAYER`.
fn host() -> IEngineHostMockDispatcher {
    let class = declare("EngineHostMock").unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into(), engine_class().into()]).unwrap();
    start_cheat_caller_address(address, PLAYER());
    IEngineHostMockDispatcher { contract_address: address }
}

fn admin(host: IEngineHostMockDispatcher) -> IEngineHostDispatcher {
    IEngineHostDispatcher { contract_address: host.contract_address }
}

fn as_owner(host: IEngineHostMockDispatcher) {
    start_cheat_caller_address(host.contract_address, OWNER());
}

fn board_tile(tile: StoryTile) -> BoardTile {
    BoardTile { plan: tile.plan, orientation: tile.orientation, x: tile.x, y: tile.y }
}

/// A Story level's run as a replay: a new board, its starter and placed tiles, every move checked.
fn run(
    plans: Array<u8>, placed: Array<StoryTile>, line: Array<(u8, i32, i32)>,
) -> (Board, Span<ReplayMove>) {
    let mut board_placed: Array<BoardTile> = array![];
    for tile in placed {
        board_placed.append(board_tile(tile));
    }
    let mut moves: Array<ReplayMove> = array![];
    let mut plans = plans.span();
    for (o, x, y) in line {
        let plan = *plans.pop_front().unwrap();
        if o == 0 {
            moves.append(ReplayMove { plan, discard: true, orientation: 0, x: 0, y: 0 });
        } else {
            moves.append(ReplayMove { plan, discard: false, orientation: o, x: at(x), y: at(y) });
        }
    }
    let board = Board {
        game_id: 0,
        player_id: PLAYER().into(),
        tile_limit: (moves.len() + 1).try_into().unwrap(),
        starter: board_tile(starter()),
        placed: board_placed.span(),
        checked: true,
        fits: true,
        kept: false,
    };
    (board, moves.span())
}

fn replay_score(plans: Array<u8>, placed: Array<StoryTile>, line: Array<(u8, i32, i32)>) -> u32 {
    let (board, moves) = run(plans, placed, line);
    host().replay(board, moves).score
}

/// The score `Story` gives a run of one level of its own campaign (open to all, no unlock).
fn story_score(plans: Array<u8>, placed: Array<StoryTile>, line: Array<(u8, i32, i32)>) -> u32 {
    let (_, account) = deploy_ledger();
    let class = declare("Story").unwrap().contract_class();
    let (address, _) = class
        .deploy(@array![OWNER().into(), account.into(), engine_class().into()])
        .unwrap();
    let story = IStoryDispatcher { contract_address: address };
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(address, true);
    stop_cheat_caller_address(account);
    start_cheat_caller_address(address, OWNER());
    story.set_campaign(1, 1, 0);
    story.set_level(1, 1, plans.span(), starter(), placed.span(), 1);
    stop_cheat_caller_address(address);
    let mut moves: Array<StoryMove> = array![];
    for (o, x, y) in line {
        if o == 0 {
            moves.append(StoryMove { discard: true, orientation: 0, x: 0, y: 0 });
        } else {
            moves.append(StoryMove { discard: false, orientation: o, x: at(x), y: at(y) });
        }
    }
    start_cheat_caller_address(address, PLAYER());
    story.submit_run(1, 1, moves.span());
    story.best_score(PLAYER().into(), 1, 1)
}

// The class hash

#[test]
fn test_engine_class_set_by_the_constructor() {
    let host = host();
    assert(admin(host).engine_class() == engine_class(), 'Engine: class');
}

#[test]
fn test_engine_class_set_by_the_owner() {
    let host = host();
    let mut spy = spy_events();
    as_owner(host);
    admin(host).set_engine_class(engine_class());
    let set = EngineHostComponent::Event::EngineClassSet(
        EngineHostComponent::EngineClassSet { class_hash: engine_class() },
    );
    spy.assert_emitted(@array![(host.contract_address, set)]);
}

#[test]
#[should_panic(expected: ('Ownable: caller is not owner',))]
fn test_engine_class_owner_only() {
    let host = host();
    admin(host).set_engine_class(engine_class());
}

#[test]
#[should_panic(expected: ('Engine: class is zero',))]
fn test_engine_class_never_zero() {
    let host = host();
    as_owner(host);
    admin(host).set_engine_class(Zero::zero());
}

/// A declared class that is not the engine (no `version`): refused, the engine kept.
#[test]
#[should_panic]
fn test_engine_class_of_another_class_refused() {
    let host = host();
    let other = *declare("MockAccount").unwrap().contract_class().class_hash;
    as_owner(host);
    admin(host).set_engine_class(other);
}

/// A host whose slot is zero (an in-place upgrade before `set_engine_class`) plays nothing.
#[test]
#[should_panic(expected: ('Engine: class not set',))]
fn test_engine_class_not_set_plays_nothing() {
    let host = host();
    snforge_std::store(host.contract_address, selector!("engine_class"), array![0].span());
    host.start('RANDOM', false);
}

#[test]
fn test_engine_version() {
    assert(ENGINE_VERSION == 'PAVED_ENGINE_2', 'Engine: version');
}

// `replay` against `Story`

#[test]
fn test_engine_replay_first_stone() {
    let (plans, line) = first_stone();
    assert(replay_score(plans, array![], line) == 321, 'Engine: 321');
    let (plans, line) = first_stone();
    assert(story_score(plans, array![], line) == 321, 'Story: 321');
}

#[test]
fn test_engine_replay_with_a_discard() {
    let (plans, line) = price_of_a_discard();
    assert(replay_score(plans, array![], line) == 788, 'Engine: 788');
    let (plans, line) = price_of_a_discard();
    assert(story_score(plans, array![], line) == 788, 'Story: 788');
}

#[test]
fn test_engine_replay_with_placed_tiles() {
    let (plans, placed, line) = monastery();
    assert(replay_score(plans, placed, line) == 900, 'Engine: 900');
    let (plans, placed, line) = monastery();
    assert(story_score(plans, placed, line) == 900, 'Story: 900');
}

#[test]
fn test_engine_replay_deck_38() {
    assert(replay_score(deck_38_plans(), array![], deck_38_moves()) == 5629, 'Engine: 5629');
    assert(story_score(deck_38_plans(), array![], deck_38_moves()) == 5629, 'Story: 5629');
}

#[test]
fn test_engine_replay_deck_72() {
    assert(replay_score(deck_72_plans(), array![], deck_72_moves()) == 16546, 'Engine: 16546');
}

#[test]
#[should_panic(expected: ('Tile: no neighbors',))]
fn test_engine_replay_no_neighbour() {
    let (plans, _) = first_stone();
    replay_score(plans, array![], array![(1, 1, 0), (1, 5, 5)]);
}

#[test]
#[should_panic(expected: ('Tile: cannot place',))]
fn test_engine_replay_edges() {
    let (plans, _) = first_stone();
    replay_score(plans, array![], array![(1, 1, 0), (1, 0, 1)]);
}

#[test]
#[should_panic(expected: ('Tile: already exists',))]
fn test_engine_replay_taken_cell() {
    let (plans, _) = first_stone();
    replay_score(plans, array![], array![(1, 1, 0), (1, 1, 0)]);
}

#[test]
#[should_panic(expected: ('Engine: invalid orientation',))]
fn test_engine_replay_orientation() {
    let (plans, _) = first_stone();
    replay_score(plans, array![], array![(5, 1, 0), (1, -1, 0)]);
}

#[test]
#[should_panic(expected: ('Engine: invalid position',))]
fn test_engine_replay_position() {
    let (mut board, _) = run(array![17], array![], array![(1, 1, 0)]);
    board.tile_limit = 2;
    let moves = array![ReplayMove { plan: 17, discard: false, orientation: 1, x: 0, y: CENTER }];
    host().replay(board, moves.span());
}

/// Unchecked and unfitted (a village rebuilt): a road against a city is built all the same.
#[test]
fn test_engine_replay_unchecked() {
    let (mut board, moves) = run(array![17, 17], array![], array![(1, 1, 0), (1, 0, 1)]);
    board.checked = false;
    board.fits = false;
    let out = host().replay(board, moves);
    assert(out.last_tile == 3, 'Engine: both built');
}

/// A kept board (a village): its game written, then played on by a later replay, one move each.
#[test]
fn test_engine_replay_kept_board_played_on() {
    let host = host();
    let (mut board, _) = run(array![], array![], array![]);
    board.tile_limit = 100;
    board.kept = true;
    let founded = host.replay(board, array![].span());
    assert(founded.last_tile == 0 && founded.score == 0, 'Engine: founded');
    board.game_id = founded.game_id;
    let first = ReplayMove { plan: 17, discard: false, orientation: 1, x: CENTER + 1, y: CENTER };
    let one = host.replay(board, array![first].span());
    assert(one.game_id == founded.game_id && one.last_tile == 2, 'Engine: tile 2');
    let second = ReplayMove { plan: 17, discard: false, orientation: 1, x: CENTER - 1, y: CENTER };
    let two = host.replay(board, array![second].span());
    assert(two.last_tile == 3 && two.score == 321, 'Engine: road of 3, 321');
    let game = TestStoreTrait::new(host.contract_address).game(founded.game_id);
    assert(game.score == 321 && game.built == 2 && game.tile_count == 3, 'Engine: kept');
}

// `start`, `build`, `discard`, `finish` against `Challenge`

/// The tile in hand of `game_id` in `store` made `plan` (the gas scenarios' technique).
fn force(store: TestStore, game_id: u32, plan: Plan) {
    let game = store.game(game_id);
    let builder = store.builder(game, PLAYER().into());
    let mut tile = store.tile(game, builder.tile_id);
    tile.plan = plan.into();
    store.set_tile(tile);
}

fn same(a: Game, b: Game) {
    assert(a.score == b.score, 'Engine: score');
    assert(a.built == b.built && a.discarded == b.discarded, 'Engine: counts');
    assert(a.tile_count == b.tile_count && a.over == b.over, 'Engine: end');
}

/// A host with the VRF mock, a game started in it.
fn played() -> (IEngineHostMockDispatcher, TestStore, u32) {
    let host = host();
    let provider = declare("MockVrfProvider").unwrap().contract_class();
    let (provider, _) = provider.deploy(@array![]).unwrap();
    as_owner(host);
    host.set_vrf_provider(provider);
    start_cheat_caller_address(host.contract_address, PLAYER());
    next_tx();
    let game_id = host.start('RANDOM', false);
    (host, TestStoreTrait::new(host.contract_address), game_id)
}

#[test]
fn test_engine_plays_as_challenge() {
    let (store, systems, _) = spawn_game(Mode::None);
    let challenge = systems.challenge;
    let game = challenge.spawn(1, Zero::zero(), 0);
    let (host, engine, played) = played();
    // A 6-tile city closed (gas scenario c), a discard, then the game ended by its player
    let line: Array<(Plan, Orientation, u32, u32)> = array![
        (Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 1),
        (Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 2),
        (Plan::RFFFRFFFR, Orientation::None, 0, 0),
        (Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 3),
        (Plan::FFFFCCCFF, Orientation::North, CENTER, CENTER + 4),
        (Plan::FFFFFFCFF, Orientation::East, CENTER + 1, CENTER + 4),
    ];
    for (plan, orientation, x, y) in line {
        force(store, game, plan);
        force(engine, played, plan);
        next_tx();
        if orientation == Orientation::None {
            challenge.discard(game);
            host.discard(played, MoveRandom::Drawn(KIND));
        } else {
            challenge.build(game, orientation, x, y);
            next_tx();
            host.build(played, orientation, x, y, MoveRandom::Drawn(KIND));
        }
        same(store.game(game), engine.game(played));
    }
    assert(engine.game(played).score > 0, 'Engine: the city scored');
    challenge.surrender(game);
    let tally = host.finish(played);
    assert(tally != 0, 'Engine: a tally');
    same(store.game(game), engine.game(played));
}

/// `Drawn` draws what a host would have drawn before the move: two games of one seed, one move
/// each, one with the engine's draw, one with the same random given.
#[test]
fn test_engine_drawn_is_given() {
    let (host, engine, first) = played();
    next_tx();
    let second = host.start('RANDOM', false);
    let provider = snforge_std::load(host.contract_address, selector!("vrf_provider"), 1);
    let provider: ContractAddress = (*provider[0]).try_into().unwrap();
    start_mock_call(provider, selector!("consume_random"), 'DRAWN');
    force(engine, first, Plan::RFFFRFFFR);
    force(engine, second, Plan::RFFFRFFFR);
    next_tx();
    host.build(first, Orientation::North, CENTER + 1, CENTER, MoveRandom::Drawn(KIND));
    next_tx();
    host
        .build(
            second,
            Orientation::North,
            CENTER + 1,
            CENTER,
            MoveRandom::Given(Option::Some('DRAWN')),
        );
    let last = snforge_std::load(host.contract_address, selector!("vrf_last_draw_tx"), 1);
    assert(*last[0] != 0, 'Engine: drawn');
    let (a, b) = (engine.game(first), engine.game(second));
    assert(a.queue == b.queue && a.tiles == b.tiles, 'Engine: the same draw');
    assert(a.held_tile == b.held_tile, 'Engine: the same hand');
}

/// A move that draws nothing (the queue full to the limit) consumes no draw: the transaction's
/// draw is still free.
#[test]
fn test_engine_drawn_only_when_the_move_draws() {
    let (host, engine, game_id) = played();
    let mut game = engine.game(game_id);
    game.tile_limit = 3;
    engine.set_game(game);
    force(engine, game_id, Plan::RFFFRFFFR);
    next_tx();
    host.build(game_id, Orientation::North, CENTER + 1, CENTER, MoveRandom::Drawn(KIND));
    let last = snforge_std::load(host.contract_address, selector!("vrf_last_draw_tx"), 1);
    assert(*last[0] == 0, 'Engine: no draw');
}
