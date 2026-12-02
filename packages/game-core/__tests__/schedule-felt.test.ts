// The decoder of a kind's felt (#1204, `src/schedule-felt.ts`) against the contracts' packing: `felt_cases` of
// `contracts/src/tests/schedulable.cairo` lists slots and the felt `SlotPacking::pack` gives each (`test_felt_cases` checks it on
// chain); this file decodes those felts and checks it gives the same slots.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { DEFAULT_SCHEDULES, type Schedule, periodAt, startsAt } from "../src/clock";
import { expeditionDayOf, expeditionWeekOf, expeditionWeekStart } from "../src/expedition";
import { type ScheduleSlot, scheduleAt, scheduleOfPeriod, unpackSchedule } from "../src/schedule-felt";

const CAIRO = resolve(__dirname, "../../../contracts/src/tests/schedulable.cairo");

/** `felt_case(...)`'s arguments: the current schedule, `until`, the next one's stored fields, the felt. */
const feltCases = (): { slot: ScheduleSlot; felt: string }[] => {
  const source = readFileSync(CAIRO, "utf8");
  const body = source.slice(source.indexOf("fn felt_cases"), source.indexOf("// End of felt_cases"));
  return [...body.matchAll(/\bfelt_case\(([^)]*)\)/g)].map(([, args]) => {
    const values = (args as string).split(",").map((a) => a.trim()).filter((a) => a !== "");
    expect(values).toHaveLength(20);
    const n = values.slice(0, 19).map(Number);
    const [origin, since, period, windowDays, p1, p2, p3, p4, every, phaseOfCycle, until] = n as [number, ...number[]];
    const current: Schedule = { origin, since: since!, period: period!, windowDays: windowDays!, phaseDays: [p1!, p2!, p3!, p4!], every: every!, phaseOfCycle: phaseOfCycle! };
    const [nPeriod, nWindow, n1, n2, n3, n4, nEvery, nCycle] = n.slice(11) as number[];
    const next: Schedule =
      until === 0
        ? current
        : { origin: startsAt(current, until!), since: until!, period: nPeriod!, windowDays: nWindow!, phaseDays: [n1!, n2!, n3!, n4!], every: nEvery!, phaseOfCycle: nCycle! };
    return { slot: { current, until: until!, next }, felt: values[19]! };
  });
};

describe("the schedule felt", () => {
  it("decodes the felts the contracts pack (`felt_cases`)", () => {
    const cases = feltCases();
    expect(cases).toHaveLength(4);
    for (const { slot, felt } of cases) {
      expect(unpackSchedule(felt), felt).toEqual(slot);
      expect(unpackSchedule(BigInt(felt))).toEqual(slot);
    }
  });

  it("reads an unset kind (the felt 0) as its default", () => {
    expect(unpackSchedule(0n)).toBeNull();
    expect(scheduleAt("joust", 0n, 1_800_000_000)).toBe(DEFAULT_SCHEDULES.joust);
    expect(scheduleAt("tournament", "0x0", 0)).toBe(DEFAULT_SCHEDULES.tournament);
    expect(scheduleOfPeriod("colossus", 0, 2_900)).toBe(DEFAULT_SCHEDULES.colossus);
  });

  it("refuses what is not a felt", () => {
    expect(() => unpackSchedule(-1n)).toThrow("Schedule: not a schedule felt");
    expect(() => unpackSchedule(1n << 248n)).toThrow("Schedule: not a schedule felt");
  });

  it("picks the schedule in force: the next one from its first second and its first period", () => {
    // The Expedition's weekly default, then the season calendar from week 2980 (`test_one_felt_per_kind`)
    const { slot, felt } = feltCases()[1]!;
    const switchAt = startsAt(slot.current, 2_980);
    expect(slot.next.origin).toBe(switchAt);
    expect(scheduleAt("expedition", felt, switchAt - 1)).toEqual(slot.current);
    expect(scheduleAt("expedition", felt, switchAt)).toEqual(slot.next);
    expect(scheduleOfPeriod("expedition", felt, 2_979)).toEqual(slot.current);
    expect(scheduleOfPeriod("expedition", felt, 2_980)).toEqual(slot.next);
    expect(() => scheduleAt("expedition", feltCases()[3]!.felt, 0)).toThrow("Schedule: before its felt");
  });

  it("numbers an event's weeks across a change of schedule", () => {
    const { felt } = feltCases()[1]!;
    const start = expeditionWeekStart(2_980);
    for (const t of [start - 1, start, start + 3 * 86_400 + 5]) {
      const schedule = scheduleAt("expedition", felt, t);
      expect(expeditionWeekOf(t, schedule)).toBe(expeditionWeekOf(t));
      expect(expeditionDayOf(t, schedule)).toBe(expeditionDayOf(t));
    }
    expect(expeditionWeekStart(2_981, scheduleOfPeriod("expedition", felt, 2_981))).toBe(expeditionWeekStart(2_981));
    expect(periodAt(scheduleAt("expedition", felt, start), start)).toBe(2_980);
  });
});
