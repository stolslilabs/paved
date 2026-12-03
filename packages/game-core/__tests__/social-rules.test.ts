// The social rules' parity fixture (#1231): `services/fixtures/social-rules.json` is current with game-core's constants.
// The social service's tests compare its `GET /v1/config` with the same file.

import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { SOCIAL_RULES_TARGET, socialRules } from "../scripts/social-rules";

describe("the social rules' fixture", () => {
  it("is current with game-core (run `bun run generate:social-rules` in packages/game-core)", () => {
    expect(JSON.parse(readFileSync(SOCIAL_RULES_TARGET, "utf8"))).toEqual(socialRules());
  });

  it("holds whole numbers only, as the service's u32 figures", () => {
    const { guild_rights, ...figures } = socialRules().config;
    for (const value of [...Object.values(figures), ...Object.values(guild_rights)]) {
      expect(Number.isInteger(value) && value >= 0 && value < 2 ** 32).toBe(true);
    }
  });
});
