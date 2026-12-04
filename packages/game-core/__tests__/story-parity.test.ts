// Parity of Story's spoils with the contracts (#1192): `contracts/fixtures/story.json` holds, for every level of the three
// campaigns, its stars' thresholds (`story/progress.ts`) and the XP and chest of a run by the best it beats (`rules/xp.ts`'s
// `storyXp`, `rules/chests.ts`'s `storyChestRank`). `Story`'s tests (`paved::tests::story`) read the same file. A rule or a
// level changed on one side fails the other's test; the file is rewritten from game-core (`expected` below, printed in order).

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { CHEST_RANKS, storyChestRank } from "../src/rules/chests";
import { storyXp } from "../src/rules/xp";
import { CAMPAIGNS, twoStars } from "../src/story/plan";
import { levelResult } from "../src/story/progress";

interface StoryFixture {
  version: number;
  levels: number[][];
  runs: number[][];
}

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/story.json"), "utf8")) as StoryFixture;

/** The fixture as game-core computes it: each level, then its runs, best 0 to 3 and stars 1 to 3. */
function expected(): StoryFixture {
  const levels: number[][] = [];
  const runs: number[][] = [];
  for (const campaign of CAMPAIGNS) {
    for (const level of campaign.levels) {
      levels.push([campaign.id, level.id, campaign.levels.length, level.target, twoStars(level.target)]);
      for (let best = 0; best <= 3; best++) {
        for (let stars = 1; stars <= 3; stars++) {
          const rank = storyChestRank(level.id, campaign.levels.length, best, stars);
          runs.push([campaign.id, level.id, best, stars, storyXp(best, stars), rank === null ? 0 : CHEST_RANKS.indexOf(rank) + 1]);
        }
      }
    }
  }
  return { version: 1, levels, runs };
}

describe("Story's spoils against the contracts' fixture", () => {
  test("every level of the three campaigns, and every run's XP and chest, as game-core has them", () => {
    expect(fixture).toEqual(expected());
  });

  test("the thresholds are those a run is scored against", () => {
    for (const [, , , target, two] of fixture.levels) {
      expect(levelResult({ target: target!, method: "exact" }, two! - 1).stars).toBe(1);
      expect(levelResult({ target: target!, method: "exact" }, two!).stars).toBe(2);
      expect(levelResult({ target: target!, method: "exact" }, target!).stars).toBe(3);
    }
  });

  test("a chest only on a level's first 3 stars, and XP only for new stars", () => {
    for (const [, , best, stars, xp, chest] of fixture.runs) {
      expect(chest !== 0).toBe(stars === 3 && best! < 3);
      expect(xp).toBe(5 * Math.max(0, stars! - best!));
    }
  });
});
