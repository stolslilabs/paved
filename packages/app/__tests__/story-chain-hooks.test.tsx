import { act, waitFor } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { CAMPAIGNS, STORY_KEY, TUTORIAL, deckFingerprint, levelUnlocked, saveProgress, type StoryProgress } from "@paved/game-core";
import { ViewError, playerLevelOf, type StoryViews } from "@paved/chain";
import type { DataSources } from "../src/data/sources";
import { useStoryProgress, useStorySubmit } from "../src/data/story";
import { offline, offlineSigner } from "../src/data/mock/app";
import { memoryStore, renderData } from "./data-fakes";

// Story's hooks on chain (#1192, B8's round-1 findings): the chain's best over the device's, no unlock on the device's word while
// the chain is read or after a failed read, and the end's XP from the grant's own read of the player's level.

const PLAYER = "0x5f1";
const run = (campaignId: number, levelIndex: number) => ({ campaignId, levelIndex, moves: [{ discard: true, orientation: 0, x: 0, y: 0 }] });

/** A device that finished Tutorial 1 with 100 points and one star. */
function deviceWithLevelOne() {
  const store = memoryStore();
  const device: StoryProgress = { v: 1, levels: { "1-1": { best: 100, stars: 1, run: run(1, 1), deck: deckFingerprint(TUTORIAL.levels[0]!) } } };
  saveProgress(device, () => store);
  expect(store.data.has(STORY_KEY)).toBe(true);
  return store;
}

/** Chain sources: `views` as the Story views (and whatever else is given), a connected signer. */
function chainSources(views: Partial<StoryViews> & Record<string, unknown>, signer: Record<string, unknown> = {}): DataSources {
  const store = deviceWithLevelOne();
  return { views: views as never, story: views as StoryViews, events: {} as never, economy: null, pool: null, indexer: {} as never, store: () => store, signer: { address: PLAYER, ...signer } as never };
}

describe("useStoryProgress on chain (#1192)", () => {
  it("takes the chain's best score and stars over the device's (321 and 3 stars, not the device's 100 and 1)", async () => {
    const storyBestScore = vi.fn(async () => 321);
    const sources = chainSources({
      storyProgress: async (_p: string, campaignId: number, levels: number) => ({ stars: Array.from({ length: levels }, (_, i) => (campaignId === 1 && i === 0 ? 3 : 0)), total: 3 }),
      storyBestScore,
    });
    const { result } = renderData(() => useStoryProgress(), sources);
    await waitFor(() => expect(result.current.source.kind).toBe("ready"));
    expect(result.current.progress.levels["1-1"]).toMatchObject({ best: 321, stars: 3 });
    expect(storyBestScore).toHaveBeenCalledWith(PLAYER, 1, 1);
  });

  it("opens nothing on the device's word while the chain is read", async () => {
    const sources = chainSources({ storyProgress: () => new Promise(() => {}), storyBestScore: async () => 0 });
    const { result } = renderData(() => useStoryProgress(), sources);
    expect(result.current.source.kind).toBe("loading");
    expect(result.current.progress.levels).toEqual({});
    expect(levelUnlocked(result.current.progress, CAMPAIGNS, TUTORIAL, 2)).toBe(false);
  });

  it("after a failed read: the error and a retry, and still nothing of the device's; the retry reads again", async () => {
    let fail = true;
    const storyProgress = vi.fn(async (_p: string, campaignId: number, levels: number) => {
      if (fail) throw new Error("RPC unavailable");
      return { stars: Array.from({ length: levels }, (_, i) => (campaignId === 1 && i === 0 ? 1 : 0)), total: 1 };
    });
    const sources = chainSources({ storyProgress, storyBestScore: async () => 100 });
    const { result } = renderData(() => useStoryProgress(), sources);
    await waitFor(() => expect(result.current.source.kind).toBe("error"));
    const source = result.current.source as Extract<typeof result.current.source, { kind: "error" }>;
    expect(source.error.message).toBe("RPC unavailable");
    expect(result.current.progress.levels).toEqual({});
    expect(levelUnlocked(result.current.progress, CAMPAIGNS, TUTORIAL, 2)).toBe(false);
    fail = false;
    act(() => source.retry());
    await waitFor(() => expect(result.current.source.kind).toBe("ready"));
    expect(levelUnlocked(result.current.progress, CAMPAIGNS, TUTORIAL, 2)).toBe(true);
  });

  it("keeps the device's progress without a connected player", () => {
    const store = deviceWithLevelOne();
    const sources: DataSources = { views: {} as never, story: { storyProgress: vi.fn(), storyBestScore: vi.fn() }, events: {} as never, economy: null, pool: null, indexer: {} as never, store: () => store };
    const { result } = renderData(() => useStoryProgress(), sources);
    expect(result.current.source.kind).toBe("device");
    expect(levelUnlocked(result.current.progress, CAMPAIGNS, TUTORIAL, 2)).toBe(true);
  });
});

describe("Story where the chain does not serve it (#1192)", () => {
  /** The mock's sources as the app builds them: parts and a signer whose proxies answer a function for every name. */
  function mockSources(): DataSources {
    const store = deviceWithLevelOne();
    return { views: offline("views"), events: offline("events"), economy: null, pool: null, indexer: offline("indexer"), store: () => store, signer: offlineSigner({ address: PLAYER }) };
  }

  it("on the mock, a connected player keeps the device's progress, and no run is sent to Story", () => {
    const progress = renderData(() => useStoryProgress(), mockSources());
    expect(progress.result.current.source.kind).toBe("device");
    expect(progress.result.current.progress.levels["1-1"]).toMatchObject({ best: 100, stars: 1 });
    expect(levelUnlocked(progress.result.current.progress, CAMPAIGNS, TUTORIAL, 2)).toBe(true);
    expect(renderData(() => useStorySubmit(), mockSources()).result.current).toBeNull();
  });

  it("on a deployment without Story (its reads not-configured), the device's progress, and no run sent", async () => {
    const refused = async () => Promise.reject(new ViewError("not-configured", "No Story contract in this deployment"));
    const sources = chainSources({ storyProgress: refused, storyBestScore: refused }, { submitStoryRun: vi.fn() });
    const { result } = renderData(() => ({ progress: useStoryProgress(), submit: useStorySubmit() }), sources);
    await waitFor(() => expect(result.current.progress.source.kind).toBe("device"));
    expect(levelUnlocked(result.current.progress.progress, CAMPAIGNS, TUTORIAL, 2)).toBe(true);
    expect(result.current.submit).toBeNull();
  });
});

describe("useStorySubmit on chain (#1192)", () => {
  const events = [{ name: "RunSubmitted", fields: { xp: 15n, chest: 1n } }];

  it("gives the run's XP, its chest and the player's XP after it (Account.player_level), for the end's XP row", async () => {
    const submitStoryRun = vi.fn(async () => ({ transactionHash: "0x1", events }));
    const sources = chainSources({ storyProgress: vi.fn(), storyBestScore: vi.fn(), playerLevel: async () => playerLevelOf(40) }, { submitStoryRun });
    const { result } = renderData(() => useStorySubmit(), sources);
    const grant = await result.current!(run(1, 1));
    expect(submitStoryRun).toHaveBeenCalledWith(run(1, 1));
    expect(grant).toEqual({ xp: 15, chest: "basic", total: 40 });
  });

  it("a failed read of the player's level leaves the total out, not the grant", async () => {
    const submitStoryRun = vi.fn(async () => ({ transactionHash: "0x1", events }));
    const sources = chainSources({ playerLevel: async () => Promise.reject(new Error("down")) }, { submitStoryRun });
    const { result } = renderData(() => useStorySubmit(), sources);
    expect(await result.current!(run(1, 1))).toEqual({ xp: 15, chest: "basic", total: null });
  });

  it("is null without a signer that sends Story runs", () => {
    const { result } = renderData(() => useStorySubmit(), chainSources({}, { submitStoryRun: undefined }));
    expect(result.current).toBeNull();
  });
});
