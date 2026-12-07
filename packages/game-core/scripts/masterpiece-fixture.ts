// Generates `contracts/fixtures/masterpiece.json` (#1198, C6): Masterpiece weeks as game-core rules them (`masterpiece.ts`), for the
// contracts' `paved::tests::masterpiece` and game-core's `__tests__/masterpiece-parity.test.ts`, which both read it. Four parts:
// - `weeks`: a week of each kind (city, road, crowned wonder, forest) replayed from given words, `[week, trial, n, entry x n]`, the
//   open of day `d`'s word `Poseidon(week, d, trial)`. An entry is an open `[0, day, hand, 0, 0, 0, 0, 0, 0]` (`hand` the card in hand
//   after it, `1 + 12 d + c` for card `c` of day `d`'s cards, 0 none) or a move `[1, orientation, x, y, plan, points, size, score,
//   bucket]` (orientation 0 a discard; `x`, `y` the contracts' coordinates; the masterpiece after it, the score and the bucket plus 1,
//   0 when not counted). Days 2 and 5 are never opened, so their tiles wait for the next open; Monday's last four tiles wait for
//   Tuesday, the card in hand kept across the open. A tile is discarded on Tuesday and on Saturday, and when it fits nowhere. The
//   moves are a greedy bot's (the masterpiece's points, then the best open structure of the kind). `trial` is the first of 0 to
//   `TRIALS - 1` whose week ends counted (a crowned wonder in summer);
// - `buckets`: `[score, bucket]`, the bucket of scores round the bounds;
// - `ranks`: a histogram and a board's bucket, `[k, (bucket, count) x k, bucket, place, counted, cobbles]`: the place by the
//   histogram and its tier;
// - `tiers`: `[place, counted, cobbles]`.
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/masterpiece-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { CENTER } from "../src/engine";
import { poseidon } from "../src/engine/draw";
import {
  MASTERPIECE_BUCKETS,
  MASTERPIECE_DAILY,
  Masterpiece,
  masterpieceBucketBound,
  masterpieceBucketOf,
  masterpieceCardBit,
  masterpieceChainCards,
  masterpieceChainPick,
  masterpieceChainSeed,
  masterpieceCounted,
  masterpieceHistogramPlace,
  masterpieceHistogramTier,
  masterpieceTierOf,
} from "../src/masterpiece";
import { OrientationType } from "../src/types/orientation";
import { PlanType } from "../src/types/plan";

const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);

/** The weeks of the fixture: 2976 to 2979, a city, a road, a crowned wonder, a forest. */
export const WEEKS = [2976, 2977, 2978, 2979];
/** The days opened: every day but Wednesday (2) and Saturday (5), whose tiles wait for the next open. */
export const OPEN_DAYS = [0, 1, 3, 4, 6];
const TRIALS = 40;

/** Day `day`'s VRF word of a week's trial. */
export const wordOf = (week: number, day: number, trial: number): bigint => poseidon(week, day, trial);

/** A board's bucket as the contracts keep it: the bucket plus 1, 0 when its masterpiece is not counted. */
const bucketOf = (board: Masterpiece): number => (masterpieceCounted(board.piece()) ? 1 + masterpieceBucketOf(board.score) : 0);

/** The bot's placement of the next tile: the most points of the masterpiece, then the open structure worth the most; null: none fits. */
function best(board: Masterpiece): { orientation: OrientationType; x: number; y: number } | null {
  let found: { orientation: OrientationType; x: number; y: number } | null = null;
  let value = -1;
  for (const placement of board.legalPlacements()) {
    const next = board.clone();
    next.build(placement);
    const v = 2 * (next.piece()?.points ?? 0) + (next.prospect()?.worth ?? 0);
    if (v > value) {
      value = v;
      found = placement;
    }
  }
  return found;
}

/** A week of `trial` played by the bot on the chain's draws: the fixture's entries and the board at the end. */
export function playWeek(week: number, trial: number): { entries: number[][]; board: Masterpiece } {
  // The chain's state of the board: the cards gone (played or in hand), the days opened, the seed, the card in hand
  let gone = 0n;
  let opened = 0;
  let seed = 0n;
  let hand: number | null = null;
  const cards: PlanType[][] = [];
  const take = () => {
    hand = masterpieceChainPick(gone, opened, seed);
    if (hand !== null) gone |= masterpieceCardBit(hand);
  };
  // The order is the chain's picks, known one at a time: the board holds the array, which grows as the picks come
  const order: PlanType[] = [];
  const board = new Masterpiece(week, 0n, order);
  const entries: number[][] = [];
  const play = (entry: { k: "build"; o: number; x: number; y: number } | { k: "discard" }, plan: PlanType) => {
    board.apply(entry);
    const piece = board.piece();
    const [o, x, y] = entry.k === "build" ? [entry.o, entry.x + CENTER, entry.y + CENTER] : [0, 0, 0];
    entries.push([1, o, x, y, PLANS.indexOf(plan), piece?.points ?? 0, piece?.size ?? 0, board.score, bucketOf(board)]);
  };
  for (const day of OPEN_DAYS) {
    const word = wordOf(week, day, trial);
    for (let d = opened; d <= day; d++) cards[d] = masterpieceChainCards(week, d, word);
    opened = day + 1;
    seed = masterpieceChainSeed(word);
    if (hand === null) take();
    entries.push([0, day, hand === null ? 0 : hand + 1, 0, 0, 0, 0, 0, 0]);
    // Monday keeps its last four tiles for Tuesday; Tuesday's fifth tile and Saturday's first are discarded
    let today = 0;
    while (hand !== null && !(day === 0 && today === MASTERPIECE_DAILY - 4)) {
      const card: number = hand;
      const plan = cards[Math.floor(card / MASTERPIECE_DAILY)]![card % MASTERPIECE_DAILY]!;
      order.push(plan);
      const forced = (day === 1 && today === 4) || (day === 6 && today === 0);
      const placement = forced ? null : best(board);
      if (placement) play({ k: "build", o: ORIENTATIONS.indexOf(placement.orientation), x: placement.x, y: placement.y }, plan);
      else play({ k: "discard" }, plan);
      take();
      today += 1;
    }
  }
  return { entries, board };
}

/** Whether a week's end is the one the fixture wants: counted, and in summer a wonder crowned (larger than its nine tiles). */
const wanted = (board: Masterpiece): boolean => {
  const piece = board.piece();
  return masterpieceCounted(piece) && (board.kind !== "wonder" || (piece?.size ?? 0) > 9);
};

/** The fixture's histograms: a board's bucket among the counted boards of others. */
const RANKS: { counts: [number, number][]; bucket: number }[] = [
  { counts: [[40, 1]], bucket: 40 },
  { counts: [[10, 50], [20, 30], [30, 19], [95, 1]], bucket: 30 },
  { counts: [[10, 50], [20, 30], [30, 19], [95, 1]], bucket: 20 },
  { counts: [[10, 50], [20, 30], [30, 19], [95, 1]], bucket: 10 },
  { counts: [[10, 50], [20, 30], [30, 19], [95, 1]], bucket: 95 },
  { counts: [[0, 3], [5, 2]], bucket: 0 },
  { counts: [[0, 3], [5, 2]], bucket: 5 },
  { counts: [[47, 1000], [48, 1]], bucket: 47 },
];

export function masterpieceFixture(trials?: readonly number[]) {
  const weeks: number[] = [];
  WEEKS.forEach((week, index) => {
    let chosen = trials?.[index];
    if (chosen === undefined) {
      chosen = 0;
      for (let trial = 0; trial < TRIALS; trial++) {
        if (wanted(playWeek(week, trial).board)) {
          chosen = trial;
          break;
        }
      }
    }
    const { entries } = playWeek(week, chosen);
    weeks.push(week, chosen, entries.length, ...entries.flat());
  });
  const buckets: number[] = [];
  for (const bucket of [1, 2, 3, 10, 47, 94, 95]) {
    const bound = masterpieceBucketBound(bucket);
    buckets.push(bound - 1, masterpieceBucketOf(bound - 1), bound, masterpieceBucketOf(bound));
  }
  buckets.push(0, masterpieceBucketOf(0), 1_000_000, masterpieceBucketOf(1_000_000));
  const ranks: number[] = [];
  for (const rank of RANKS) {
    const counts = Array.from({ length: MASTERPIECE_BUCKETS }, () => 0);
    for (const [bucket, count] of rank.counts) counts[bucket] = count;
    const total = counts.reduce((sum, n) => sum + n, 0);
    const tier = masterpieceHistogramTier(counts, rank.bucket);
    ranks.push(rank.counts.length, ...rank.counts.flat(), rank.bucket, masterpieceHistogramPlace(counts, rank.bucket), total, tier?.cobbles ?? 0);
  }
  const tiers: number[] = [];
  for (const counted of [1, 2, 3, 7, 20, 99, 100, 101, 200, 1234]) {
    const places = new Set([1, 2, Math.ceil(counted / 100), Math.ceil(counted / 100) + 1, Math.ceil(counted / 20), Math.ceil(counted / 20) + 1, Math.ceil(counted / 5), Math.ceil(counted / 5) + 1, Math.ceil(counted / 2), Math.ceil(counted / 2) + 1, counted]);
    for (const place of [...places].filter((p) => p >= 1 && p <= counted).sort((a, b) => a - b)) tiers.push(place, counted, masterpieceTierOf(place, counted)?.cobbles ?? 0);
  }
  return { buckets, ranks, tiers, version: 1, weeks };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const out = resolve(dirname(fileURLToPath(import.meta.url)), "../../../contracts/fixtures/masterpiece.json");
  writeFileSync(out, `${JSON.stringify(masterpieceFixture())}\n`);
  console.log(`wrote ${out}`);
}
