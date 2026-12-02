// Parity of `rules/xp.ts` with the contracts (#1185): `contracts/fixtures/xp.json` holds the curve, the cap and the amounts,
// and `Setup`'s tests (`paved::tests::xp_level`) read the same file. A rule changed on one side fails the other's test.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import {
  CHALLENGE_XP,
  DEFENCE_XP,
  LEVEL_CAP,
  PVP_XP,
  STORY_XP_PER_STAR,
  XP_CAP,
  XP_STEP,
  addXp,
  levelStatus,
  pvpXp,
  xpFloor,
  xpLevelOf,
} from "../src/rules/xp";

interface XpFixture {
  version: number;
  step: number;
  cap: number;
  floors: number[];
  attack: number[];
  star: number;
  challenge: number;
  defence: number;
}

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/xp.json"), "utf8")) as XpFixture;

describe("rules/xp.ts against the contracts' fixture", () => {
  test("the curve: every level's floor, one XP under it the level before", () => {
    expect(fixture.version).toBe(1);
    expect(XP_STEP).toBe(fixture.step);
    expect(LEVEL_CAP).toBe(fixture.cap);
    expect(fixture.floors).toHaveLength(LEVEL_CAP);
    fixture.floors.forEach((floor, index) => {
      const level = index + 1;
      expect(xpFloor(level)).toBe(floor);
      expect(xpLevelOf(floor)).toBe(level);
      if (floor > 0) expect(xpLevelOf(floor - 1)).toBe(level - 1);
    });
  });

  test("the cap: the XP stops at the cap's floor, and the next level is the floor itself", () => {
    const cap = fixture.floors[fixture.floors.length - 1]!;
    expect(XP_CAP).toBe(cap);
    expect(addXp(cap - 10, 20)).toEqual({ xp: cap, gained: 10 });
    expect(addXp(cap, 20)).toEqual({ xp: cap, gained: 0 });
    expect(levelStatus(cap)).toEqual({ xp: cap, level: LEVEL_CAP, floor: cap, next: cap, capped: true });
  });

  test("the amounts", () => {
    expect([...PVP_XP]).toEqual(fixture.attack);
    fixture.attack.forEach((xp, stars) => expect(pvpXp(stars)).toBe(xp));
    expect(STORY_XP_PER_STAR).toBe(fixture.star);
    expect(CHALLENGE_XP).toBe(fixture.challenge);
    expect(DEFENCE_XP).toBe(fixture.defence);
  });
});
