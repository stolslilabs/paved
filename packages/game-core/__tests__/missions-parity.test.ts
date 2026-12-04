// Parity of `rules/quests.ts` (the milestones, the week's bonus) and `rules/tutorial.ts` (the steps, the opening rule) with
// the contracts (#1191): `contracts/fixtures/missions.json` holds the milestones and the tutorial's steps, and the refusal of
// a list of claims. `Missions`' tests (`paved::tests::milestones`) read the same file. A rule changed on one side fails the
// other's test. A refusal is a code: 0 none, 1 no such milestone or step, 2 claimed, 3 locked, 4 not reached or not done.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { DAILY_MILESTONES, QUEST_BONUS_COBBLES, WEEKLY_MILESTONES, dailyMilestoneRefusal, weeklyMilestoneRefusal } from "../src/rules/quests";
import { TUTORIAL_STEPS, emptyTutorialCounts, tutorialStepRefusal } from "../src/rules/tutorial";

interface MissionsFixture {
  version: number;
  bonus_weekly: number;
  /** `[kind, step, done, cobbles]` per milestone; kind 1 the day, 2 the week. */
  milestones: number[];
  /** `[kind, step, done, claimed, refusal]` per case. */
  milestone_cases: number[];
  /** `[id, target, cobbles]` per step. */
  tutorial_steps: number[];
  /** `[step, reached, claimed, refusal]` per case; `reached` bit `i`: step `i + 1` completed. */
  tutorial_cases: number[];
}

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/missions.json"), "utf8")) as MissionsFixture;

const CODES: Record<string, number> = { "no-milestone": 1, "no-step": 1, "milestone-claimed": 2, claimed: 2, locked: 3, "not-reached": 4, "not-done": 4 };
const code = (refusal: string | null): number => (refusal === null ? 0 : CODES[refusal]!);
const rows = (values: number[], width: number): number[][] => Array.from({ length: values.length / width }, (_, i) => values.slice(i * width, i * width + width));

describe("rules/quests.ts and rules/tutorial.ts against the contracts' fixture", () => {
  test("the milestones and the week's bonus", () => {
    expect(fixture.version).toBe(1);
    expect(fixture.bonus_weekly).toBe(QUEST_BONUS_COBBLES.weekly);
    const expected = [
      ...DAILY_MILESTONES.map((m, step) => [1, step, m.done, m.cobbles]),
      ...WEEKLY_MILESTONES.map((m, step) => [2, step, m.done, m.cobbles]),
    ];
    expect(rows(fixture.milestones, 4)).toEqual(expected);
  });

  test("the refusal of each milestone claim", () => {
    const cases = rows(fixture.milestone_cases, 5);
    expect(cases.length).toBeGreaterThan(100);
    for (const [kind, step, done, claimed, refusal] of cases) {
      const got = kind === 1 ? dailyMilestoneRefusal(step!, done!, claimed!) : weeklyMilestoneRefusal(step!, done!, claimed!);
      expect(code(got), `kind ${kind} step ${step} done ${done} claimed ${claimed}`).toBe(refusal);
    }
  });

  test("the tutorial's steps", () => {
    expect(rows(fixture.tutorial_steps, 3)).toEqual(TUTORIAL_STEPS.map((s) => [s.id, s.target, s.cobbles]));
  });

  test("the refusal of each tutorial claim", () => {
    const cases = rows(fixture.tutorial_cases, 4);
    expect(cases.length).toBeGreaterThan(100);
    for (const [step, reached, claimed, refusal] of cases) {
      const counts = emptyTutorialCounts();
      TUTORIAL_STEPS.forEach((s, i) => {
        counts[s.task] = (reached! >> i) & 1 ? s.target : s.task === "level" ? s.target - 1 : 0;
      });
      expect(code(tutorialStepRefusal(step!, counts, claimed!)), `step ${step} reached ${reached} claimed ${claimed}`).toBe(refusal);
    }
  });
});
