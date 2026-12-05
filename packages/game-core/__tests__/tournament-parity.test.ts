// Parity of the Tournament with the contracts (#1194): `contracts/fixtures/tournament.json` holds the groups' carry, groups' shuffles
// and whole weeks played on materialised brackets (`scripts/tournament-fixture.ts`). `Tournament`'s tests (`paved::tests::tournament`)
// read the same file: the carry and the shuffles from `rules`, and each week played through the contract (registration, the draw with
// the week's word, each game entered and recorded, each claim), whose bracket is never stored. A rule changed on one side fails the
// other's test; the file is rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { poseidon } from "../src/engine/draw";
import { tournamentPosition, tournamentShuffle } from "../src/tournament";
import { tournamentFixture } from "../scripts/tournament-fixture";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/tournament.json"), "utf8")) as ReturnType<
  typeof tournamentFixture
>;

/** The weeks' rows: `[group, index, into, bracket, seat, (score + 1, offset) x 6, reached, champion, cobbles]`. */
function weeks(): { counts: number[]; rows: number[][] }[] {
  const out: { counts: number[]; rows: number[][] }[] = [];
  let at = 0;
  while (at < fixture.weeks.length) {
    const n = fixture.weeks[at + 1]!;
    const counts = fixture.weeks.slice(at + 2, at + 11);
    at += 11;
    const rows = Array.from({ length: n }, (_, k) => fixture.weeks.slice(at + 20 * k, at + 20 * (k + 1)));
    at += 20 * n;
    out.push({ counts, rows });
  }
  return out;
}

describe("the Tournament against the contracts' fixture", () => {
  test("the carry, the shuffles and the weeks are game-core's", () => {
    expect(fixture).toEqual(tournamentFixture());
  });

  test("a shuffle deals every index of its group once", () => {
    for (const players of [2, 3, 17, 64, 65, 150, 1_000]) {
      const shuffle = tournamentShuffle(players, poseidon(players));
      const dealt = new Set(Array.from({ length: players }, (_, i) => tournamentPosition(i, players, shuffle)));
      expect(dealt.size).toBe(players);
      expect(Math.max(...dealt)).toBe(players - 1);
    }
  });

  test("each bracket has one champion, and a player who never played claims nothing", () => {
    for (const { counts, rows } of weeks()) {
      expect(rows).toHaveLength(counts.reduce((a, b) => a + b, 0));
      const brackets = new Set(rows.map((r) => `${r[2]}:${r[3]}`));
      expect(rows.filter((r) => r[18] === 1)).toHaveLength(brackets.size);
      for (const r of rows) {
        const played = [0, 1, 2, 3, 4, 5].some((round) => r[5 + 2 * round] !== 0);
        if (!played) expect(r[19]).toBe(0);
      }
    }
  });
});
