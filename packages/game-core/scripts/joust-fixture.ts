// Generates `contracts/fixtures/joust.json` (#1196, C4): the Joust as game-core rules it (`joust.ts`), for the contracts'
// `paved::tests::joust` and game-core's `__tests__/joust-parity.test.ts`, which both read it. The contract keeps a guild's top ten as
// its games end and pairs a guild from its index when someone needs its opponent; here every list is whole and sorted at the end, so
// the two meet only on the outcome. Signed numbers are written plus `OFFSET` (a felt has no sign). Six parts:
// - `bands`: `[rating + OFFSET, band number]` (`joustBandOf / JOUST_BAND`, clamped to the 32 bands);
// - `wins`: `[difference + OFFSET, change]`, a win's rating change against an opponent rated `difference` above, every difference
//   from -1,000 to 1,000 (`joustRatingChange`; the contract's table of thresholds);
// - `elo`: `[own + OFFSET, theirs + OFFSET, outcome, change + OFFSET]`, the three outcomes at ratings of every band;
// - `scores`: `[n, (member, score) x n, total, eleventh, played]`: the games of one guild's week in the order they end (`joustScore`
//   of each member's best), against the contract's top ten kept as they end;
// - `outcomes`: `[total, eleventh, played, their total, eleventh, played, outcome]` (`joustOutcome`); and `pairings`: weeks of
//   `[s, guilds, (band) x guilds, (opponent + 1, 0 a bye) x guilds]`, the guilds in their registration order, the word Poseidon(s)
//   (`joustDraw`);
// - `weeks`: two whole weeks of seven guilds, played through the contract: per week `[s, guilds, then per guild in registration
//   order: guild, members, per member: games, (score + 1, 0 a game left unfinished) x games]`, then per guild `[opponent + 1 (0 a
//   bye), total, eleventh, played, outcome, rating after + OFFSET]`, then per member their Cobbles. The guilds' ratings carry from the
//   first week to the second, which pairs them in two bands with a carry; the first week holds a draw, the second a guild whose
//   members play nothing (a total of zero loses).
// Outcomes: 1 a win, 2 a loss, 3 a draw, 4 a bye. Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/joust-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { poseidon } from "../src/engine/draw";
import {
  JOUST_BAND,
  JOUST_LOSS_COBBLES,
  JOUST_START_RATING,
  JOUST_WIN_COBBLES,
  type JoustOutcome,
  type JoustScore,
  joustBandOf,
  joustDraw,
  joustOutcome,
  joustRatingChange,
  joustScore,
} from "../src/joust";

/** What a felt cannot hold: a signed number is written plus this. */
export const OFFSET = 100_000;

const CODES: Record<JoustOutcome | "bye", number> = { win: 1, loss: 2, draw: 3, bye: 4 };

/** A small generator in [0, 1) (mulberry32), so that the cases are the same at each run. */
function generator(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

const BAND_CASES = [-5_000, -1, 0, 99, 100, 999, 1_000, 1_184, 1_199, 3_099, 3_100, 3_199, 3_200, 25_000];

/** The pairings' weeks: a band count per band number (`[band, count]`), each guild's rating inside its band drawn. */
const PAIRING_CASES: { s: number; bands: [number, number][] }[] = [
  { s: 1, bands: [[10, 1]] },
  { s: 2, bands: [[10, 2]] },
  { s: 3, bands: [[10, 7]] },
  { s: 4, bands: [[11, 3], [10, 4], [9, 1]] },
  { s: 5, bands: [[31, 1], [20, 1], [0, 1]] },
  { s: 6, bands: [[31, 5], [15, 2], [14, 3], [2, 9], [1, 1]] },
  { s: 7, bands: [[12, 6], [11, 5], [10, 40], [9, 3], [8, 2]] },
];

function pairingWeek(s: number, bands: [number, number][]): number[] {
  const random = generator(1_000 + s);
  // Registration order: the bands' guilds interleaved, as they would register over the days
  const guilds: { id: number; band: number; rating: number }[] = [];
  const left = bands.map(([band, count]) => ({ band, count }));
  while (left.some((b) => b.count > 0)) {
    const open = left.filter((b) => b.count > 0);
    const pick = open[Math.floor(random() * open.length)]!;
    pick.count--;
    guilds.push({ id: guilds.length, band: pick.band, rating: pick.band * JOUST_BAND + Math.floor(random() * JOUST_BAND) });
  }
  const { pairs, bye } = joustDraw(guilds, poseidon(BigInt(s)));
  const opponents = new Array<number>(guilds.length).fill(-1);
  for (const [a, b] of pairs) {
    opponents[a.id] = b.id;
    opponents[b.id] = a.id;
  }
  if (bye) opponents[bye.id] = -1;
  return [s, guilds.length, ...guilds.map((g) => g.band), ...opponents.map((o) => o + 1)];
}

function scoreCase(seed: number, members: number, games: number): number[] {
  const random = generator(seed);
  const rows: number[] = [];
  const bests = new Map<number, number>();
  for (let g = 0; g < games; g++) {
    const member = 1 + Math.floor(random() * members);
    // Scores repeat on purpose: ties inside the top ten and at its edge
    const score = random() < 0.1 ? 0 : 10 * Math.floor(random() * 40);
    rows.push(member, score);
    bests.set(member, Math.max(bests.get(member) ?? 0, score));
  }
  const { total, eleventh, played } = joustScore([...bests.values()]);
  return [games, ...rows, total, eleventh, played];
}

const SCORE_CASES: [number, number, number][] = [
  [1, 1, 1],
  [2, 5, 9],
  [3, 10, 30],
  [4, 11, 33],
  [5, 12, 36],
  [6, 30, 90],
  [7, 50, 150],
  [8, 14, 42],
];

/** The guilds of `weeks`: their members (a guild with twelve, to have an 11th). */
const MEMBERS = [12, 3, 4, 4, 2, 5, 1];

/** A member's games of a week: `null` a game left unfinished. */
type Games = (number | null)[];

/** The score of member `k` of guild `g`'s game `j` in week `w`: repeating, so that bests tie. */
const scoreOf = (w: number, g: number, k: number, j: number): number => 10 * ((g * 7 + k * 3 + j * 5 + w * 11) % 23) + 100;

function gamesOf(w: number, g: number, k: number): Games {
  // The second week, guild 6 plays nothing: a total of zero
  if (w === 1 && g === 6) return [];
  // Guild 0's last member leaves their only game unfinished: entered, never counted
  if (g === 0 && k === MEMBERS[0]! - 1) return [null];
  // Guild 0's eleven others each play (its 11th best counts); the others 0 to 3 games
  const count = g === 0 ? 1 + ((k + w) % 3) : (g + k + w) % 4;
  return Array.from({ length: count }, (_, j) => scoreOf(w, g, k, j));
}

interface WeekGuild {
  guild: number;
  rating: number;
  games: Games[];
}

const best = (games: Games): number | null => {
  const done = games.filter((s): s is number => s !== null);
  return done.length ? Math.max(...done) : null;
};

const scoreOfGuild = (g: WeekGuild): JoustScore => joustScore(g.games.map(best).filter((b): b is number => b !== null));

/** Plays a week of `guilds` (in registration order) on the word Poseidon(s): its row, and each guild's rating after. */
function playWeek(s: number, guilds: WeekGuild[]): { row: number[]; after: Map<number, number> } {
  const { pairs, bye } = joustDraw(guilds, poseidon(BigInt(s)));
  const opponent = new Map<number, WeekGuild | null>();
  for (const [a, b] of pairs) {
    opponent.set(a.guild, b);
    opponent.set(b.guild, a);
  }
  if (bye) opponent.set(bye.guild, null);
  const outcomes = new Map<number, JoustOutcome | "bye">();
  const after = new Map<number, number>();
  for (const g of guilds) {
    const theirs = opponent.get(g.guild)!;
    if (theirs === null) {
      outcomes.set(g.guild, "bye");
      after.set(g.guild, g.rating);
      continue;
    }
    const outcome = joustOutcome(scoreOfGuild(g), scoreOfGuild(theirs));
    outcomes.set(g.guild, outcome);
    after.set(g.guild, g.rating + joustRatingChange(g.rating, theirs.rating, outcome));
  }
  const row: number[] = [s, guilds.length];
  for (const g of guilds) {
    row.push(g.guild, g.games.length);
    for (const games of g.games) row.push(games.length, ...games.map((x) => (x === null ? 0 : x + 1)));
  }
  for (const g of guilds) {
    const { total, eleventh, played } = scoreOfGuild(g);
    const theirs = opponent.get(g.guild);
    row.push(theirs ? theirs.guild + 1 : 0, total, eleventh, played, CODES[outcomes.get(g.guild)!], after.get(g.guild)! + OFFSET);
  }
  for (const g of guilds) {
    const outcome = outcomes.get(g.guild)!;
    for (const games of g.games) {
      const played = best(games) !== null;
      row.push(!played ? 0 : outcome === "win" || outcome === "bye" ? JOUST_WIN_COBBLES : JOUST_LOSS_COBBLES);
    }
  }
  return { row, after };
}

/** The first `s` from `from` whose pairing of `guilds` meets `wanted`. */
function wordFor(guilds: WeekGuild[], from: number, wanted: (pairs: [WeekGuild, WeekGuild][], bye: WeekGuild | null) => boolean): number {
  for (let s = from; ; s++) {
    const { pairs, bye } = joustDraw(guilds, poseidon(BigInt(s)));
    if (wanted(pairs, bye)) return s;
  }
}

function weeks(): number[] {
  // Week 1: all at 1,000, registered in guild order; guilds 2 and 3 meet, with the same games: a draw
  const first: WeekGuild[] = MEMBERS.map((m, g) => ({ guild: g, rating: JOUST_START_RATING, games: Array.from({ length: m }, (_, k) => gamesOf(0, g, k)) }));
  first[3]!.games = first[2]!.games.map((games) => [...games]);
  const s1 = wordFor(first, 1, (pairs) => pairs.some(([a, b]) => new Set([a.guild, b.guild]).size === 2 && [a.guild, b.guild].every((g) => g === 2 || g === 3)));
  const one = playWeek(s1, first);
  // Week 2: the ratings carried, registered in the reverse order; two bands with a carry
  const second: WeekGuild[] = [...MEMBERS.keys()].reverse().map((g) => ({ guild: g, rating: one.after.get(g)!, games: Array.from({ length: MEMBERS[g]! }, (_, k) => gamesOf(1, g, k)) }));
  const bands = new Set(second.map((g) => joustBandOf(g.rating)));
  if (bands.size < 2) throw new Error("the second week is in one band");
  const two = playWeek(wordFor(second, 1, () => true), second);
  return [...one.row, ...two.row];
}

/** The fixture as game-core computes it. */
export function joustFixture() {
  const elo: number[] = [];
  const random = generator(42);
  for (let i = 0; i < 60; i++) {
    const own = Math.floor(random() * 3_400) - 200;
    const theirs = own + Math.floor(random() * 1_800) - 900;
    for (const outcome of ["win", "loss", "draw"] as const) elo.push(own + OFFSET, theirs + OFFSET, CODES[outcome], joustRatingChange(own, theirs, outcome) + OFFSET);
  }
  const wins: number[] = [];
  for (let d = -1_000; d <= 1_000; d++) wins.push(d + OFFSET, joustRatingChange(JOUST_START_RATING, JOUST_START_RATING + d, "win"));
  const outcomes: number[] = [];
  const score = (total: number, eleventh: number, played: number) => ({ total, eleventh, played });
  const cases: [JoustScore, JoustScore][] = [
    [score(10, 0, 10), score(9, 0, 10)],
    [score(9, 0, 10), score(10, 0, 10)],
    [score(10, 5, 11), score(10, 4, 11)],
    [score(10, 5, 11), score(10, 5, 12)],
    [score(10, 5, 12), score(10, 5, 11)],
    [score(10, 0, 10), score(10, 0, 10)],
    [score(0, 0, 0), score(0, 0, 0)],
    [score(0, 0, 4), score(0, 0, 0)],
    [score(0, 0, 0), score(5, 0, 1)],
    [score(5, 0, 1), score(0, 0, 0)],
  ];
  for (const [own, theirs] of cases) {
    outcomes.push(own.total, own.eleventh, own.played, theirs.total, theirs.eleventh, theirs.played, CODES[joustOutcome(own, theirs)]);
  }
  return {
    version: 1,
    bands: BAND_CASES.flatMap((rating) => [rating + OFFSET, joustBandOf(rating) / JOUST_BAND]),
    elo,
    outcomes,
    pairings: PAIRING_CASES.flatMap(({ s, bands }) => pairingWeek(s, bands)),
    scores: SCORE_CASES.flatMap(([seed, members, games]) => scoreCase(seed, members, games)),
    weeks: weeks(),
    wins,
  };
}

if (import.meta.main) {
  const here = dirname(fileURLToPath(import.meta.url));
  const path = resolve(here, "../../../contracts/fixtures/joust.json");
  const fixture = joustFixture();
  // Keys in alphabetical order (the contracts' `read_json` reads them so), one array a line
  const body = Object.keys(fixture)
    .sort()
    .map((key) => `  "${key}": ${JSON.stringify((fixture as Record<string, unknown>)[key])}`)
    .join(",\n");
  writeFileSync(path, `{\n${body}\n}\n`);
  console.log(`wrote ${path}`);
}
