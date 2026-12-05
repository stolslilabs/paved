// Parity of the Joust with the contracts (#1196): `contracts/fixtures/joust.json` holds the bands, the rating's changes, the scores,
// the outcomes, pairings and two whole weeks (`scripts/joust-fixture.ts`). `Guild`'s tests (`paved::tests::joust`) read the same
// file: the rules from `paved::joust::rules`, and the weeks played through the contract (registration, the pairing with the week's
// word, each game entered and recorded, each settlement and claim). A rule changed on one side fails the other's test; the file is
// rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { poseidon } from "../src/engine/draw";
import { JOUST_BAND, JOUST_BANDS, joustBandOf, joustDraw, joustPairs, joustRatingChange } from "../src/joust";
import { joustFixture } from "../scripts/joust-fixture";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/joust.json"), "utf8")) as ReturnType<typeof joustFixture>;

describe("the Joust against the contracts' fixture", () => {
  test("the bands, the ratings, the scores, the pairings and the weeks are game-core's", () => {
    expect(fixture).toEqual(joustFixture());
  });

  test("a win's change is a step of 0 to 32 over the difference, a loss's 32 less and a draw's 16 less", () => {
    let last = 0;
    for (let d = -1_000; d <= 1_000; d++) {
      const win = joustRatingChange(1_000, 1_000 + d, "win");
      expect(win === last || win === last + 1).toBe(true);
      // `===`: `Math.round` gives -0 where the contract's integers give 0
      expect(joustRatingChange(1_000, 1_000 + d, "loss") === win - 32).toBe(true);
      expect(joustRatingChange(1_000, 1_000 + d, "draw") === win - 16).toBe(true);
      last = win;
    }
    expect(last).toBe(32);
  });

  test("the contracts' pairing is the rule of `joustPairs`: the bands from the highest, the carry, one bye at most", () => {
    const random = () => 0.5;
    for (const ratings of [
      [1_000, 1_000, 1_000],
      [1_220, 1_010, 1_090, 980, 30],
      [3_500, -40, 3_150, 2_000],
    ]) {
      const entries = ratings.map((rating, id) => ({ id, rating }));
      const seeded = joustDraw(entries, poseidon(7n));
      const shuffled = joustPairs(entries, random);
      // The same number of pairs and the same bands met, whoever meets whom inside a band
      expect(seeded.pairs).toHaveLength(shuffled.pairs.length);
      expect(seeded.bye === null).toBe(shuffled.bye === null);
      const bands = (pairs: { rating: number }[][]) =>
        pairs.map((p) => p.map((e) => joustBandOf(e.rating)).sort().join()).sort();
      expect(bands(seeded.pairs)).toEqual(bands(shuffled.pairs));
    }
    expect(joustBandOf(-1)).toBe(0);
    expect(joustBandOf(10_000)).toBe((JOUST_BANDS - 1) * JOUST_BAND);
  });
});
