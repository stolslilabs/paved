// Generates `contracts/fixtures/colossus.json` (#1199, C7): a Colossus week as game-core rules it (`colossus.ts`, its boards and
// hands drawn as the contracts draw them: `colossusChainSource`), for the contracts' `paved::tests::colossus` and game-core's
// `__tests__/colossus-parity.test.ts`, which both read it. Its parts:
// - `starts`: the cells of the site's 13 boards once raised (the heart first, rows from the south, the contracts' cell codes: 0 a
//   hole, `4 (plan - 1) + orientation` a tile, `0x80` added for a stone, `0xff` sealed), then of board 1 of the three next weeks
//   (the three other seasons' kinds);
// - `attempts`: the week played, `[time, builder, card, board, orientation, x, y, outcome, stones, gauge, k, sealed x k]`: `time`
//   in seconds from the week's start, `builder` an index of `BUILDERS`, `outcome` 0 for a tile laid or a refusal's code (`REFUSALS`),
//   then for a tile laid the stones it set, the site's stones after it and the holes it sealed (cells, `y x size + x`);
// - `checkpoints`: the state before every `CHECKPOINT`th attempt, for the contracts' tests to start a part of the week from (a test
//   replays one part: the whole week does not fit one test's steps). Each: `[word, stones, builders, tiers]` (`word` the index of
//   the attempt in `attempts`, then the site's), the 13 boards' cells packed six a word (`packCells`: the file stays small, a
//   test reads it whole), `[used, tiles, stones, time]` of each of `BUILDERS` (`used` a bit a card laid, `time` when their stones
//   were reached, or their first tile with no stone; 0 for a builder with no tile), and the top ten's `[builder, stones, time]` (255
//   for an empty place); a test checks its part's end against the next checkpoint;
// - `ends`: the cells of the 13 boards at the week's end, then `[stones, builders, tiers]` of the site;
// - `top`: the top ten, `[builder, stones, time]` each;
// - `claims`: each builder's Cobbles claimed after the week (`claim([week])`).
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/colossus-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { poseidon } from "../src/engine/draw";
import {
  COLOSSUS_DAY_S,
  COLOSSUS_DAYS,
  COLOSSUS_DISTRICT,
  COLOSSUS_DISTRICT_HOLES,
  COLOSSUS_HEART,
  COLOSSUS_TIERS,
  Colossus,
  type ColossusBoard,
  type ColossusPlacement,
  colossusChainSource,
  colossusTopCobbles,
  colossusWeekStart,
} from "../src/colossus";

/** The fixture's week (a winter: the city) and the seed of its open, as the provider's word gives it. */
export const WEEK = 2980;
export const seedOf = (week: number): bigint => poseidon(week, 0x434f4c4f53535553n);
/** The builders: their addresses, the contracts' callers. */
export const BUILDERS: readonly string[] = Array.from({ length: 30 }, (_, i) => `0x${(0x1000 + i).toString(16)}`);
/** The refusals' codes, as the contracts' errors (`colossus::rules::errors`). */
export const REFUSALS: Record<string, number> = {
  "Colossus: not in hand": 1,
  "Colossus: no such district": 2,
  "Colossus: the heart is not open": 3,
  "Colossus: not a hole": 4,
  "Tile: no neighbors": 5,
  "Tile: cannot place": 6,
  "Colossus: would leave a hole no tile fits": 7,
  "Colossus: would leave two holes no pair fits": 8,
  "Colossus: complete": 9,
};

const STONE = 0x80;
const SEALED = 0xff;

/** A board's cells as the contracts' view gives them. */
export function cellsOf(board: ColossusBoard): number[] {
  const out: number[] = [];
  for (let y = 0; y < board.size; y++) {
    for (let x = 0; x < board.size; x++) {
      const tile = board.tileAt(x, y);
      if (tile) out.push(4 * (tile.plan - 1) + tile.orientation + (tile.stone ? STONE : 0));
      else out.push(board.isSealed(x, y) ? SEALED : 0);
    }
  }
  return out;
}

/** A small generator in [0, 1): the bot's choices. */
function lcg(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (Math.imul(a, 1664525) + 1013904223) >>> 0;
    return a / 4_294_967_296;
  };
}

/** A placement of `plan` on `board` that the fair-play rules refuse, the edges allowing it; null: none. */
function refused(board: ColossusBoard, plan: number): ColossusPlacement | null {
  for (const { sides: _, ...placement } of board.candidates(plan)) {
    const why = board.refusal(plan, placement);
    if (why && why.startsWith("Colossus: would")) return placement;
  }
  return null;
}

/** A placement of `plan` on `board` refused for `reason` (its edges, or a hole with no tile beside it); null: none. */
function refusedFor(board: ColossusBoard, plan: number, reason: string): ColossusPlacement | null {
  for (let y = 0; y < board.size; y++) {
    for (let x = 0; x < board.size; x++) {
      for (let orientation = 1; orientation <= 4; orientation++) {
        if (board.refusal(plan, { orientation, x, y }) === reason) return { orientation, x, y };
      }
    }
  }
  return null;
}

/** The attempts between two checkpoints. */
export const CHECKPOINT = 16;

/** Cells six a word, 8 bits each from the low bits (48 bits: a JSON number holds them exactly). */
export function packCells(cells: readonly number[]): number[] {
  const words: number[] = [];
  for (let i = 0; i < cells.length; i += 6) words.push(cells.slice(i, i + 6).reduce((word, cell, j) => word + cell * 2 ** (8 * j), 0));
  return words;
}

/** The site's state as the contracts store it (`checkpoints`). */
function snapshot(site: Colossus, word: number, start: number): number[] {
  const tiers = site.tierAt.reduce((bits, at, t) => bits | (at === null ? 0 : 1 << t), 0);
  const used = (site as unknown as { used: Map<string, Set<number>> }).used;
  const builders = BUILDERS.flatMap((address) => {
    const b = site.builder(address);
    const bits = [...(used.get(address) ?? [])].reduce((sum, card) => sum + 2 ** card, 0);
    return b ? [bits, b.tiles, b.stones, b.at - start] : [0, 0, 0, 0];
  });
  const ranked = site.ranking().slice(0, 10);
  const top = Array.from({ length: 10 }, (_, i) => {
    const b = ranked[i];
    return b ? [BUILDERS.indexOf(b.address), b.stones, b.at - start] : [255, 0, 0];
  }).flat();
  return [word, site.stones, site.ranking().length, tiers, ...packCells(site.boards.flatMap(cellsOf)), ...builders, ...top];
}

export function colossusFixture() {
  const seed = seedOf(WEEK);
  const site = new Colossus(WEEK, 1, colossusChainSource(WEEK, seed));
  const start = colossusWeekStart(WEEK);
  const starts: number[] = site.boards.flatMap(cellsOf);
  // The three other seasons' kinds: board 1 of the next weeks
  for (const week of [WEEK + 1, WEEK + 2, WEEK + 3]) {
    const tiles = colossusChainSource(week, seedOf(week)).board(1, COLOSSUS_DISTRICT, COLOSSUS_DISTRICT_HOLES);
    const other = new Colossus(week, 1, colossusChainSource(week, seedOf(week)));
    expect(other.boards[1]!.tiles().length === tiles.length);
    starts.push(...cellsOf(other.boards[1]!));
  }

  const attempts: number[] = [];
  const checkpoints: number[] = [];
  let count = 0;
  const random = lcg(WEEK);
  const attempt = (time: number, builder: number, card: number, board: number, placement: ColossusPlacement) => {
    if (count % CHECKPOINT === 0) checkpoints.push(...snapshot(site, attempts.length, start));
    count += 1;
    const address = BUILDERS[builder]!;
    const why = site.refusal(address, card, board, placement, start + time);
    attempts.push(time, builder, card, board, placement.orientation, placement.x, placement.y);
    if (why) {
      const code = REFUSALS[why];
      if (code === undefined) throw new Error(`no code for ${why}`);
      attempts.push(code, 0, 0, 0);
      return;
    }
    const move = site.build(address, card, board, placement, start + time);
    const size = board === 0 ? COLOSSUS_HEART : COLOSSUS_DISTRICT;
    attempts.push(0, move.stones, move.after, move.sealed.length, ...move.sealed.map(({ x, y }) => y * size + x));
  };

  let refusedFairPlay = 0;
  for (let day = 0; day < COLOSSUS_DAYS; day++) {
    // Each builder comes at a time of their own; a few skip a day (their tiles wait a day)
    const visits = BUILDERS.map((_, builder) => ({ builder, time: day * COLOSSUS_DAY_S + 600 + Math.floor(random() * 80_000) })).sort((a, b) => a.time - b.time || a.builder - b.builder);
    for (const { builder, time } of visits) {
      if ((builder + day) % 7 === 3) continue;
      const address = BUILDERS[builder]!;
      for (const held of site.hand(address, day)) {
        // Now and then, first a placement the fair-play rules refuse, or a hole already taken
        if (refusedFairPlay < 40 && random() < 0.25) {
          for (let b = site.heartOpen ? 0 : 1; b < site.boards.length; b++) {
            const placement = refused(site.boards[b]!, held.plan);
            if (placement) {
              attempt(time, builder, held.card, b, placement);
              refusedFairPlay += 1;
              break;
            }
          }
        }
        if (random() < 0.05) attempt(time, builder, held.card, 1, { orientation: 1, x: site.boards[1]!.tiles()[0]!.x, y: site.boards[1]!.tiles()[0]!.y });
        if (random() < 0.03) {
          for (const reason of ["Tile: cannot place", "Tile: no neighbors"]) {
            const placement = refusedFor(site.boards[2]!, held.plan, reason);
            if (placement) attempt(time, builder, held.card, 2, placement);
          }
        }
        if (!site.heartOpen && random() < 0.03) attempt(time, builder, held.card, 0, { orientation: 1, x: 0, y: 0 });
        const found = site.suggest(held.plan, random);
        if (found) attempt(time, builder, held.card, found.board, found.placement);
      }
    }
    // A card of a day gone: not in hand
    attempt(day * COLOSSUS_DAY_S + 86_000, 0, day >= 2 ? (day - 2) * 3 : 20, 1, { orientation: 1, x: 0, y: 0 });
  }

  const ends: number[] = [...site.boards.flatMap(cellsOf), site.stones, site.ranking().length, site.tierAt.reduce((bits, at, t) => bits | (at === null ? 0 : 1 << t), 0)];
  const ranking = site.ranking();
  const top = ranking.slice(0, 10).flatMap((b) => [BUILDERS.indexOf(b.address), b.stones, b.at - start]);
  const reached = COLOSSUS_TIERS.reduce((sum, tier, t) => sum + (site.tierAt[t] === null ? 0 : tier.cobbles), 0);
  const claims = BUILDERS.map((address) => {
    if (!site.builder(address)) return 0;
    const place = ranking.findIndex((b) => b.address === address) + 1;
    return reached + colossusTopCobbles(place);
  });
  return { attempts, checkpoints, claims, ends, starts, top, version: 2, week: WEEK };
}

function expect(ok: boolean): void {
  if (!ok) throw new Error("Colossus fixture: a start differs");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const out = resolve(dirname(fileURLToPath(import.meta.url)), "../../../contracts/fixtures/colossus.json");
  const fixture = colossusFixture();
  writeFileSync(out, `${JSON.stringify(fixture)}\n`);
  const n = (fixture.attempts.length);
  console.log(`attempts words ${n}, gauge ${fixture.ends.at(-3)}, tiers ${fixture.ends.at(-1)}, builders ${fixture.ends.at(-2)}`);
}
