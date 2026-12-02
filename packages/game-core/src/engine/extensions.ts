// Tile properties beyond the nine letters (#1184, `docs/architecture/tile-properties.md`): the door
// the contracts keep open under `cfg(test)`, kept open here for the tests. Nothing ships through it:
// with no plan defined and no rule set, the engine plays the 19 plans of `tables.ts` and gives a
// structure's marks no point, as the contracts' shipped build does.
//
// A test defines a plan that no deck holds (`TEST_PLAN_ROW` of `tables.ts`, the contracts' test-only
// plan) and the rule that scores its marks (the contracts' test-only rule), then resets both.

import type { PlanRow } from "./tables";

/** The points of the marks of a closed road or city: `(category, size, marks)` as the contracts read them. */
export type MarkRule = (category: number, size: number, marks: number) => number;

const plans = new Map<number, PlanRow>();
let rule: MarkRule | null = null;

/** Defines a plan past the shipped ones, by its code. */
export function definePlan(code: number, row: PlanRow): void {
  plans.set(code, row);
}

/** Sets the rule that scores the marks (none by default: marks give no point). */
export function setMarkRule(next: MarkRule | null): void {
  rule = next;
}

/** Removes every defined plan and the mark rule. */
export function resetExtensions(): void {
  plans.clear();
  rule = null;
}

/** A plan defined by a test, or `undefined`. */
export function definedPlan(code: number): PlanRow | undefined {
  return plans.get(code);
}

/** The points of a structure's marks under the rule set (0 with no rule, or no mark). */
export function markPoints(category: number, size: number, marks: number): number {
  return rule === null || marks === 0 ? 0 : rule(category, size, marks);
}
