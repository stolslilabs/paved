// Generates `contracts/fixtures/tournament.json` (#1194, C2): the Tournament as game-core rules it (`tournament.ts`), for the
// contracts' `paved::tests::tournament` and game-core's `__tests__/tournament-parity.test.ts`, which both read it. The contract never
// stores a bracket: it seats a player from their index when they play and resolves one match at a time; here every bracket is
// materialised and played round by round (`tournamentNextRound`), so the two meet only on the outcome. Three parts:
// - `groups`: `[counts x 9, into x 9]` cases of `tournamentGroups`;
// - `shuffles`: `[players, s, a, c]`, the shuffle of a group of `players` from the seed `Poseidon(s)` (`tournamentShuffle`);
// - `weeks`: whole weeks, each `[s, players, counts x 9]` (the week's word `Poseidon(s)`, the players registered in each group, Wood
//   first), then for each player in the order of the groups and of their registration: `[group, index, into, bracket, seat, (score + 1
//   or 0 when not played, second of the round's day or 0 when unfinished) x 6 rounds, reached, champion, cobbles]`. A player plays a
//   round's game when they are in the round, the seat opposite is not a bye, and the week's pattern has them play (`playsOf`); some
//   games are left unfinished at the round's end (`unfinishedOf`: they count 0, `tournamentGameOf`); the score and the second repeat
//   often, so ties of score and of time are decided (the earlier game, then the lower side).
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/tournament-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { poseidon } from "../src/engine/draw";
import {
  TOURNAMENT_BYE,
  TOURNAMENT_ROUNDS,
  TOURNAMENT_SEATS,
  type TournamentGame,
  tournamentBracketCount,
  tournamentCobbles,
  tournamentDraw,
  tournamentGameOf,
  tournamentGroupSeed,
  tournamentGroups,
  tournamentMergedIndex,
  tournamentNextRound,
  tournamentShuffle,
} from "../src/tournament";

/** The count vectors of `groups`: no carry, a carry into a group, a carry down to Wood, every group carried through empty ones. */
const GROUP_CASES: number[][] = [
  [40, 20, 16, 30, 142, 0, 0, 0, 0],
  [40, 20, 16, 30, 142, 20, 9, 5, 0],
  [3, 2, 0, 0, 0, 0, 0, 0, 0],
  [0, 0, 0, 0, 17, 0, 0, 0, 1],
  [3, 70, 10, 2, 0, 0, 0, 0, 0],
  [15, 15, 15, 15, 15, 15, 15, 15, 15],
  [0, 0, 0, 0, 0, 0, 0, 0, 0],
];

/** The groups of `shuffles`: small, one bracket, two, three, and counts with many small prime factors (30,030; 223,092,870). */
const SHUFFLE_CASES: [number, number][] = [
  [1, 1],
  [2, 2],
  [3, 3],
  [17, 4],
  [64, 5],
  [65, 6],
  [150, 7],
  [30_030, 8],
  [223_092_870, 9],
];

/** The weeks: a carry into a group of two brackets beside a small Wood; a carry through empty groups; two players, a final only. */
const WEEK_CASES: { s: number; counts: number[] }[] = [
  { s: 11, counts: [3, 70, 10, 2, 0, 0, 0, 0, 0] },
  { s: 12, counts: [0, 0, 0, 0, 17, 0, 0, 0, 1] },
  { s: 13, counts: [0, 0, 0, 0, 0, 0, 0, 0, 2] },
];

/** Whether the week's `p`-th player plays round `round`'s game when they have one: about one in eleven does not. */
export const playsOf = (p: number, round: number): boolean => (p * 7 + round * 3) % 11 !== 0;
/** Whether that game is left unfinished at the round's end: about one in thirteen. */
export const unfinishedOf = (p: number, round: number): boolean => (p * 5 + round * 7) % 13 === 0;
/** The score of that game: few values, so that scores tie. */
export const scoreOf = (p: number, round: number): number => ((p * 37 + round * 101) % 23) * 10;
/** The second of the round's day it ended: few values, so that times tie too. */
export const offsetOf = (p: number): number => ((p * 13) % 7) * 60 + 100;

/** A week played: per player, `[group, index, into, bracket, seat, (score + 1, offset) x 6, reached, champion, cobbles]`. */
export function playWeek(s: number, counts: readonly number[]): number[][] {
  const word = poseidon(s);
  const into = tournamentGroups(counts);
  const players: { group: number; index: number }[] = [];
  counts.forEach((count, group) => {
    for (let index = 0; index < count; index++) players.push({ group, index });
  });
  const rows: number[][] = players.map(({ group, index }) => [group, index, into[group]!]);
  const games: (TournamentGame | null)[][] = players.map(() => new Array<TournamentGame | null>(TOURNAMENT_ROUNDS + 1).fill(null));
  const unfinished: boolean[][] = players.map(() => new Array<boolean>(TOURNAMENT_ROUNDS + 1).fill(false));
  for (const block of new Set(into)) {
    // The block's players in their merged order
    const members = players.map((_, p) => p).filter((p) => into[players[p]!.group] === block);
    members.sort((x, y) => {
      const a = players[x]!;
      const b = players[y]!;
      return tournamentMergedIndex(counts, into, a.group, a.index) - tournamentMergedIndex(counts, into, b.group, b.index);
    });
    if (members.length === 0) continue;
    const draw = tournamentDraw(members.length, tournamentGroupSeed(word, block));
    for (let bracket = 0; bracket < tournamentBracketCount(members.length); bracket++) {
      let seats = new Array<number>(TOURNAMENT_SEATS).fill(TOURNAMENT_BYE);
      members.forEach((p, i) => {
        if (draw[i]!.bracket !== bracket) return;
        seats[draw[i]!.seat] = p;
        rows[p]!.push(bracket, draw[i]!.seat);
      });
      const rounds = [seats];
      for (let round = 1; round <= TOURNAMENT_ROUNDS; round++) {
        seats.forEach((p, seat) => {
          if (p < 0 || seats[seat ^ 1] === TOURNAMENT_BYE || !playsOf(p, round)) return;
          const over = !unfinishedOf(p, round);
          unfinished[p]![round] = !over;
          const at = round * 86_400 + offsetOf(p);
          games[p]![round] = tournamentGameOf({ score: scoreOf(p, round), at, end: over ? at : null }, (round + 1) * 86_400);
        });
        seats = tournamentNextRound(seats, (p) => games[p]![round] ?? null);
        rounds.push(seats);
      }
      members.forEach((p) => {
        if (draw[members.indexOf(p)]!.bracket !== bracket) return;
        let reached = 0;
        for (let round = 1; round <= TOURNAMENT_ROUNDS; round++) if (rounds[round - 1]!.includes(p)) reached = round;
        const champion = rounds[TOURNAMENT_ROUNDS]![0] === p;
        const played = games[p]!.some((g) => g !== null);
        for (let round = 1; round <= TOURNAMENT_ROUNDS; round++) {
          const game = games[p]![round];
          rows[p]!.push(game ? scoreOf(p, round) + 1 : 0, game && !unfinished[p]![round] ? offsetOf(p) : 0);
        }
        rows[p]!.push(reached, champion ? 1 : 0, tournamentCobbles(reached, champion, played));
      });
    }
  }
  return rows;
}

/** The fixture as game-core computes it. */
export function tournamentFixture() {
  return {
    version: 1,
    groups: GROUP_CASES.flatMap((counts) => [...counts, ...tournamentGroups(counts)]),
    shuffles: SHUFFLE_CASES.flatMap(([players, s]) => {
      const { a, c } = tournamentShuffle(players, poseidon(s));
      return [players, s, a, c];
    }),
    weeks: WEEK_CASES.flatMap(({ s, counts }) => {
      const rows = playWeek(s, counts);
      return [s, rows.length, ...counts, ...rows.flat()];
    }),
  };
}

if (import.meta.main) {
  const here = dirname(fileURLToPath(import.meta.url));
  const path = resolve(here, "../../../contracts/fixtures/tournament.json");
  const fixture = tournamentFixture();
  // Keys in alphabetical order (the contracts' `read_json` reads them so), one array a line
  const body = Object.keys(fixture)
    .sort()
    .map((key) => `  "${key}": ${JSON.stringify((fixture as Record<string, unknown>)[key])}`)
    .join(",\n");
  writeFileSync(path, `{\n${body}\n}\n`);
  console.log(`wrote ${path}`);
}
