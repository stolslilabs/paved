// Parity of the guild rules with the contracts (#1195, `social.md` section 7): `contracts/fixtures/guild.json` holds cases of
// `social/guild.ts`'s refusals and names (`scripts/guild-fixture.ts`), with the reason each answers and the contract's error of
// each. `Guild`'s tests (`paved::tests::guild`) replay the same file against the contract's rules (`paved::guild::rules`). A rule
// changed on one side fails the other's test; the file is rewritten with the script.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { CASE_WIDTH, FN, GUILD_REASONS, guildFixture } from "../scripts/guild-fixture";
import { GUILD_CREATE_COOLDOWN_S, GUILD_CREATE_MIN_LEVEL, GUILD_RANK, createGuildRefusal } from "../src/social/guild";

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/guild.json"), "utf8")) as ReturnType<typeof guildFixture>;

describe("the guild rules against the contracts' fixture", () => {
  test("the cases, the names and the reasons are game-core's", () => {
    expect(fixture).toEqual(guildFixture());
  });

  test("every function and every rank's refusal is covered", () => {
    const rows = Array.from({ length: fixture.cases.length / CASE_WIDTH }, (_, i) => fixture.cases.slice(i * CASE_WIDTH, (i + 1) * CASE_WIDTH));
    for (const fn of Object.values(FN)) expect(rows.some((r) => r[0] === fn)).toBe(true);
    const rank = GUILD_REASONS.findIndex(([r]) => r === "rank") + 1;
    // Each right refused below its rank, allowed from it
    for (const fn of [FN.acceptRequest, FN.invite, FN.editSettings]) {
      expect(rows.some((r) => r[0] === fn && r[CASE_WIDTH - 1] === rank)).toBe(true);
      expect(rows.some((r) => r[0] === fn && r[CASE_WIDTH - 1] === 0)).toBe(true);
    }
    for (const fn of [FN.kick, FN.promote, FN.demote, FN.makeLeader]) expect(rows.some((r) => r[0] === fn && r[CASE_WIDTH - 1] === rank)).toBe(true);
  });

  test("every error fits a Cairo short string", () => {
    for (const e of fixture.errors) expect(e.length).toBeLessThanOrEqual(31);
    expect(new Set(fixture.errors).size).toBe(fixture.errors.length);
  });
});

describe("creating a guild: the level and the delay (social.md, open points 4 and 8)", () => {
  const draft = { name: "Iron Quay", emblem: { icon: 0, primary: 0, secondary: 0 }, description: "", joinType: "open" as const, requirements: { level: 0, crowns: 0 } };
  test("from level 2, once a day, when the contract's limits are given", () => {
    const at = (level: number, lastCreatedAt: number | null, now: number) => ({ level, lastCreatedAt, now });
    expect(createGuildRefusal({ guild: null }, draft, undefined, at(GUILD_CREATE_MIN_LEVEL - 1, null, 0))).toBe("level-low");
    expect(createGuildRefusal({ guild: null }, draft, undefined, at(GUILD_CREATE_MIN_LEVEL, null, 0))).toBeNull();
    expect(createGuildRefusal({ guild: null }, draft, undefined, at(5, 100, 100 + GUILD_CREATE_COOLDOWN_S - 1))).toBe("create-too-soon");
    expect(createGuildRefusal({ guild: null }, draft, undefined, at(5, 100, 100 + GUILD_CREATE_COOLDOWN_S))).toBeNull();
    // Left out, as the mock calls it: neither is checked
    expect(createGuildRefusal({ guild: null }, draft)).toBeNull();
    expect(GUILD_RANK.leader).toBe(4);
  });
});
