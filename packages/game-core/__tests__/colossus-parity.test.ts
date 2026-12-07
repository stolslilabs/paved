// Parity of the Colossus with the contracts (#1199): `contracts/fixtures/colossus.json` holds a site's boards as raised, a week played by
// 30 builders (every tile laid or refused, its stones, the gauge, the seals), the boards and the site at the end, the top ten and the
// claims (`scripts/colossus-fixture.ts`). `Colossus`'s tests (`paved::tests::colossus`) replay the same file on chain. A rule changed on
// one side fails the other's test; the file is rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { COLOSSUS_RATION, colossusChainHand, colossusChainSource } from "../src/colossus";
import { CHECKPOINT, REFUSALS, WEEK, colossusFixture, packCells, seedOf } from "../scripts/colossus-fixture";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/colossus.json"), "utf8")) as ReturnType<typeof colossusFixture>;

/** The attempts of the file: `[time, builder, card, board, orientation, x, y, outcome, stones, gauge, k, sealed x k]`. */
const attemptsOf = (words: number[]): number[][] => {
  const out: number[][] = [];
  let at = 0;
  while (at < words.length) {
    const k = words[at + 10]!;
    out.push(words.slice(at, at + 11 + k));
    at += 11 + k;
  }
  return out;
};

describe("the Colossus against the contracts' fixture", () => {
  test("the boards, the week, the end, the top ten and the claims are game-core's", () => {
    expect(fixture).toEqual(colossusFixture());
  }, 60_000); // A week of 30 builders who search every board: about 4 s measured.

  test("the week lays tiles on every board, the heart once open, and meets every refusal and a seal", () => {
    const attempts = attemptsOf(fixture.attempts);
    const laid = attempts.filter((a) => a[7] === 0);
    expect(laid.length).toBeGreaterThan(500);
    expect(new Set(laid.map((a) => a[3])).size).toBe(13);
    const outcomes = new Set(attempts.map((a) => a[7]));
    for (const code of [1, 3, 4, 5, 6, 7, 8]) expect(outcomes).toContain(code);
    expect(Object.values(REFUSALS)).toContain(9);
    expect(attempts.some((a) => a[10]! > 0)).toBe(true);
    // At least three tiers reached: the heart opened at the second
    expect(fixture.ends.at(-1)! & 0x7).toBe(0x7);
    expect(fixture.top).toHaveLength(30);
  });

  test("a checkpoint before every 16th attempt holds the site as the contracts store it", () => {
    const words = 4 + 171 + 30 * 4 + 10 * 3;
    const attempts = attemptsOf(fixture.attempts);
    expect(fixture.checkpoints).toHaveLength(Math.ceil(attempts.length / CHECKPOINT) * words);
    // The first: nothing laid, the boards as raised; each starts at an attempt
    expect(fixture.checkpoints.slice(4, 4 + 171)).toEqual(packCells(fixture.starts.slice(0, 1024)));
    const starts = new Set<number>();
    let at = 0;
    for (const a of attempts) {
      starts.add(at);
      at += a.length;
    }
    for (let i = 0; i < fixture.checkpoints.length; i += words) expect(starts).toContain(fixture.checkpoints[i]);
  });

  test("a hand is three cards of the base deck from the week's seed, the day and the address", () => {
    const seed = seedOf(WEEK);
    const hand = colossusChainHand(seed, 2, 0x1000n);
    expect(hand.map((c) => c.card)).toEqual([6, 7, 8]);
    expect(hand).toHaveLength(COLOSSUS_RATION);
    expect(colossusChainSource(WEEK, seed).ration(2, "0x1000")).toEqual(hand);
    expect(colossusChainHand(seed, 2, 0x1001n)).not.toEqual(hand);
  });
});
