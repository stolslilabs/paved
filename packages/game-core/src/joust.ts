import type { ScoreBoost } from "./engine/game";
import { CLOCK_DAY_S, CLOCK_WEEK_S, DEFAULT_SCHEDULES, type Schedule, endsAt, periodAt, phaseAt, startsAt, variantOf } from "./clock";
import { poseidon } from "./engine/draw";
import { PUZZLE_TILES } from "./puzzle";
import { tournamentPosition, tournamentShuffle } from "./tournament";

// The Joust (the weekly allegiance event, the design proposal of 2026-11-09): an allegiance against an allegiance over a weekend.
// Registration from Monday to Thursday by an Officer or the Leader, the draw on Friday 00:00 UTC inside bands of rating, then until
// Sunday each member plays up to three games of the day's deck (a Training game's 38 tiles, every jouster's cards the same that day,
// each in an order of their own) with one structure doubled; the sum of the ten best jousters decides, and an Elo moves. The rules
// the client and the contracts will share: the calendar, the score, the rating, the pairing and the rewards. Every figure is the
// proposal's, to be calibrated before the contracts. The client runs one joust every week (the owner's ask of 2026-11-10: a new one
// starts when one ends), in place of the proposal's two a season.

/** A joust's week: Monday 00:00 UTC to the next. */
export const JOUST_WEEK_S = CLOCK_WEEK_S;
/** The registration's length from the week's start: Monday to Thursday, four days (the default schedule's first phase). */
export const JOUST_REGISTRATION_S = DEFAULT_SCHEDULES.joust.phaseDays[0] * CLOCK_DAY_S;

/** The games a member may play in a joust; only their best counts. */
export const JOUST_GAMES = 3;
/** The jousters an allegiance's score adds: its ten best. An empty place counts zero. */
export const JOUST_TOP = 10;
/** The tiles of a joust game, the starter included: a Training game's. */
export const JOUST_TILES = PUZZLE_TILES;
/** Every allegiance's first rating. */
export const JOUST_START_RATING = 1_000;
/** The most a joust moves a rating (the Elo's K). */
export const JOUST_K = 32;
/** The width of a pairing band, in rating points. */
export const JOUST_BAND = 100;
/** The pairing bands: under 100 to 3,100 and above (the contracts store a band's count and draw per band, so the bands are bounded). */
export const JOUST_BANDS = 32;
/** The Cobbles each jouster who played claims: the winners' (a bye pays as a win) and the losers'. No XP, no chest. */
export const JOUST_WIN_COBBLES = 50;
export const JOUST_LOSS_COBBLES = 15;

/** The joust week of a time, in seconds since the epoch, on `schedule` (the client's weekly calendar by default, or the one
 * `scheduleAt` reads from the contracts' felt). Before week 0's Monday it reads week 0, as the contracts do. */
export const joustWeekOf = (seconds: number, schedule: Schedule = DEFAULT_SCHEDULES.joust): number => periodAt(schedule, seconds);
/** When a week starts (Monday 00:00 UTC): its registration opens. */
export const joustWeekStart = (week: number, schedule: Schedule = DEFAULT_SCHEDULES.joust): number => startsAt(schedule, week);
/** When a week's joust opens (Friday 00:00 UTC, the schedule's phase 1): the registration closes, the opponents are drawn, the
 * games start. */
export const joustOpensAt = (week: number, schedule: Schedule = DEFAULT_SCHEDULES.joust): number => startsAt(schedule, week) + schedule.phaseDays[0] * CLOCK_DAY_S;
/** When a week's joust ends (Sunday 24:00 UTC, the next week's start): a game counts only when it ends before. */
export const joustEndsAt = (week: number, schedule: Schedule = DEFAULT_SCHEDULES.joust): number => endsAt(schedule, week);

/** A week's phase: the registration (Monday to Thursday), then the joust (Friday to Sunday). Its result is read the week after. */
export type JoustPhase = "registration" | "live";
export const joustPhaseOf = (seconds: number, schedule: Schedule = DEFAULT_SCHEDULES.joust): JoustPhase =>
  phaseAt(schedule, seconds) === 0 ? "registration" : "live";

/** The structure a week's joust doubles: roads and cities in turn. */
export const joustBoostOf = (week: number): ScoreBoost => (variantOf(week, 2) === 0 ? "roads" : "cities");

/**
 * The band of a rating: its floor, a multiple of `JOUST_BAND` (1,184 is in the band 1,100 to 1,199), clamped to the `JOUST_BANDS`
 * bands: a rating under 0 plays in the band 0 to 99, one of 3,100 or more in the band from 3,100 (the contracts' `rules::band_of`).
 */
export const joustBandOf = (rating: number): number =>
  Math.min(JOUST_BANDS - 1, Math.max(0, Math.floor(rating / JOUST_BAND))) * JOUST_BAND;

/** The share of a joust an allegiance is expected to win against another, from their ratings (the Elo's, on 400). */
export const joustExpected = (own: number, theirs: number): number => 1 / (1 + 10 ** ((theirs - own) / 400));

/** How a joust ended for an allegiance. */
export type JoustOutcome = "win" | "loss" | "draw";

/** The points a joust moves an allegiance's rating by: `JOUST_K` times the result's distance from the expected one, rounded. */
export function joustRatingChange(own: number, theirs: number, outcome: JoustOutcome): number {
  const result = outcome === "win" ? 1 : outcome === "draw" ? 0.5 : 0;
  return Math.round(JOUST_K * (result - joustExpected(own, theirs)));
}

/** An allegiance's score: the sum of its ten best jousters' bests, then what breaks a tie: the 11th best, the jousters who played. */
export interface JoustScore {
  total: number;
  eleventh: number;
  played: number;
}

/** The score of an allegiance from each jouster's best game (one figure per jouster who finished a game). */
export function joustScore(bests: readonly number[]): JoustScore {
  const sorted = [...bests].sort((a, b) => b - a);
  return { total: sorted.slice(0, JOUST_TOP).reduce((sum, s) => sum + s, 0), eleventh: sorted[JOUST_TOP] ?? 0, played: sorted.length };
}

/**
 * How a joust ends for `own` against `theirs`: the higher total wins; a tie goes to the 11th best, then to the number of jousters
 * who played; a total of zero is a loss whatever the other side did (no empty registrations).
 */
export function joustOutcome(own: JoustScore, theirs: JoustScore): JoustOutcome {
  if (own.total === 0) return "loss";
  const order = own.total - theirs.total || own.eleventh - theirs.eleventh || own.played - theirs.played;
  return order > 0 ? "win" : order < 0 ? "loss" : "draw";
}

/**
 * Friday's draw: the registered allegiances by band (`joustBandOf`), the highest first; each band is shuffled (`random`, in [0, 1))
 * and paired two by two; the odd one out joins the band below, and the very last one gets a bye. Nobody chooses their opponent.
 */
export function joustPairs<T extends { rating: number }>(entries: readonly T[], random: () => number): { pairs: [T, T][]; bye: T | null } {
  return pairInBands(entries, (_, pool) => {
    for (let i = pool.length - 1; i > 0; i--) {
      const j = Math.floor(random() * (i + 1));
      [pool[i], pool[j]] = [pool[j]!, pool[i]!];
    }
    return pool;
  });
}

/** The seed of a band's shuffle: Poseidon of the week's word (Friday's VRF draw on chain) and the band's number (its rating / 100). */
export const joustBandSeed = (word: bigint, band: number): bigint => poseidon(word, BigInt(band / JOUST_BAND));

/**
 * Friday's draw as the contracts make it (`rules::draw_bands`): `joustPairs`, each band's allegiances in their registration order
 * (`entries`' order) dealt by the Tournament's affine shuffle (`tournamentShuffle` from `joustBandSeed`): the allegiance registered
 * `i`-th in its band takes the place `tournamentPosition(i)`. The bands, the carry and the bye are `joustPairs`'.
 */
export function joustDraw<T extends { rating: number }>(entries: readonly T[], word: bigint): { pairs: [T, T][]; bye: T | null } {
  return pairInBands(entries, (band, pool) => {
    const shuffle = tournamentShuffle(pool.length, joustBandSeed(word, band));
    const dealt: T[] = new Array(pool.length);
    pool.forEach((e, i) => (dealt[tournamentPosition(i, pool.length, shuffle)] = e));
    return dealt;
  });
}

/** The pairing of `joustPairs`, each band's order given by `order` (its band and its allegiances in their order of `entries`). */
function pairInBands<T extends { rating: number }>(entries: readonly T[], order: (band: number, pool: T[]) => T[]): { pairs: [T, T][]; bye: T | null } {
  const bands = new Map<number, T[]>();
  for (const e of entries) bands.set(joustBandOf(e.rating), [...(bands.get(joustBandOf(e.rating)) ?? []), e]);
  const pairs: [T, T][] = [];
  let carried: T | null = null;
  for (const band of [...bands.keys()].sort((a, b) => b - a)) {
    const pool = order(band, bands.get(band)!);
    // The one carried from the band above meets one of this band first.
    if (carried) pool.unshift(carried);
    carried = pool.length % 2 === 1 ? pool.pop()! : null;
    for (let i = 0; i < pool.length; i += 2) pairs.push([pool[i]!, pool[i + 1]!]);
  }
  return { pairs, bye: carried };
}
