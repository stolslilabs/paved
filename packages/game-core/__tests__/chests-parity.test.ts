// Parity of `rules/chests.ts` with the contracts (#1187): `contracts/fixtures/chests.json` holds the ranks, the daily cap,
// the Cobble chance at each league and the draws of chests from given random words (each the Poseidon of its seed).
// `Account`'s tests (`paved::tests::chests`) read the same file. A rule changed on one side fails the other's test.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { poseidon } from "../src/engine/draw";
import {
  CHEST_CHOICES,
  CHEST_COBBLES,
  CHEST_COBBLE_BPS,
  CHEST_RANKS,
  PVP_CHESTS_PER_DAY,
  TOP_LEAGUE,
  type ChestRank,
  cobbleChanceBps,
  drawChest,
  leagueBoostBps,
  pvpChestGranted,
  pvpChestRank,
  storyChestRank,
} from "../src/rules/chests";
import { BASE_PLAN_CODES, baseCopies } from "../src/rules/rarity";

interface ChestsFixture {
  version: number;
  per_day: number;
  cobbles: number;
  top_league: number;
  choices: number[];
  cobble_bps: number[];
  copies: number[];
  boost: number[];
  chance: number[][];
  pvp: number[][];
  story: number[][];
  cap: number[][];
  draws: number[][];
}

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/chests.json"), "utf8")) as ChestsFixture;

/** The contracts' rank: 0 none, 1 basic, 2 rare, 3 epic. */
const rankNumber = (rank: ChestRank | null): number => (rank === null ? 0 : CHEST_RANKS.indexOf(rank) + 1);
const rankOf = (n: number): ChestRank => CHEST_RANKS[n - 1]!;

describe("rules/chests.ts against the contracts' fixture", () => {
  test("the tables: choices, Cobbles, the cap, the base deck's copies", () => {
    expect(fixture.version).toBe(1);
    expect(PVP_CHESTS_PER_DAY).toBe(fixture.per_day);
    expect(CHEST_COBBLES).toBe(fixture.cobbles);
    expect(TOP_LEAGUE).toBe(fixture.top_league);
    expect(CHEST_RANKS.map((rank) => CHEST_CHOICES[rank])).toEqual(fixture.choices);
    expect(CHEST_RANKS.map((rank) => CHEST_COBBLE_BPS[rank])).toEqual(fixture.cobble_bps);
    expect(BASE_PLAN_CODES.map(baseCopies)).toEqual(fixture.copies);
  });

  test("the Cobble chance at each league", () => {
    fixture.boost.forEach((boost, league) => expect(leagueBoostBps(league)).toBe(boost));
    fixture.chance.forEach((row, index) =>
      row.forEach((chance, league) => expect(cobbleChanceBps(rankOf(index + 1), league)).toBe(chance)),
    );
  });

  test("the ranks and the daily cap", () => {
    for (const [stars, rank] of fixture.pvp) expect(rankNumber(pvpChestRank(stars!))).toBe(rank);
    for (const [level, levels, best, stars, rank] of fixture.story)
      expect(rankNumber(storyChestRank(level!, levels!, best!, stars!))).toBe(rank);
    for (const [today, granted] of fixture.cap) expect(pvpChestGranted(today!)).toBe(granted === 1);
  });

  test("the draws from a given random word", () => {
    expect(fixture.draws.some((draw) => draw[6] !== 0)).toBe(true);
    for (const [seed, rank, league, a, b, c, cobbles] of fixture.draws) {
      const drawn = drawChest(rankOf(rank!), league!, poseidon(seed!));
      expect([...drawn.plans, 0, 0, 0].slice(0, 3)).toEqual([a, b, c]);
      expect(drawn.cobbles).toBe(cobbles);
    }
  });
});
