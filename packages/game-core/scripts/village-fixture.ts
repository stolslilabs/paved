// Generates `contracts/fixtures/village.json` (#1189, B5): the village's layouts as game-core rules them (`rules/free-village.ts`),
// for the contracts' `paved::tests::village` and game-core's `__tests__/village-parity.test.ts`, which both read it. Each case is a
// layout, the slots and the inventory it is checked against, game-core's refusal and, for a valid layout, its score. The tiles are in
// the order the client sends them: the canonical one (`buildOrder`), and for a layout that is not connected the tiles the walk
// reaches first, in its order. Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/village-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { TOWN_HALL_TILES } from "../src/engine/town-hall";
import { buildOrder, layoutRefusal, layoutScore, type LayoutLimits, type LayoutRefusal, type LayoutTile } from "../src/rules/free-village";
import { randomLayout } from "../src/rules/random-layout";
import { BASE_PLAN_CODES, baseCopies } from "../src/rules/rarity";
import { STARTER_LAYOUTS } from "../src/rules/starters";
import { townHallSlots } from "../src/rules/town-hall";

/** The bias of a coordinate on chain (`paved::village::packing::ORIGIN`). */
export const ORIGIN = 64;

/** The contracts' refusal codes (`paved::village::rules`), 0: none. */
export const REFUSALS: readonly (LayoutRefusal | null)[] = [
  null,
  "too-many-tiles",
  "invalid-plan",
  "invalid-orientation",
  "starter-cell",
  "duplicate-cell",
  "not-held",
  "not-connected",
  "cannot-place",
];

/** The tiles in the order the client sends them: the walk's, then (not connected) the tiles it never reached, as listed. */
export function sendOrder(tiles: readonly LayoutTile[]): LayoutTile[] {
  const order = buildOrder(tiles);
  if (order) return order;
  // The walk's reach: the walk of the tiles it reaches is their own order
  let reached: LayoutTile[] = [];
  let left = [...tiles];
  for (;;) {
    const next = left.find((t) => buildOrder([...reached, t]) !== null);
    if (!next) break;
    reached = buildOrder([...reached, next])!;
    left = left.filter((t) => t !== next);
  }
  return [...reached, ...left];
}

if (import.meta.main) {
  /** The whole base deck as an inventory: its 72 cards by plan. */
  const BASE = BASE_PLAN_CODES.map((plan) => baseCopies(plan));

  /** The inventory holding exactly `tiles`' plans. */
  const exactly = (tiles: readonly LayoutTile[]): number[] => {
    const counts = BASE_PLAN_CODES.map(() => 0);
    for (const t of tiles) if (t.plan >= 1 && t.plan <= counts.length) counts[t.plan - 1]! += 1;
    return counts;
  };

  interface Case {
    readonly tiles: LayoutTile[];
    readonly limits: LayoutLimits;
  }

  const cases: Case[] = [];
  const add = (tiles: readonly LayoutTile[], slots: number, inventory: readonly number[]): void => {
    cases.push({ tiles: sendOrder(tiles), limits: { slots, inventory } });
  };

  // Valid: the Town Hall alone, the 64 starters, a random layout at each Town Hall level and every prefix of the largest (a prefix of
  // the walk is connected, and every facing edge in it matches as in the whole)
  add([], townHallSlots(1), BASE);
  for (const starter of STARTER_LAYOUTS) add(starter, townHallSlots(1), exactly(starter));
  const largest: LayoutTile[][] = [];
  for (let level = 1; level <= 10; level++) {
    for (const seed of [1, 2]) {
      const layout = randomLayout(BASE, townHallSlots(level), seed * 1000 + level, { ms: Number.POSITIVE_INFINITY }).tiles;
      add(layout, townHallSlots(level), BASE);
      if (level === 10) largest.push(buildOrder(layout)!);
    }
  }
  for (const layout of largest) for (let n = 1; n < layout.length; n++) add(layout.slice(0, n), townHallSlots(10), exactly(layout.slice(0, n)));

  // Each refusal, from a valid layout, then two faults at once (the first in game-core's order wins)
  const base = buildOrder(STARTER_LAYOUTS[0]!)!;
  const set = (i: number, change: Partial<LayoutTile>): LayoutTile[] => base.map((t, k) => (k === i ? { ...t, ...change } : { ...t }));
  add(base, base.length, BASE);
  add(base, townHallSlots(1), BASE);
  for (const plan of [0, 20, 255]) add(set(3, { plan }), townHallSlots(1), BASE);
  for (const orientation of [0, 5, 7]) add(set(5, { orientation }), townHallSlots(1), BASE);
  for (const [x, y] of [[0, 0], [1, 0], [0, 1], [1, 1]] as const) add(set(7, { x, y }), townHallSlots(1), BASE);
  add(set(6, { x: base[2]!.x, y: base[2]!.y }), townHallSlots(1), BASE);
  for (const missing of [0, 4, 7]) {
    const inventory = exactly(base);
    inventory[base[missing]!.plan - 1]! -= 1;
    add(base, townHallSlots(1), inventory);
  }
  add([...base.slice(0, 7), { ...base[7]!, x: 20, y: 20 }], townHallSlots(1), BASE);
  add([...base.slice(0, 7), { ...base[7]!, x: -40, y: 63 }], townHallSlots(1), BASE);
  add([{ plan: 17, orientation: 1, x: 3, y: 3 }], townHallSlots(1), BASE);
  for (let i = 0; i < base.length; i++) {
    for (let orientation = 1; orientation <= 4; orientation++) {
      const turned = set(i, { orientation });
      if (layoutRefusal(turned, { slots: townHallSlots(1), inventory: BASE }) === "cannot-place") add(turned, townHallSlots(1), BASE);
    }
  }
  add(set(3, { plan: 0 }), base.length, BASE);
  add(base.map((t, k) => (k === 2 ? { ...t, plan: 0 } : k === 6 ? { ...t, orientation: 6 } : t)), townHallSlots(1), BASE);
  add(base.map((t, k) => (k === 6 ? { ...t, plan: 0 } : k === 2 ? { ...t, orientation: 6 } : t)), townHallSlots(1), BASE);
  add([...set(1, { x: base[0]!.x, y: base[0]!.y }).slice(0, 7), { ...base[7]!, x: 0, y: 0 }], townHallSlots(1), BASE);
  add([...set(4, { orientation: 0 })].map((t, k) => (k === 1 ? { ...t, x: 30, y: 30 } : t)), townHallSlots(1), exactly([]));

  const flat = (c: Case): number[] => {
    const refusal = layoutRefusal(c.tiles, c.limits);
    const code = REFUSALS.indexOf(refusal);
    if (code < 0) throw new Error(`Unknown refusal: ${refusal}`);
    const score = refusal === null ? layoutScore(c.tiles) : 0;
    const tiles = c.tiles.flatMap((t) => [t.plan, t.orientation, t.x + ORIGIN, t.y + ORIGIN]);
    return [c.limits.slots, code, score, c.tiles.length, ...tiles, ...BASE_PLAN_CODES.map((plan) => c.limits.inventory[plan - 1] ?? 0)];
  };

  const fixture = {
    version: 1,
    origin: ORIGIN,
    town_hall: TOWN_HALL_TILES.map((t) => [t.plan, t.orientation, t.x + ORIGIN, t.y + ORIGIN]),
    cases: cases.map(flat),
  };

  const out = resolve(dirname(fileURLToPath(import.meta.url)), "../../../contracts/fixtures/village.json");
  const lines = [
    "{",
    `  "version": ${fixture.version},`,
    `  "origin": ${fixture.origin},`,
    `  "town_hall": [${fixture.town_hall.map((t) => `[${t.join(", ")}]`).join(", ")}],`,
    '  "cases": [',
    fixture.cases.map((c) => `    [${c.join(", ")}]`).join(",\n"),
    "  ]",
    "}",
    "",
  ];
  writeFileSync(out, lines.join("\n"));
  const codes = fixture.cases.map((c) => c[1]!);
  console.log(`${fixture.cases.length} cases, by refusal: ${REFUSALS.map((_, i) => codes.filter((c) => c === i).length).join(" ")}`);
}
