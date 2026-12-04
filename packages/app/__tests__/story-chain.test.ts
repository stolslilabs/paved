import { describe, expect, it, vi } from "vitest";
import { CAMPAIGNS, TUTORIAL, campaignUnlocked, deckFingerprint, levelUnlocked, type StoryProgress } from "@paved/game-core";
import type { StoryViews } from "@paved/chain";
import { readChainStory, storySigner, storyViews, withChainStars } from "../src/data/story";

// Story's progress on chain (#1192): the chain's stars replace the device's, the device keeps the best runs.

const run = (campaignId: number, levelIndex: number) => ({ campaignId, levelIndex, moves: [{ discard: true, orientation: 0, x: 0, y: 0 }] });

/** A chain where the player holds `stars` on the first levels of the Tutorial, and `best` as every best score. */
function chain(stars: number[], best = 100): StoryViews {
  return {
    storyProgress: vi.fn(async (_player: string, campaignId: number, levels: number) => {
      const held = campaignId === 1 ? stars : [];
      return { stars: Array.from({ length: levels }, (_, i) => held[i] ?? 0), total: held.reduce((a, b) => a + b, 0) };
    }),
    storyBestScore: vi.fn(async () => best),
  };
}

describe("Story's progress on chain", () => {
  it("reads every campaign, and the chain's best score of every level with stars, whatever the device holds", async () => {
    const views = chain([3, 2]);
    const read = await readChainStory(views, "0x1");
    expect(read).toEqual({ "1-1": { stars: 3, best: 100 }, "1-2": { stars: 2, best: 100 } });
    expect(views.storyProgress).toHaveBeenCalledTimes(CAMPAIGNS.length);
    expect(views.storyBestScore).toHaveBeenCalledTimes(2);
  });

  it("takes the chain's stars, keeps the device's runs, and leaves out what the chain has not seen", () => {
    const device: StoryProgress = {
      v: 1,
      levels: {
        "1-1": { best: 300, stars: 2, run: run(1, 1), deck: deckFingerprint(TUTORIAL.levels[0]!) },
        "1-3": { best: 400, stars: 3, run: run(1, 3), deck: deckFingerprint(TUTORIAL.levels[2]!) },
      },
    };
    const progress = withChainStars(device, { "1-1": { stars: 3, best: 321 }, "1-2": { stars: 1, best: 200 } });
    // The device's run of 1-1 (300) is not the chain's best (321): the chain's best stands, with no run lent
    expect(progress.levels["1-1"]).toMatchObject({ best: 321, stars: 3, run: { campaignId: 1, levelIndex: 1, moves: [] } });
    expect(progress.levels["1-2"]).toMatchObject({ best: 200, stars: 1, run: { campaignId: 1, levelIndex: 2, moves: [] } });
    expect(progress.levels["1-3"]).toBeUndefined();
    // The unlocks follow the chain: level 3 is open (level 2 finished there), level 4 is not
    expect(levelUnlocked(progress, CAMPAIGNS, TUTORIAL, 3)).toBe(true);
    expect(levelUnlocked(progress, CAMPAIGNS, TUTORIAL, 4)).toBe(false);
    expect(campaignUnlocked(progress, CAMPAIGNS, CAMPAIGNS[1]!)).toBe(false);
  });

  it("opens the other campaigns once every Tutorial level is finished on chain", () => {
    const all = Object.fromEntries(TUTORIAL.levels.map((l) => [`1-${l.id}`, { stars: 1, best: 1 }]));
    const progress = withChainStars({ v: 1, levels: {} }, all);
    expect(CAMPAIGNS.every((c) => campaignUnlocked(progress, CAMPAIGNS, c))).toBe(true);
  });

  it("serves the chain's Story only where the source gives `story`, never on a probe of `views` or of the signer", () => {
    const submitStoryRun = vi.fn();
    expect(storyViews({ story: chain([]) })).not.toBeNull();
    expect(storyViews({})).toBeNull();
    expect(storySigner({ story: chain([]), signer: { address: "0x1", submitStoryRun } as never })).not.toBeNull();
    expect(storySigner({ story: chain([]), signer: { address: "0x1" } as never })).toBeNull();
    expect(storySigner({ story: chain([]), signer: null })).toBeNull();
    // A signer whose writes answer every name (the mock's) sends no Story run without `story`.
    expect(storySigner({ signer: { address: "0x1", submitStoryRun } as never })).toBeNull();
  });
});
