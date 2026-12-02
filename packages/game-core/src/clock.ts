// The events' calendar as configuration (#1183): the same arithmetic as `SchedulableComponent` reads on chain
// (`contracts/src/schedule/clock.cairo`), checked by the parity fixture `__tests__/fixtures/clock-parity.json`.
//
// A schedule cuts time into periods of `period` seconds from `origin`, the first second of period `since`. Inside a
// period the event is open during its first `windowDays` days (0: the whole period), in the periods where
// `period % every === phaseOfCycle`. Up to four phase offsets, in days, split a period: the phase is the number of offsets
// reached; an offset of 0 is unused and ends the list. Before `origin`, a time reads as period `since`, closed. Times are
// whole seconds since the epoch. The window and the phases are whole days so that the contracts hold the schedule in force
// and the next one in one felt.

/** A day: `dayInPeriod` counts them from a period's start. */
export const CLOCK_DAY_S = 86_400;
/** A week, the period of the client's test calendar. */
export const CLOCK_WEEK_S = 7 * CLOCK_DAY_S;
/** Monday 1970-01-05 00:00 UTC: week 0 of the client's events. */
export const CLOCK_FIRST_MONDAY_S = 4 * CLOCK_DAY_S;

/** The event kinds, as the contracts number them. */
export const EVENT_KINDS = { joust: 1, tournament: 2, expedition: 3, masterpiece: 4, colossus: 5 } as const;
export type EventKind = keyof typeof EVENT_KINDS;

export interface Schedule {
  origin: number;
  since: number;
  period: number;
  /** Days open from a period's start; 0: the whole period. */
  windowDays: number;
  /** Up to four increasing offsets from a period's start, in days; 0 unused. */
  phaseDays: readonly [number, number, number, number];
  every: number;
  phaseOfCycle: number;
}

const weekly = (phaseDay: number): Schedule => ({
  origin: CLOCK_FIRST_MONDAY_S,
  since: 0,
  period: CLOCK_WEEK_S,
  windowDays: 0,
  phaseDays: [phaseDay, 0, 0, 0],
  every: 1,
  phaseOfCycle: 0,
});

/** The client's test calendar, the contracts' defaults: every event every week. The Joust plays from Friday (phase 1), the
 * Tournament from Tuesday (phase 1, its round is `dayInPeriod`); the others have no phase. */
export const DEFAULT_SCHEDULES: Readonly<Record<EventKind, Schedule>> = {
  joust: weekly(4),
  tournament: weekly(1),
  expedition: weekly(0),
  masterpiece: weekly(0),
  colossus: weekly(0),
};

/** The period of `now` and the seconds since its start (0 before `origin`). */
export const clockPosition = (s: Schedule, now: number): { period: number; offset: number } => {
  if (now < s.origin) return { period: s.since, offset: 0 };
  const elapsed = now - s.origin;
  return { period: s.since + Math.floor(elapsed / s.period), offset: elapsed % s.period };
};

export const periodAt = (s: Schedule, now: number): number => clockPosition(s, now).period;

/** Whether the event runs in `period`. */
export const runsIn = (s: Schedule, period: number): boolean => period % s.every === s.phaseOfCycle;

export const isOpen = (s: Schedule, now: number): boolean => {
  const { period, offset } = clockPosition(s, now);
  return now >= s.origin && runsIn(s, period) && (s.windowDays === 0 || offset < s.windowDays * CLOCK_DAY_S);
};

/** The phase of `now`: the number of phase offsets its period has reached, 0 to 4. */
export const phaseAt = (s: Schedule, now: number): number => {
  const day = Math.floor(clockPosition(s, now).offset / CLOCK_DAY_S);
  let phase = 0;
  for (const at of s.phaseDays) {
    if (at === 0 || day < at) break;
    phase += 1;
  }
  return phase;
};

/** The day of `now` in its period, 0 on its first day. */
export const dayInPeriod = (s: Schedule, now: number): number => Math.floor(clockPosition(s, now).offset / CLOCK_DAY_S);

/** The first second of `period` (at least `since`). */
export const startsAt = (s: Schedule, period: number): number => {
  if (period < s.since) throw new Error("Schedule: before since");
  return s.origin + (period - s.since) * s.period;
};

/** The first second after `period`: the next one's start. */
export const endsAt = (s: Schedule, period: number): number => startsAt(s, period) + s.period;

/** The content of `period` among `count` turning ones (the seasonal content's `week % 4`). */
export const variantOf = (period: number, count: number): number => {
  if (count <= 0) throw new Error("Schedule: zero count");
  return period % count;
};
