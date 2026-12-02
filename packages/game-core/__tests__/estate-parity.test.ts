// Parity of `rules/town-hall.ts`, `rules/layout-slots.ts` and `rules/starters.ts` with the contracts (#1186):
// `contracts/fixtures/estate.json` holds the Town Hall's tables, the layout slots' prices, both refusals case by case, the
// 64 starter layouts' plans and the layout some addresses pick. `Account`'s tests (`paved::tests::estate`) read the same
// file. A rule changed on one side fails the other's test.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { LAYOUT_SLOT_PRICES, buySlotRefusal, layoutSlotsOf, withSlotBought } from "../src/rules/layout-slots";
import { STARTER_LAYOUTS, STARTER_TILES, starterIndex } from "../src/rules/starters";
import { TOWN_HALL_LEVELS, TOWN_HALL_PLAYER_LEVELS, TOWN_HALL_PRICES, townHallRefusal, townHallSlots } from "../src/rules/town-hall";

interface EstateFixture {
  version: number;
  town_hall: { levels: number; prices: number[]; player_levels: number[]; slots: number[]; refusals: number[][] };
  layout_slots: { prices: number[]; refusals: number[][] };
  starters: { tiles: number; plans: number[][]; players: number[]; indexes: number[] };
}

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/estate.json"), "utf8")) as EstateFixture;

/** The refusals by the contracts' codes (0: none), in each rule's order. */
const HALL = [null, "max-level", "level-too-low", "price-changed", "not-enough-cobbles"];
const SLOT = [null, "not-a-slot", "slot-open", "price-changed", "not-enough-cobbles"];

describe("the estate's rules against the contracts' fixture", () => {
  test("the Town Hall's tables", () => {
    expect(fixture.version).toBe(1);
    expect(TOWN_HALL_LEVELS).toBe(fixture.town_hall.levels);
    expect([...TOWN_HALL_PRICES]).toEqual(fixture.town_hall.prices);
    expect([...TOWN_HALL_PLAYER_LEVELS]).toEqual(fixture.town_hall.player_levels);
    fixture.town_hall.slots.forEach((slots, index) => expect(townHallSlots(index + 1)).toBe(slots));
  });

  test("the Town Hall's refusals, case by case", () => {
    expect(fixture.town_hall.refusals.length).toBeGreaterThan(0);
    for (const [level, playerLevel, confirmed, cobbles, refusal] of fixture.town_hall.refusals) {
      expect(townHallRefusal(level!, playerLevel!, confirmed!, cobbles!)).toBe(HALL[refusal!]);
    }
  });

  test("the layout slots' prices and refusals, case by case", () => {
    expect([...LAYOUT_SLOT_PRICES]).toEqual(fixture.layout_slots.prices);
    expect(fixture.layout_slots.refusals.length).toBeGreaterThan(0);
    for (const [bought, slot, confirmed, cobbles, refusal] of fixture.layout_slots.refusals) {
      let slots = layoutSlotsOf([]);
      for (const b of [1, 2]) if (bought! & (1 << b)) slots = withSlotBought(slots, b);
      expect(buySlotRefusal(slots, slot!, confirmed!, cobbles!)).toBe(SLOT[refusal!]);
    }
  });

  test("the starter layouts' plans and the layout an address picks", () => {
    expect(STARTER_TILES).toBe(fixture.starters.tiles);
    expect(STARTER_LAYOUTS.map((layout) => layout.map((t) => t.plan))).toEqual(fixture.starters.plans);
    fixture.starters.players.forEach((player, i) => expect(starterIndex(BigInt(player))).toBe(fixture.starters.indexes[i]));
  });
});
