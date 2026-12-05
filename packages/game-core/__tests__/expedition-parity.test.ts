// Parity of the Expedition with the contracts (#1197): `contracts/fixtures/expedition.json` holds weeks' bags from their first VRF
// word, a week of each season replayed from given words (the draws, the moves, the refused cells), scripted boards that complete
// every objective, and the tiers (`scripts/expedition-fixture.ts`). `Voyage`'s tests (`paved::tests::voyage`) replay the same file
// on chain. A rule changed on one side fails the other's test; the file is rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { EXPEDITION_BAG, EXPEDITION_HAND, Expedition, expeditionChainBag, expeditionOrder, rationPicks } from "../src/expedition";
import { PlanType } from "../src/types/plan";
import { WEEKS, expeditionFixture } from "../scripts/expedition-fixture";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/expedition.json"), "utf8")) as ReturnType<
  typeof expeditionFixture
>;

/** The trial of each week the file was written with (the search is the script's, not the test's). */
const trialsOf = (weeks: number[]): number[] => {
  const trials: number[] = [];
  let at = 0;
  while (at < weeks.length) {
    trials.push(weeks[at + 1]!);
    at += 3 + 8 * weeks[at + 2]!;
  }
  return trials;
};

/** The entries of each week of the file. */
const entriesOf = (weeks: number[]): number[][][] => {
  const out: number[][][] = [];
  let at = 0;
  while (at < weeks.length) {
    const n = weeks[at + 2]!;
    out.push(Array.from({ length: n }, (_, i) => weeks.slice(at + 3 + 8 * i, at + 11 + 8 * i)));
    at += 3 + 8 * n;
  }
  return out;
};

describe("the Expedition against the contracts' fixture", () => {
  test("the bags, the weeks, the scripted boards and the tiers are game-core's", () => {
    expect(fixture).toEqual(expeditionFixture(trialsOf(fixture.weeks)));
  }, 60_000); // Four weeks of a bot that tries every card and cell: 9 s measured at a load average of 21.

  test("every week draws its 42 cards once, a full hand losing the rest", () => {
    const weeks = entriesOf(fixture.weeks);
    expect(weeks).toHaveLength(WEEKS.length);
    for (const entries of weeks) {
      const draws = entries.filter((e) => e[0] === 0);
      expect(draws.reduce((sum, e) => sum + e[2]! + e[3]!, 0)).toBe(EXPEDITION_BAG);
      expect(draws.some((e) => e[3]! > 0)).toBe(true);
      for (const e of draws) expect(e[4]!.toString(2).split("1").length - 1).toBeLessThanOrEqual(EXPEDITION_HAND);
      // Two discards, the first at no cost
      const discards = entries.filter((e) => e[0] === 1 && e[2] === 0);
      expect(discards).toHaveLength(2);
      // A refused cell off the map and one off the trail or past an edge
      expect(entries.filter((e) => e[0] === 2).map((e) => e[5])).toContain(1);
    }
  });

  test("the scripted boards complete every kind of objective", () => {
    const done: number[] = [];
    let at = 0;
    while (at < fixture.scripts.length) {
      const n = fixture.scripts[at + 1]!;
      done.push(fixture.scripts[at + 2 + 6 * n - 1]!);
      at += 2 + 6 * n;
    }
    // Each season's landmark (a forest, a city, a road, a wonder surrounded), then the villages and the ruin
    expect(done).toEqual([8, 8, 8, 8, 6]);
  });

  test("a bag holds the map's needs and 42 cards, the picks never repeat", () => {
    const bag = expeditionChainBag(2979, 1n);
    expect(bag).toHaveLength(EXPEDITION_BAG);
    const picks = rationPicks(0n, EXPEDITION_BAG, 7n);
    expect(new Set(picks).size).toBe(EXPEDITION_BAG);
  });

  test("the mock's own order is unchanged, so the boards it saved replay as they were", () => {
    // A board the mock saved before the chain's draw existed (its week, seed and log are all it keeps)
    const seed = 1852842714161659007789832808963575730156720768275314192065117418067095191108n;
    expect(expeditionOrder(2970, seed)[0]).toBe(PlanType.CCCCCFFFC);
    const board = Expedition.replay(2970, seed, [
      { k: "draw", day: 0 },
      { k: "build", card: 0, o: 2, x: 0, y: 1 },
    ]);
    expect(board.laid).toBe(1);
  });
});
