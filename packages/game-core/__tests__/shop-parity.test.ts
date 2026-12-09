// Parity of `rules/shop.ts` with the contracts (#1188): `contracts/fixtures/shop.json` holds the prices by rarity, the base
// plans' rarities and the 3 offers (plans and prices) of a list of days. `Account`'s tests (`paved::tests::shop`) read the
// same file. A rule changed on one side fails the other's test.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { BASE_PLAN_CODES, rarityOf, type Rarity } from "../src/rules/rarity";
import { SHOP_OFFERS, SHOP_PRICES, shopOffers } from "../src/rules/shop";

interface ShopFixture {
  version: number;
  offers_per_day: number;
  prices: number[];
  rarities: number[];
  offers: number[][];
}

const fixture = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/fixtures/shop.json"), "utf8")) as ShopFixture;

/** The contracts' rarity: 1 common, 2 uncommon, 3 mythic. */
const RARITIES: readonly Rarity[] = ["common", "uncommon", "mythic"];

describe("rules/shop.ts against the contracts' fixture", () => {
  test("the prices and the rarities", () => {
    expect(fixture.version).toBe(1);
    expect(SHOP_OFFERS).toBe(fixture.offers_per_day);
    expect(RARITIES.map((rarity) => SHOP_PRICES[rarity])).toEqual(fixture.prices);
    expect(BASE_PLAN_CODES.map((plan) => RARITIES.indexOf(rarityOf(plan)) + 1)).toEqual(fixture.rarities);
  });

  test("the offers of each day", () => {
    expect(fixture.offers.length).toBeGreaterThan(0);
    for (const [day, ...rest] of fixture.offers) {
      const offers = shopOffers(day!);
      expect(offers.map((offer) => offer.plan)).toEqual(rest.slice(0, SHOP_OFFERS));
      expect(offers.map((offer) => offer.price)).toEqual(rest.slice(SHOP_OFFERS));
    }
  });
});
