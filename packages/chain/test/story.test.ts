import { describe, expect, it } from "vitest";
import { ABIS } from "../src/abis";
import { AbiCodec } from "../src/codec";
import { storyRunOf, storyStarsOf, submitRunCall } from "../src/story";

// Story on chain (#1192): the calldata of `submit_run`, the stars of a progress word, the spoils of `RunSubmitted`, all against
// `contracts/abis/Story.json`.

const codec = new AbiCodec(ABIS.Story);
const abiEntry = (name: string) => (ABIS.Story as { type: string; name: string; members?: { name: string }[]; items?: { name: string; inputs: { name: string; type: string }[] }[] }[]).find((e) => e.name === name);

describe("Story's calls", () => {
  it("sends a run as the ABI takes it: the campaign, the level, then the span of (discard, orientation, x, y)", () => {
    const moves = [
      { discard: false, orientation: 1, x: 0x80000001, y: 0x7fffffff },
      { discard: true, orientation: 3, x: 9, y: 9 },
    ];
    const call = submitRunCall("0x5", { campaignId: 2, levelIndex: 7, moves });
    expect(call).toEqual({
      contractAddress: "0x5",
      entrypoint: "submit_run",
      calldata: ["0x2", "0x7", "0x2", "0x0", "0x1", "0x80000001", "0x7fffffff", "0x1", "0x0", "0x0", "0x0"],
    });
    const iface = abiEntry("paved::systems::story::IStory");
    const submit = iface?.items?.find((f) => f.name === "submit_run");
    expect(submit?.inputs.map((i) => i.type)).toEqual(["core::integer::u8", "core::integer::u8", "core::array::Span::<paved::systems::story::StoryMove>"]);
    expect(abiEntry("paved::systems::story::StoryMove")?.members?.map((m) => m.name)).toEqual(["discard", "orientation", "x", "y"]);
  });

  it("refuses what the contract could not take", () => {
    const move = { discard: false, orientation: 1, x: 1, y: 1 };
    expect(() => submitRunCall("0x5", { campaignId: 0, levelIndex: 1, moves: [move] })).toThrow("Not a Story level");
    expect(() => submitRunCall("0x5", { campaignId: 1, levelIndex: 65, moves: [move] })).toThrow("Not a Story level");
    expect(() => submitRunCall("0x5", { campaignId: 1, levelIndex: 1, moves: [] })).toThrow("at least one move");
    expect(() => submitRunCall("0x5", { campaignId: 1, levelIndex: 1, moves: [{ ...move, orientation: 5 }] })).toThrow("Not a Story move");
  });
});

describe("Story's reads", () => {
  it("reads 2 bits a level, level 1 lowest", () => {
    const word = 3n + (2n << 2n) + (1n << 4n);
    expect(storyStarsOf(word, 4)).toEqual([3, 2, 1, 0]);
    expect(storyStarsOf(word, 2)).toEqual([3, 2]);
    expect(storyStarsOf(3n << 126n, 64)[63]).toBe(3);
  });

  it("reads the spoils a run was granted from its RunSubmitted", () => {
    const fields = abiEntry("paved::systems::story::Story::RunSubmitted")?.members?.map((m) => m.name);
    expect(fields).toEqual(["player_id", "campaign_id", "level_id", "game_id", "score", "stars", "best_stars", "gained", "xp", "chest"]);
    const event = { name: "RunSubmitted", fromAddress: "0x5", fields: { score: 321, stars: 3, bestStars: 3, gained: 3, xp: 15, chest: 1 } };
    expect(storyRunOf([event])).toEqual({ score: 321, stars: 3, bestStars: 3, gained: 3, xp: 15, chest: 1 });
    expect(storyRunOf([])).toBeNull();
    expect(codec.hasFunction("progress") && codec.hasFunction("best_score")).toBe(true);
  });
});
