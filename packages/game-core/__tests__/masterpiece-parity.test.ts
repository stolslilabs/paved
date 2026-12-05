// Parity of the Masterpiece with the contracts (#1198): `contracts/fixtures/masterpiece.json` holds a week of each kind replayed from
// given words (the opens, the moves, the masterpiece, the score and the bucket after each), the buckets round their bounds, places by
// the histogram and the tiers (`scripts/masterpiece-fixture.ts`). `Voyage`'s tests (`paved::tests::masterpiece`) replay the same
// file on chain. A rule changed on one side fails the other's test; the file is rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import {
  MASTERPIECE_BUCKETS,
  MASTERPIECE_DAILY,
  masterpieceBucketBound,
  masterpieceBucketOf,
  masterpieceChainCards,
  masterpieceChainPick,
  masterpieceHistogramPlace,
  masterpieceTierOf,
} from "../src/masterpiece";
import { WEEKS, masterpieceFixture } from "../scripts/masterpiece-fixture";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/masterpiece.json"), "utf8")) as ReturnType<
  typeof masterpieceFixture
>;

/** The entries of each week of the file, and its trial. */
const weeksOf = (weeks: number[]): { trial: number; entries: number[][] }[] => {
  const out: { trial: number; entries: number[][] }[] = [];
  let at = 0;
  while (at < weeks.length) {
    const n = weeks[at + 2]!;
    out.push({ trial: weeks[at + 1]!, entries: Array.from({ length: n }, (_, i) => weeks.slice(at + 3 + 9 * i, at + 12 + 9 * i)) });
    at += 3 + 9 * n;
  }
  return out;
};

describe("the Masterpiece against the contracts' fixture", () => {
  test("the weeks, the buckets, the places and the tiers are game-core's", () => {
    expect(fixture).toEqual(masterpieceFixture(weeksOf(fixture.weeks).map((w) => w.trial)));
  }, 60_000); // Four weeks of a bot that tries every placement: 2 s measured on a quiet machine.

  test("every week plays its 84 tiles, discards on Tuesday and Saturday, and ends counted", () => {
    const weeks = weeksOf(fixture.weeks);
    expect(weeks).toHaveLength(WEEKS.length);
    for (const { entries } of weeks) {
      const moves = entries.filter((e) => e[0] === 1);
      expect(moves).toHaveLength(84);
      expect(moves.filter((e) => e[1] === 0).length).toBeGreaterThanOrEqual(2);
      expect(moves.at(-1)![8]).toBeGreaterThan(0);
      // Monday's card in hand kept across Tuesday's open; Thursday's open brings Wednesday's tiles first
      const opens = entries.filter((e) => e[0] === 0);
      expect(opens.map((e) => e[1])).toEqual([0, 1, 3, 4, 6]);
      expect(opens[1]![2]! - 1).toBeLessThan(MASTERPIECE_DAILY);
    }
    // The summer week ends on a crowned wonder: its nine tiles and more
    const summer = weeksOf(fixture.weeks)[2]!.entries.filter((e) => e[0] === 1).at(-1)!;
    expect(summer[6]).toBeGreaterThan(9);
  });

  test("the buckets are 5 % apart from 400, the last one open", () => {
    expect(masterpieceBucketOf(399)).toBe(0);
    expect(masterpieceBucketOf(400)).toBe(1);
    for (let bucket = 1; bucket < MASTERPIECE_BUCKETS; bucket++) {
      const bound = masterpieceBucketBound(bucket);
      expect(masterpieceBucketOf(bound)).toBe(bucket);
      expect(masterpieceBucketOf(bound - 1)).toBe(bucket - 1);
      expect(bound - masterpieceBucketBound(bucket - 1)).toBeLessThanOrEqual(Math.max(400, Math.ceil(bound * 0.05)));
    }
    expect(masterpieceBucketOf(10_000_000)).toBe(MASTERPIECE_BUCKETS - 1);
  });

  test("a bucket's boards share its best place: the kinder side of the exact ranking", () => {
    const counts = Array.from({ length: MASTERPIECE_BUCKETS }, () => 0);
    counts[47] = 1000;
    counts[48] = 1;
    // The exact ranking pays the top 1 % to 11 of 1,001 boards; the bucket pays it to the 1,000 that share bucket 47
    expect(masterpieceHistogramPlace(counts, 47)).toBe(2);
    expect(masterpieceTierOf(masterpieceHistogramPlace(counts, 47), 1001)?.id).toBe("top1");
  });

  test("a day's cards are twelve of the simple deck, the picks never repeat", () => {
    expect(masterpieceChainCards(2976, 0, 7n)).toHaveLength(MASTERPIECE_DAILY);
    let gone = 0n;
    const picks: number[] = [];
    for (let n = 0; n < 2 * MASTERPIECE_DAILY; n++) {
      const card = masterpieceChainPick(gone, 2, 99n)!;
      picks.push(card);
      gone |= 1n << BigInt(card);
    }
    expect(new Set(picks).size).toBe(24);
    // Monday's twelve first, then Tuesday's
    expect(picks.slice(0, 12).every((c) => c < 12)).toBe(true);
    expect(masterpieceChainPick(gone, 2, 99n)).toBeNull();
  });
});
