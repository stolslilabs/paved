import { puzzleContext, type DrawView, type TrialGame, type TrialTile, type TrialViews, type wire } from "@paved/chain";
import type { SeededMove } from "@paved/game-core";
import { PUZZLE_STANDING_LIMIT, type PuzzleEntry, type PuzzleGameRecord, type PuzzleSource, type SeededPlayAnswer } from "../puzzle-source";
import { chainProfile, isNone, noGame, type PlayChain } from "./play";

// The Puzzle on chain (#1329): `Trial`'s games in the Puzzle's context and `IPuzzle`'s claim, the days' rankings and the prizes
// from the Rust indexer (`/v1/puzzle/*`). A game is played on the device as the mock's (`PuzzleGame`): its spawn is its seed's, and
// every later tile the chain's draw, which each move's answer names (`SeededPlayAnswer`).

/** `Trial.tiles`' statuses. */
const PLACED = 1;
const DISCARDED = 2;

/** A Puzzle day: whole days since the epoch (`IPuzzle.current_day`). */
const DAY_S = 86_400;

/** The plans the chain drew of a game: its tiles past the starter (played and in hand), then the next two of `draw`. */
export function drawnOf(game: TrialGame, tiles: readonly TrialTile[], draw: DrawView): [number, number][] {
  const drawn: [number, number][] = tiles.filter((t) => t.id > 1 && t.plan !== 0).map((t) => [t.id, t.plan]);
  if (!game.over && game.tileId !== 0) {
    drawn.push([game.tileId, game.plan]);
    if (draw.next !== 0) drawn.push([game.tileId + 1, draw.next]);
    if (draw.after !== 0) drawn.push([game.tileId + 2, draw.after]);
  }
  return drawn;
}

/** A game's moves from its tiles, in id order: a placed tile a build, a discarded one a discard; a game over before its deck's end, a surrender. */
export function movesOf(game: TrialGame, tiles: readonly TrialTile[]): SeededMove[] {
  const moves: SeededMove[] = [];
  for (const t of [...tiles].sort((a, b) => a.id - b.id)) {
    if (t.id <= 1) continue;
    if (t.status === PLACED) moves.push({ kind: "build", orientation: t.orientation, x: t.x, y: t.y });
    else if (t.status === DISCARDED) moves.push({ kind: "discard" });
  }
  if (game.over && game.remainingCount > 0) moves.push({ kind: "surrender" });
  return moves;
}

/** A game of `Trial` as the board replays it, in the context whose deck seed is `deckSeed`. */
export async function trialRecord(trial: TrialViews, gameId: number, what: string): Promise<PuzzleGameRecord & { game: TrialGame }> {
  const game = await trial.game(gameId);
  if (isNone(game.playerId)) throw noGame(what);
  const [tiles, draw] = await Promise.all([trial.tiles(gameId), trial.draw(gameId)]);
  const day = Math.floor(game.startTime / DAY_S);
  return {
    id: gameId,
    day,
    player: game.playerId,
    seed: game.seed,
    deckSeed: "0x0",
    moves: movesOf(game, tiles),
    score: game.score,
    over: game.over,
    start: game.startTime,
    end: game.endTime,
    drawn: drawnOf(game, tiles, draw),
    game,
  };
}

/** What a move answers on chain: the plans the chain drew since (none after the game's end). */
export async function playedAnswer(trial: TrialViews, gameId: number): Promise<SeededPlayAnswer> {
  const game = await trial.game(gameId);
  if (game.over || game.tileId === 0) return { drawn: [] };
  const draw = await trial.draw(gameId);
  return { drawn: drawnOf(game, [], draw) };
}

/** Sends a move of a `Trial` game, then reads what it drew. */
export async function playTrial(chain: PlayChain, gameId: number, move: SeededMove): Promise<SeededPlayAnswer> {
  const trial = chain.writes().trial;
  if (move.kind === "build") await trial.build(gameId, { orientation: move.orientation, x: move.x, y: move.y });
  else if (move.kind === "discard") await trial.discard(gameId);
  else await trial.surrender(gameId);
  return playedAnswer(chain.views.trial, gameId);
}

const entryOf = (e: wire.PuzzleEntry): PuzzleEntry => ({ profile: chainProfile(e.player_id, e.name), score: e.score, place: e.place });

export function chainPuzzle(chain: PlayChain): PuzzleSource {
  const { trial } = chain.views;

  const game = async (gameId: number): Promise<PuzzleGameRecord> => {
    const { game: _view, ...record } = await trialRecord(trial, gameId, "Puzzle");
    return { ...record, deckSeed: await trial.deckSeed(puzzleContext(record.day)) };
  };

  return {
    async standing(day, viewer) {
      const a = await chain.indexer().puzzleStanding({ day, viewer, limit: PUZZLE_STANDING_LIMIT });
      return { day: a.day, endsAt: a.ends_at, seed: a.seed ?? "0x0", entries: a.entries.map(entryOf), players: a.players, me: a.me };
    },

    async activeGame(player) {
      const id = await trial.openGame(player);
      return id === 0 ? null : game(id);
    },

    game,

    async result(gameId) {
      const a = await chain.indexer().puzzleResult(gameId);
      return {
        gameId: a.game_id,
        day: a.day,
        score: a.score,
        bestBefore: a.best_before,
        bestAfter: a.best_after,
        placeBefore: a.place_before,
        placeAfter: a.place_after,
        players: a.players,
        late: a.late,
      };
    },

    async prizes(player) {
      const a = await chain.indexer().puzzlePrizes(player);
      return a.prizes.map((p) => ({ day: p.day, score: p.score, players: p.players, top: p.top.map(entryOf), claimed: p.claimed }));
    },

    // The mock's welcome (a prize waiting) has no chain counterpart.
    async visit() {},

    async start() {
      const day = await trial.currentDay();
      const { gameId } = await chain.writes().trial.start(puzzleContext(day));
      return game(gameId);
    },

    async play(_player, gameId, move) {
      return playTrial(chain, gameId, move);
    },

    async claim(_player, days) {
      const { cobbles } = await chain.writes().trial.claimPuzzle(days);
      return { cobbles };
    },
  };
}
