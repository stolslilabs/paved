// Generates `contracts/fixtures/expedition.json` (#1197, C5): Expedition weeks as game-core rules them (`expedition.ts`), for the
// contracts' `paved::tests::voyage` and game-core's `__tests__/expedition-parity.test.ts`, which both read it. Four parts:
// - `bags`: a week's bag from its first VRF word: `[week, trial, 42 plan codes]`, the word `Poseidon(week, 0, trial)` (a JSON
//   number holds no felt), the seed `expeditionBagSeed(week, word)`;
// - `weeks`: a week of each season replayed from given words, `[week, trial, n, entry x n]`, day `d`'s word `Poseidon(week, d,
//   trial)` (day 0's also seeds the bag). An entry is a draw `[0, day, drawn, lost, hand, 0, 0, 0]` (`hand` the cards held after
//   it, bit `c` for card `c` of the bag), a move `[1, card, orientation, x, y, plan, total, done]` (orientation 0 a discard; `x`,
//   `y` the contracts' coordinates; the week's total and the objectives done after it) or a refused move `[2, card, orientation,
//   x, y, reason, 0, 0]` (`reason` 1 off the map, 2 not on the trail, 3 an edge that does not match: the engine's). Day 3 is never
//   drawn, so day 4 brings 12 cards to a hand that keeps some: a draw loses cards. A card is discarded on Monday (at no cost) and
//   on Saturday. The moves are a greedy bot's (the most points, then nearest the landmark's cells, else an objective's site).
//   `trial` is the first of 0 to 39 whose week completes the most objectives;
// - `scripts`: boards that complete each season's landmark, the villages and the ruin, from given hands (`SCRIPTS`);
// - `tiers`: `[score, cobbles]`, the tier of scores round each threshold.
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/expedition-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { CENTER } from "../src/engine";
import { poseidon } from "../src/engine/draw";
import {
  EXPEDITION_BAG,
  EXPEDITION_BOUNDS,
  EXPEDITION_HAND,
  EXPEDITION_RATION,
  Expedition,
  expeditionChainBag,
  expeditionBagSeed,
  expeditionTierOf,
  rationPicks,
  type ExpeditionObjectiveId,
} from "../src/expedition";
import { OrientationType } from "../src/types/orientation";
import { PlanType } from "../src/types/plan";

const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);
const OBJECTIVE_BITS: Record<ExpeditionObjectiveId, number> = { crossroads: 1, ruin: 2, villages: 4, landmark: 8 };

/** The weeks of the fixture: 2976 to 2979, winter to autumn. */
export const WEEKS = [2976, 2977, 2978, 2979];
/** The days drawn: every day but Thursday (3), so Friday's draw brings 12. */
export const DRAW_DAYS = [0, 1, 2, 4, 5, 6];
const TRIALS = 40;

/** Day `day`'s VRF word of a week's trial. */
export const wordOf = (week: number, day: number, trial: number): bigint => poseidon(week, day, trial);

/** A week's bag from its first word, as plan codes. */
export const bagOf = (week: number, trial: number): number[] =>
  expeditionChainBag(week, expeditionBagSeed(week, wordOf(week, 0, trial))).map((plan) => PLANS.indexOf(plan));

const done = (board: Expedition): number => board.done.reduce((bits, id) => bits | OBJECTIVE_BITS[id], 0);

/** A week of `trial` played by the bot: the fixture's entries, and the objectives it completed. */
export function playWeek(week: number, trial: number): { entries: number[][]; done: number } {
  const bag = expeditionChainBag(week, expeditionBagSeed(week, wordOf(week, 0, trial)));
  // The chain's picks, day by day: due since the last day drawn (6 a day), whatever the hand holds; the first fill the hand
  let gone = 0n;
  let last = -1;
  const order: PlanType[] = [];
  const cards: number[] = [];
  const picksOf = new Map<number, number[]>();
  for (const day of DRAW_DAYS) {
    const due = Math.min((day - last) * EXPEDITION_RATION, EXPEDITION_BAG - cards.length);
    const picks = rationPicks(gone, due, wordOf(week, day, trial));
    for (const card of picks) gone |= 1n << BigInt(card);
    picksOf.set(day, picks);
    cards.push(...picks);
    order.push(...picks.map((card) => bag[card]!));
    last = day;
  }
  const board = new Expedition(week, 0n, order);
  const chainCard = (card: number): number => cards[card]!;
  const handBits = (): number => board.hand.reduce((bits, c) => bits + 2 ** chainCard(c.card), 0);
  const entries: number[][] = [];
  let refusedOnce = false;
  for (const day of DRAW_DAYS) {
    const { drawn, lost } = board.draw(day);
    entries.push([0, day, drawn, lost, handBits(), 0, 0, 0]);
    if (!refusedOnce) {
      entries.push(...refusals(board, chainCard));
      refusedOnce = true;
    }
    // A discard on Monday (nothing to take yet) and on Saturday (50 of the total)
    if (day === 0 || day === 5) {
      const card = board.hand[board.hand.length - 1]!;
      board.discard(card.card);
      entries.push([1, chainCard(card.card), 0, 0, 0, PLANS.indexOf(card.plan), board.score, done(board)]);
    }
    // Keep two cards in hand on the days before the skipped one, so that Friday's draw overflows
    const keep = day < 3 ? 2 : 0;
    while (board.hand.length > keep) {
      const move = best(board);
      if (move) {
        const held = board.hand.find((c) => c.card === move.card)!;
        board.build(move.card, move.placement);
        entries.push([1, chainCard(move.card), ORIENTATIONS.indexOf(move.placement.orientation), move.placement.x + CENTER, move.placement.y + CENTER, PLANS.indexOf(held.plan), board.score, done(board)]);
        continue;
      }
      if (day < 6) break;
      const card = board.hand[0]!;
      board.discard(card.card);
      entries.push([1, chainCard(card.card), 0, 0, 0, PLANS.indexOf(card.plan), board.score, done(board)]);
    }
  }
  if (board.hand.length > EXPEDITION_HAND) throw new Error("hand over its cap");
  return { entries, done: done(board) };
}

/** The bot's move: of every card and legal placement, the most points and bonuses, then the nearest an objective not done. */
function best(board: Expedition): { card: number; placement: { orientation: OrientationType; x: number; y: number } } | null {
  // The empty cells round the landmark's tiles while it is not done, else the sites of the objectives not done
  const open = board.objectives().filter((o) => !o.done);
  const landmark = open.find((o) => o.id === "landmark");
  const near = (tiles: readonly { x: number; y: number }[]) =>
    tiles.flatMap((t) => [-1, 0, 1].flatMap((dx) => [-1, 0, 1].map((dy) => ({ x: t.x + dx, y: t.y + dy })))).filter((c) => board.rules.tileAt(c.x, c.y) === null);
  const targets = landmark
    ? near(board.map.sites.filter((s) => landmark.sites.includes(s.id)).flatMap((s) => s.tiles))
    : open.flatMap((o) => board.map.sites.filter((s) => o.sites.includes(s.id)).flatMap((s) => s.tiles));
  let pick: { card: number; placement: { orientation: OrientationType; x: number; y: number } } | null = null;
  let value = -Infinity;
  for (const held of board.hand) {
    for (const placement of board.legalPlacements(held.plan)) {
      const trial = board.clone();
      const move = trial.build(held.card, placement);
      const distance = targets.length === 0 ? 0 : Math.min(...targets.map((t) => Math.abs(t.x - placement.x) + Math.abs(t.y - placement.y)));
      const score = move.points - 40 * distance;
      if (score > value) {
        value = score;
        pick = { card: held.card, placement };
      }
    }
  }
  return pick;
}

/** Refused moves of the first hand card on the fresh board: off the map, next to an unreached landmark only, an edge that does not match. */
function refusals(board: Expedition, chainCard: (card: number) => number): number[][] {
  const held = board.hand[0]!;
  const out: number[][] = [];
  const north = ORIENTATIONS.indexOf(OrientationType.North);
  out.push([2, chainCard(held.card), north, EXPEDITION_BOUNDS.maxX + 1 + CENTER, CENTER, 1, 0, 0]);
  // A cell beside the ruin only (its east side), in an orientation the engine takes: not on the trail
  const ruin = board.map.sites.find((s) => s.id === "ruin")!.tiles[0]!;
  const beside = (ORIENTATIONS.slice(1) as OrientationType[]).find(
    (o) => board.refusal(held.plan, { orientation: o, x: ruin.x + 1, y: ruin.y }) === "Expedition: not on the trail",
  );
  if (beside) out.push([2, chainCard(held.card), ORIENTATIONS.indexOf(beside), ruin.x + 1 + CENTER, ruin.y + CENTER, 2, 0, 0]);
  // A side of the camp whose edge the card does not match
  for (const [x, y] of [
    [0, 1],
    [1, 0],
    [0, -1],
    [-1, 0],
  ] as const) {
    for (const o of ORIENTATIONS.slice(1) as OrientationType[]) {
      const refused = board.refusal(held.plan, { orientation: o, x, y });
      if (refused === "Tile: cannot place") {
        out.push([2, chainCard(held.card), ORIENTATIONS.indexOf(o), x + CENTER, y + CENTER, 3, 0, 0]);
        return out;
      }
    }
  }
  return out;
}

/** The scores whose tier the fixture lists: each threshold, one below and one above. */
export const TIER_SCORES = [0, 1, 3_999, 4_000, 4_001, 5_999, 6_000, 6_001, 7_999, 8_000, 8_001, 9_999, 10_000, 10_001, 25_000];

/** The trial of `week` whose week completes the most objectives (the first on a tie). */
export function bestTrial(week: number): number {
  let chosen = 0;
  let most = -1;
  for (let trial = 0; trial < TRIALS; trial++) {
    const count = playWeek(week, trial).done.toString(2).split("1").length - 1;
    if (count > most) {
      most = count;
      chosen = trial;
    }
  }
  return chosen;
}

type Step = [PlanType, OrientationType, number, number];
const { North, East, South, West } = OrientationType;
const WILD = PlanType.WFFFFFFFF;
const CAP = PlanType.FFFFFFCFF;
const STRAIGHT = PlanType.RFFFRFFFR;
const CURVE = PlanType.RFRFFFFFR;
const wild = (cells: number[][]): Step[] => cells.map(([x, y]) => [WILD, North, x!, y!]);
/** North from the camp to the cell under a far landmark: the cap that closes the camp's city, then three plain tiles. */
const NORTH_TRAIL: Step[] = [[CAP, North, 0, 1], ...wild([[0, 2], [0, 3], [0, 4]])];

/**
 * The scripted boards (game-core's own tests of the landmarks, `__tests__/expedition.test.ts`): each season's landmark done by a
 * given hand, then the two villages linked and the ruin surrounded. `[week, n, (plan, orientation, x, y, total, done) x n]`: the
 * contracts' test writes the week's bag with these plans (card `i` the `i`-th step) and the hand with all of them, then lays them.
 */
export const SCRIPTS: readonly (readonly [number, readonly Step[]])[] = [
  [2979, [...NORTH_TRAIL, [CURVE, East, -1, 5], [CURVE, North, 1, 5], [STRAIGHT, East, -1, 6], [STRAIGHT, East, 1, 6], [CURVE, South, -1, 7], [CURVE, West, 1, 7]]],
  [2976, [...NORTH_TRAIL, [CAP, East, 1, 5], [CAP, West, -1, 5], [CAP, East, 1, 6], [CAP, West, -1, 6], [CAP, North, 0, 7]]],
  [2977, [...NORTH_TRAIL, [WILD, North, 0, 5], [STRAIGHT, North, 0, 6], [STRAIGHT, North, 1, 6], [STRAIGHT, North, 3, 6], [STRAIGHT, North, -2, 6], [STRAIGHT, North, -3, 6]]],
  [2978, [...NORTH_TRAIL, ...wild([[0, 5], [-1, 5], [1, 5], [-1, 6], [1, 6], [-1, 7], [0, 7], [1, 7]])]],
  [2978, [[STRAIGHT, North, -1, 0], [STRAIGHT, North, 1, 0], [STRAIGHT, North, -2, 0], [STRAIGHT, North, 2, 0], ...wild([[-1, -1], [-1, -2], [-1, -3], [-1, -4], [-2, -4], [-3, -4], [-3, -3], [-3, -2], [-2, -2]])]],
];

/** A scripted board played: its steps with the week's total and the objectives done after each. */
export function playScript(week: number, steps: readonly Step[]): number[] {
  const board = new Expedition(week, 0n, steps.map(([plan]) => plan));
  // A day drawn each time the hand is empty (the contracts' test gives the whole hand at once)
  let day = 0;
  const out: number[] = [];
  steps.forEach(([plan, orientation, x, y], index) => {
    if (board.hand.length === 0) board.draw(day++);
    board.build(index, { orientation, x, y });
    out.push(PLANS.indexOf(plan), ORIENTATIONS.indexOf(orientation), x + CENTER, y + CENTER, board.score, done(board));
  });
  return out;
}

/** The fixture as game-core computes it, the weeks played with `trials` (one per week of `WEEKS`). */
export function expeditionFixture(trials: readonly number[] = WEEKS.map(bestTrial)) {
  const weeks = WEEKS.flatMap((week, index) => {
    const { entries } = playWeek(week, trials[index]!);
    return [week, trials[index]!, entries.length, ...entries.flat()];
  });
  const bags = WEEKS.flatMap((week) => [week, 7, ...bagOf(week, 7)]);
  const scripts = SCRIPTS.flatMap(([week, steps]) => [week, steps.length, ...playScript(week, steps)]);
  const tiers = TIER_SCORES.flatMap((score) => [score, expeditionTierOf(score)?.cobbles ?? 0]);
  return { version: 1, bags, scripts, tiers, weeks };
}

if (import.meta.main) {
  const here = dirname(fileURLToPath(import.meta.url));
  const path = resolve(here, "../../../contracts/fixtures/expedition.json");
  const fixture = expeditionFixture();
  // Keys in alphabetical order (the contracts' `read_json` reads them so), one array a line
  const body = Object.keys(fixture)
    .sort()
    .map((key) => `  "${key}": ${JSON.stringify((fixture as Record<string, unknown>)[key])}`)
    .join(",\n");
  writeFileSync(path, `{\n${body}\n}\n`);
  console.log(`wrote ${path}`);
}
