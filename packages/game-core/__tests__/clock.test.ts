// The shared clock (#1183, `src/clock.ts`) against `SchedulableComponent` and the client's five events.
// `fixtures/clock-parity.json` holds the period, phase, day, opening and `period % 4` of chosen seconds on the client's
// calendar (each event's default) and on a season calendar (an event every 13 weeks, in week 3 of 13). This file checks
// the clock gives them; `test_clock_parity` (`contracts/src/tests/schedulable.cairo`, `parity_cases`) checks the
// contracts give them, and the last tests below check that both read the same list.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import {
  CLOCK_DAY_S,
  CLOCK_FIRST_MONDAY_S,
  CLOCK_WEEK_S,
  DEFAULT_SCHEDULES,
  EVENT_KINDS,
  type EventKind,
  type Schedule,
  dayInPeriod,
  endsAt,
  isOpen,
  periodAt,
  phaseAt,
  startsAt,
  variantOf,
} from "../src/clock";
import { colossusDayOf, colossusSeasonOf, colossusWeekOf, colossusWeekStart } from "../src/colossus";
import { expeditionDayOf, expeditionSeasonOf, expeditionWeekOf, expeditionWeekStart } from "../src/expedition";
import { joustEndsAt, joustPhaseOf, joustWeekOf, joustWeekStart } from "../src/joust";
import { masterpieceDayOf, masterpieceSeasonOf, masterpieceWeekOf } from "../src/masterpiece";
import { tournamentPhaseOf, tournamentRoundOf, tournamentWeekOf, tournamentWeekStart } from "../src/tournament";

interface Case {
  calendar: EventKind | "season";
  now: number;
  period: number;
  phase: number;
  day: number;
  open: boolean;
  variant: number;
}

const FIXTURE = resolve(__dirname, "fixtures/clock-parity.json");
const CAIRO = resolve(__dirname, "../../../contracts/src/tests/schedulable.cairo");
const fixture = JSON.parse(readFileSync(FIXTURE, "utf8")) as { season: Schedule; cases: Case[] };
const scheduleOf = (calendar: Case["calendar"]): Schedule => (calendar === "season" ? fixture.season : DEFAULT_SCHEDULES[calendar]);
const CALENDAR_IDS: Record<Case["calendar"], number> = { ...EVENT_KINDS, season: 6 };

// Every 7 h 13 min over three years from week 0, and each week's boundaries: the client's events count from week 0.
const sweep = (): number[] => {
  const times: number[] = [];
  for (let t = CLOCK_FIRST_MONDAY_S; t < CLOCK_FIRST_MONDAY_S + 156 * CLOCK_WEEK_S; t += 26_000) times.push(t);
  for (let week = 2_900; week < 2_910; week += 1) {
    const start = CLOCK_FIRST_MONDAY_S + week * CLOCK_WEEK_S;
    for (let day = 0; day <= 7; day += 1) times.push(start + day * CLOCK_DAY_S - 1, start + day * CLOCK_DAY_S);
  }
  return times;
};

describe("clock parity", () => {
  it("gives the fixture's period, phase, day and opening", () => {
    for (const c of fixture.cases) {
      const s = scheduleOf(c.calendar);
      const got = { period: periodAt(s, c.now), phase: phaseAt(s, c.now), day: dayInPeriod(s, c.now), open: isOpen(s, c.now) };
      expect({ ...got, variant: variantOf(got.period, 4) }, `${c.calendar} at ${c.now}`).toEqual({
        period: c.period,
        phase: c.phase,
        day: c.day,
        open: c.open,
        variant: c.variant,
      });
    }
  });

  it("is the list snforge replays (`parity_cases` of contracts/src/tests/schedulable.cairo)", () => {
    const source = readFileSync(CAIRO, "utf8");
    const body = source.slice(source.indexOf("fn parity_cases"), source.indexOf("// End of parity_cases"));
    const calls = [...body.matchAll(/\bcase\(([^)]*)\)/g)].map(([, args]) => (args as string).split(",").map((a) => a.trim()));
    expect(calls).toEqual(
      fixture.cases.map((c) => [CALENDAR_IDS[c.calendar], c.now, c.period, c.phase, c.day, c.open, c.variant].map(String)),
    );
  });

  it("has the season calendar of `season_calendar` (contracts/src/tests/schedulable.cairo)", () => {
    const source = readFileSync(CAIRO, "utf8");
    const body = source.slice(source.indexOf("fn season_calendar"), source.indexOf("// End of season_calendar"));
    const field = (name: string) => Number(new RegExp(`\\b${name}: (\\d+)`).exec(body)?.[1]);
    const s = fixture.season;
    expect([s.origin, s.since, s.period, s.windowDays, ...s.phaseDays, s.every, s.phaseOfCycle]).toEqual(
      ["origin", "since", "period", "window_days", "phase_day_1", "phase_day_2", "phase_day_3", "phase_day_4", "every", "phase_of_cycle"].map(
        field,
      ),
    );
  });

  it("opens the season calendar in week 3 of every 13 only", () => {
    const open = new Set<number>();
    for (let week = 0; week < 52; week += 1) if (isOpen(fixture.season, startsAt(fixture.season, week))) open.add(week);
    expect([...open]).toEqual([2, 15, 28, 41]);
  });
});

describe("the client's calendar as defaults", () => {
  it("numbers the weeks and their days as the five events do", () => {
    for (const t of sweep()) {
      expect(periodAt(DEFAULT_SCHEDULES.joust, t)).toBe(joustWeekOf(t));
      expect(periodAt(DEFAULT_SCHEDULES.tournament, t)).toBe(tournamentWeekOf(t));
      expect(periodAt(DEFAULT_SCHEDULES.expedition, t)).toBe(expeditionWeekOf(t));
      expect(periodAt(DEFAULT_SCHEDULES.masterpiece, t)).toBe(masterpieceWeekOf(t));
      expect(periodAt(DEFAULT_SCHEDULES.colossus, t)).toBe(colossusWeekOf(t));
      expect(dayInPeriod(DEFAULT_SCHEDULES.tournament, t)).toBe(tournamentRoundOf(t));
      expect(dayInPeriod(DEFAULT_SCHEDULES.expedition, t)).toBe(expeditionDayOf(t));
      expect(dayInPeriod(DEFAULT_SCHEDULES.masterpiece, t)).toBe(masterpieceDayOf(t));
      expect(dayInPeriod(DEFAULT_SCHEDULES.colossus, t)).toBe(colossusDayOf(t));
      for (const kind of Object.keys(DEFAULT_SCHEDULES) as EventKind[]) expect(isOpen(DEFAULT_SCHEDULES[kind], t)).toBe(true);
    }
  });

  it("gives the Joust's and the Tournament's phases", () => {
    for (const t of sweep()) {
      expect(phaseAt(DEFAULT_SCHEDULES.joust, t)).toBe(joustPhaseOf(t) === "registration" ? 0 : 1);
      expect(phaseAt(DEFAULT_SCHEDULES.tournament, t)).toBe(tournamentPhaseOf(t) === "registration" ? 0 : 1);
    }
  });

  it("starts and ends the weeks as the events do", () => {
    for (let week = 0; week < 3_000; week += 97) {
      expect(startsAt(DEFAULT_SCHEDULES.joust, week)).toBe(joustWeekStart(week));
      expect(endsAt(DEFAULT_SCHEDULES.joust, week)).toBe(joustEndsAt(week));
      expect(startsAt(DEFAULT_SCHEDULES.tournament, week)).toBe(tournamentWeekStart(week));
      expect(startsAt(DEFAULT_SCHEDULES.expedition, week)).toBe(expeditionWeekStart(week));
      expect(startsAt(DEFAULT_SCHEDULES.colossus, week)).toBe(colossusWeekStart(week));
    }
  });

  it("reads a time before week 0 as the contracts do: week 0, its first day, the registration (#1204)", () => {
    for (const t of [0, 1, CLOCK_FIRST_MONDAY_S - 1]) {
      expect([joustWeekOf(t), tournamentWeekOf(t), expeditionWeekOf(t), masterpieceWeekOf(t), colossusWeekOf(t)]).toEqual([0, 0, 0, 0, 0]);
      expect([tournamentRoundOf(t), expeditionDayOf(t), masterpieceDayOf(t), colossusDayOf(t)]).toEqual([0, 0, 0, 0]);
      expect([joustPhaseOf(t), tournamentPhaseOf(t)]).toEqual(["registration", "registration"]);
    }
  });

  it("turns the seasonal content by `period % 4`", () => {
    for (let week = 0; week < 400; week += 1) {
      expect(expeditionSeasonOf(variantOf(week, 4))).toBe(expeditionSeasonOf(week));
      expect(masterpieceSeasonOf(variantOf(week, 4))).toBe(masterpieceSeasonOf(week));
      expect(colossusSeasonOf(variantOf(week, 4))).toBe(colossusSeasonOf(week));
    }
  });
});
