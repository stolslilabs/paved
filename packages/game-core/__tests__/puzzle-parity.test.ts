// Parity of the Puzzle with the contracts (#1193): `contracts/fixtures/puzzle.json` holds a day's decks from their deck seeds, games
// played on one day's deck with their own randoms, and a day's results with its winner (`scripts/puzzle-fixture.ts`). `Trial`'s
// tests (`paved::tests::trial`) read the same file: the decks from `withdraw_extra`, the games on the engine with a deck seed, the
// winner from the day's leader. A rule changed on one side fails the other's test; the file is rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { PUZZLE_TILES } from "../src/puzzle";
import { puzzleFixture } from "../scripts/puzzle-fixture";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/puzzle.json"), "utf8")) as ReturnType<
  typeof puzzleFixture
>;

describe("the Puzzle against the contracts' fixture", () => {
  test("the decks, the games and the winner are game-core's", () => {
    expect(fixture).toEqual(puzzleFixture());
  });

  test("every game of the day deals the day's deck, each in its own order", () => {
    const deck = fixture.decks.slice(1, 1 + PUZZLE_TILES);
    const sorted = (plans: number[]) => [...plans].sort((a, b) => a - b);
    const dealt: number[][] = [];
    let at = 0;
    while (at < fixture.games.length) {
      const n = fixture.games[at + 3]!;
      const plans = [deck[0]!];
      for (let m = 0; m < n; m++) plans.push(fixture.games[at + 4 + 6 * m + 4]!);
      dealt.push(plans);
      at += 4 + 6 * n;
    }
    expect(dealt).toHaveLength(5);
    for (const plans of dealt) expect(sorted(plans)).toEqual(sorted(deck));
    expect(dealt[0]).not.toEqual(dealt[1]);
  });

  test("a boost changes the scores, not the deal", () => {
    const finals: number[] = [];
    let at = 0;
    while (at < fixture.games.length) {
      const n = fixture.games[at + 3]!;
      finals.push(fixture.games[at + 4 + 6 * n - 1]!);
      at += 4 + 6 * n;
    }
    // The first game, then it with roads and with cities: each boost scores more
    expect(finals[3]).toBeGreaterThan(finals[0]!);
    expect(finals[4]).toBeGreaterThan(finals[0]!);
    expect(fixture.boosts).toEqual([2976, 1, 2977, 2, 2978, 1, 2979, 2]);
  });
});
