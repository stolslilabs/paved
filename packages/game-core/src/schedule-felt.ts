// The one felt an event contract holds per event kind (#1204), decoded: the contracts' `schedule(kind)`
// (`contracts/src/schedule/packing.cairo`), so that the client reads the owner's calendar instead of the default. The felt holds
// the schedule in force and the next one from period `until` (0: none); the next one starts at a boundary of the one in force, so
// its `origin` and its `since` are not stored. The felt 0 is an unset kind: the kind's default.
//
// Low 128 bits: `origin` [0, 40), `since` [40, 64), `until` [64, 88), the current `period` [88, 112), `window_days` [112, 120),
// `every` [120, 128). High: the current phases (days, 8 bits each, the first lowest) [0, 32), `phase_of_cycle` [32, 40); the next
// `period` [40, 64), `window_days` [64, 72), phases [72, 104), `every` [104, 112), `phase_of_cycle` [112, 120). 248 bits.
// `__tests__/schedule-felt.test.ts` decodes the felts `felt_cases` of `contracts/src/tests/schedulable.cairo` packs.

import { DEFAULT_SCHEDULES, type EventKind, type Schedule, startsAt } from "./clock";

/** A kind's felt, decoded: the schedule in force, and the next one from period `until` (0: none, `next` is then `current`). */
export interface ScheduleSlot {
  current: Schedule;
  until: number;
  next: Schedule;
}

/** The value of a felt as the contracts' views give it: a bigint, a decimal or hexadecimal string, or a safe number. */
export type ScheduleFelt = bigint | string | number;

/** The felt's bits from `at`, `width` of them. */
const bits = (word: bigint, at: number, width: number): number => Number((word >> BigInt(at)) & ((1n << BigInt(width)) - 1n));

const phasesAt = (word: bigint, at: number): Schedule["phaseDays"] => [
  bits(word, at, 8),
  bits(word, at + 8, 8),
  bits(word, at + 16, 8),
  bits(word, at + 24, 8),
];

/** A felt, unpacked as `SlotPacking::unpack` does; null for 0, an unset kind. */
export const unpackSchedule = (felt: ScheduleFelt): ScheduleSlot | null => {
  const word = BigInt(felt);
  if (word < 0n || word >> 248n !== 0n) throw new Error("Schedule: not a schedule felt");
  if (word === 0n) return null;
  const current: Schedule = {
    origin: bits(word, 0, 40),
    since: bits(word, 40, 24),
    period: bits(word, 88, 24),
    windowDays: bits(word, 112, 8),
    phaseDays: phasesAt(word, 128),
    every: bits(word, 120, 8),
    phaseOfCycle: bits(word, 160, 8),
  };
  const until = bits(word, 64, 24);
  if (until === 0) return { current, until, next: current };
  const next: Schedule = {
    origin: startsAt(current, until),
    since: until,
    period: bits(word, 168, 24),
    windowDays: bits(word, 192, 8),
    phaseDays: phasesAt(word, 200),
    every: bits(word, 232, 8),
    phaseOfCycle: bits(word, 240, 8),
  };
  return { current, until, next };
};

/** The schedule of `kind` that applies at `now`, from its felt (`SchedulableComponent`'s `at`): the kind's default while unset,
 * else the next schedule from its first second. Before the schedule in force, an earlier one no longer in the felt: the contracts
 * refuse it, and so does this. */
export const scheduleAt = (kind: EventKind, felt: ScheduleFelt, now: number): Schedule => {
  const slot = unpackSchedule(felt);
  if (slot === null) return DEFAULT_SCHEDULES[kind];
  if (now < slot.current.origin) throw new Error("Schedule: before its felt");
  return slot.until !== 0 && now >= slot.next.origin ? slot.next : slot.current;
};

/** The schedule of `kind` that numbers period `index`, from its felt (`SchedulableComponent`'s `of_period`). */
export const scheduleOfPeriod = (kind: EventKind, felt: ScheduleFelt, index: number): Schedule => {
  const slot = unpackSchedule(felt);
  if (slot === null) return DEFAULT_SCHEDULES[kind];
  return slot.until !== 0 && index >= slot.until ? slot.next : slot.current;
};
