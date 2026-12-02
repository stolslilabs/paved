// Tile properties beyond the nine letters (#1184, `docs/architecture/tile-properties.md`): the contracts'
// test-only plan (`TEST_PLAN`, a river and a city with a shield) and their test-only rule (each shield of a
// closed city adds the city's base points) on the off-chain engine. `fixtures/tile-properties.json` is replayed
// here, and its steps are the ones snforge replays (`contracts/src/tests/properties.cairo`, `property_steps`),
// checked below by reading that file.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { EngineGame } from "../src/engine";
import { definePlan, markPoints, resetExtensions, setMarkRule } from "../src/engine/extensions";
import { CATEGORY_CITY, CATEGORY_RIVER, edgeCategory, markOf, planRow } from "../src/engine/geometry";
import { CITY_BASE_POINTS } from "../src/engine/game";
import { PLAN_ROWS, TEST_PLAN, TEST_PLAN_ROW } from "../src/engine/tables";
import { OrientationType } from "../src/types/orientation";

const ORIENTATIONS = [OrientationType.None, OrientationType.North, OrientationType.East, OrientationType.South, OrientationType.West];

interface Step {
  action: "build" | "write";
  id?: number;
  code: number;
  orientation: number;
  x: number;
  y: number;
  refusal?: string;
  points?: number;
  score?: number;
}

const FIXTURE = resolve(__dirname, "fixtures/tile-properties.json");
const CAIRO = resolve(__dirname, "../../../contracts/src/tests/properties.cairo");
const steps = (JSON.parse(readFileSync(FIXTURE, "utf8")) as { steps: Step[] }).steps;

/** The contracts' test-only rule (`assessment::structure_points` under `cfg(test)`). */
const shieldRule = (category: number, _size: number, marks: number): number =>
  category === CATEGORY_CITY ? marks * CITY_BASE_POINTS : 0;

describe("tile properties", () => {
  afterEach(() => resetExtensions());

  it("are zero on the 19 shipped plans", () => {
    for (const row of PLAN_ROWS.slice(1)) {
      expect(row?.tileMark).toBe(0);
      for (const area of row?.areas ?? []) {
        if (!area) continue;
        expect(area.mark).toBe(0);
        expect(area.category).not.toBe(CATEGORY_RIVER);
      }
    }
  });

  it("know no plan past the shipped ones and score no mark unless a test defines them", () => {
    expect(() => planRow(TEST_PLAN)).toThrow("Engine: unknown plan 20");
    expect(markPoints(CATEGORY_CITY, 3, 2)).toBe(0);
    definePlan(TEST_PLAN, TEST_PLAN_ROW);
    setMarkRule(shieldRule);
    expect(planRow(TEST_PLAN).name).toBe("VFFFVFCFV");
    expect(markPoints(CATEGORY_CITY, 3, 2)).toBe(400);
    resetExtensions();
    expect(() => planRow(TEST_PLAN)).toThrow("Engine: unknown plan 20");
  });

  it("give the test plan a river on its sides and a shield on its city", () => {
    definePlan(TEST_PLAN, TEST_PLAN_ROW);
    // Facing north: forest north, river east and west, city south
    expect([2, 4, 6, 8].map((direction) => edgeCategory(TEST_PLAN, 1, direction))).toEqual([1, CATEGORY_RIVER, 3, CATEGORY_RIVER]);
    expect([1, 2, 3, 4].map((area) => markOf(TEST_PLAN, area))).toEqual([0, 0, 0, 1]);
  });
});

describe("tile properties parity", () => {
  beforeEach(() => {
    definePlan(TEST_PLAN, TEST_PLAN_ROW);
    setMarkRule(shieldRule);
  });
  afterEach(() => resetExtensions());

  it("replays the fixture on the engine", () => {
    const game = EngineGame.start({ deck: "simple", seed: 0x1234n });
    for (const step of steps) {
      const placement = { orientation: ORIENTATIONS[step.orientation] as OrientationType, x: step.x, y: step.y };
      if (step.action === "write") {
        game.write({ id: step.id as number, plan: step.code, ...placement });
        continue;
      }
      game.force(step.code);
      if (step.refusal) {
        expect(game.refusal(placement)).toBe(step.refusal);
        expect(() => game.build(placement)).toThrow(step.refusal);
        continue;
      }
      const move = game.build(placement);
      expect([move.points, move.score]).toEqual([step.points, step.score]);
    }
  });

  it("scores the shield through the structure's marks in the city's one Scored event", () => {
    const game = EngineGame.start({ deck: "simple", seed: 0x1234n });
    game.force(TEST_PLAN);
    const first = game.build({ orientation: OrientationType.North, x: 0, y: 1 });
    expect(first.scored.map(({ category, size, points }) => ({ category, size, points }))).toEqual([
      { category: "City", size: 2, points: 419 + 200 },
    ]);
  });

  it("is the list snforge replays (`property_steps` of contracts/src/tests/properties.cairo)", () => {
    const source = readFileSync(CAIRO, "utf8");
    const body = source.slice(source.indexOf("fn property_steps"), source.indexOf("// End of property_steps"));
    const calls = [...body.matchAll(/\b(write|build|refused)\(([^)]*)\)/g)].map(([, name, args]) => {
      const values = (args as string).split(",").map((a) => a.trim());
      const n = (i: number) => Number(values[i]);
      switch (name) {
        case "write":
          return { action: "write", id: n(0), code: n(1), orientation: n(2), x: n(3), y: n(4) };
        case "build":
          return { action: "build", code: n(0), orientation: n(1), x: n(2), y: n(3), points: n(4), score: n(5) };
        default:
          return { action: "build", code: n(0), orientation: n(1), x: n(2), y: n(3), refusal: (values[4] as string).replace(/^'|'$/g, "") };
      }
    });
    expect(calls).toEqual(steps);
  });
});
