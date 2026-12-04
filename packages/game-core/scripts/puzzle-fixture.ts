// Generates `contracts/fixtures/puzzle.json` (#1193, C1): a Puzzle day as game-core rules it (`puzzle.ts`, `SeededChallenge`), for the
// contracts' `paved::tests::trial` and game-core's `__tests__/puzzle-parity.test.ts`, which both read it. Three parts:
// - `decks`: a day's deck from its deck seed: `[seed, 38 plans]`, the deck seed being `Poseidon(seed)` (a JSON number holds no felt),
//   the plans those of `puzzleDeck`, the starter first;
// - `games`: games of one day, each on the day's deck seed and its own random `Poseidon(game)`, every later tile `id` drawn from
//   `Poseidon(random, "DRAW", id)` (`SeededChallenge`): `[day seed, game, boost, n, (discard, orientation, x, y, plan, score) x n]`,
//   each move a legal placement of the tile in hand (the first, the last or the middle one by game; a discard when none), the plan
//   the tile in hand, the running score after it; `boost` 0 none, 1 roads, 2 cities (a Joust's, `EngineConfig.boost`): the
//   Puzzle's three games, then the first again with each boost;
// - `boosts`: `[week, boost]`, a Joust week's boost (`joustBoostOf`);
// - `results`: the day's results in their completion order, `[player, score, second of the day]`, the games' scores and ties
//   round them, then `winner`, the first of `rankPuzzle`.
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/puzzle-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { CENTER, type ScoreBoost } from "../src/engine";
import { joustBoostOf } from "../src/joust";
import { poseidon } from "../src/engine/draw";
import { puzzleDeck, rankPuzzle } from "../src/puzzle";
import { SeededChallenge } from "../src/sessions/seeded-challenge";
import { OrientationType } from "../src/types/orientation";
import { PlanType } from "../src/types/plan";

const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);

/** The deck seed of a day's case: `Poseidon(seed)`, as the contract's test computes it. */
export const deckSeedOf = (seed: number): bigint => poseidon(seed);

/** A game's random: `Poseidon(game)`. */
export const randomOf = (game: number): bigint => poseidon(game);

/** The day's deck of a case, as plan codes. */
export const deckOf = (seed: number): number[] => puzzleDeck(deckSeedOf(seed)).map((plan) => PLANS.indexOf(plan));

/** The contracts' code of a boost (`paved::engine::BOOST_*`). */
export const BOOSTS: readonly (ScoreBoost | undefined)[] = [undefined, "roads", "cities"];

/** Game `game` of the day of `seed` (with boost `boost`, a code of `BOOSTS`), played as the fixture plays it: the moves and the
 * running score after each. */
export function playGame(seed: number, game: number, boost = 0): number[] {
  const session = new SeededChallenge(randomOf(game), 1n, deckSeedOf(seed), BOOSTS[boost]);
  const out: number[] = [];
  while (!session.over) {
    const hand = session.rules.hand!;
    const plan = PLANS.indexOf(hand.plan);
    const placements = session.rules.legalPlacements();
    if (placements.length === 0) {
      const outcome = session.play({ kind: "discard" });
      out.push(1, 0, 0, 0, plan, outcome.score);
      continue;
    }
    const pick = game % 3 === 0 ? 0 : game % 3 === 1 ? placements.length - 1 : Math.floor(placements.length / 2);
    const placement = placements[pick]!;
    const move = { kind: "build" as const, orientation: ORIENTATIONS.indexOf(placement.orientation), x: placement.x + CENTER, y: placement.y + CENTER };
    const outcome = session.play(move);
    out.push(0, move.orientation, move.x, move.y, plan, outcome.score);
  }
  return out;
}

/** The final score of a played game's moves. */
export const finalScore = (moves: readonly number[]): number => moves[moves.length - 1] ?? 0;

/** The fixture as game-core computes it. */
export function puzzleFixture() {
  const decks = [1, 2, 3].map((seed) => [seed, ...deckOf(seed)]);
  const day = 1;
  const played = (game: number, boost: number) => {
    const moves = playGame(day, game, boost);
    return [day, game, boost, moves.length / 6, ...moves];
  };
  const games = [played(11, 0), played(12, 0), played(13, 0)];
  const scores = games.map((g) => finalScore(g));
  const boosted = [played(11, 1), played(11, 2)];
  const boosts = [2976, 2977, 2978, 2979].map((week) => [week, BOOSTS.indexOf(joustBoostOf(week))]);
  const best = Math.max(...scores);
  // The day: the three games' results, a tie with the best set later (ranks below it), a tie in the same second completed later,
  // a player's second result below their first, and a zero
  const results: number[][] = [
    [1, scores[0]!, 100],
    [2, scores[1]!, 200],
    [3, scores[2]!, 300],
    [4, best, 400],
    [5, best, 400],
    [1, 0, 500],
    [6, 0, 600],
  ];
  const ranked = rankPuzzle(results.map(([player, score, at], order) => ({ player: player!, score: score!, at: at!, order: order + 1 })));
  return {
    version: 1,
    boosts: boosts.flat(),
    decks: decks.flat(),
    games: [...games, ...boosted].flat(),
    results: results.flat(),
    winner: ranked[0]!.player,
  };
}

if (import.meta.main) {
  const here = dirname(fileURLToPath(import.meta.url));
  const path = resolve(here, "../../../contracts/fixtures/puzzle.json");
  const fixture = puzzleFixture();
  // Keys in alphabetical order (the contracts' `read_json` reads them so), one array a line
  const body = Object.keys(fixture)
    .sort()
    .map((key) => `  "${key}": ${JSON.stringify((fixture as Record<string, unknown>)[key])}`)
    .join(",\n");
  writeFileSync(path, `{\n${body}\n}\n`);
  console.log(`wrote ${path}`);
}
