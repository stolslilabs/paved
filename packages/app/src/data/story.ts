import { useCallback, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { useMutation, useQuery, useQueryClient, type UseQueryResult } from "@tanstack/react-query";
import type { StoryCampaignProgress, StoryRunRequest, StoryViews, WriteResult } from "@paved/chain";
import {
  CAMPAIGNS,
  CHEST_RANKS,
  EMPTY_PROGRESS,
  STORY_KEY,
  StoryRun,
  campaignRequirement,
  campaignUnlocked,
  deckFingerprint,
  levelKey,
  loadProgress,
  recordRun,
  saveProgress,
  type ChestRank,
  type KeyValueStore,
  type StoryCampaign,
  type StoryLevel,
  type StoryProgress,
  type StorySnapshot,
} from "@paved/game-core";
import { queryKeys } from "./keys";
import { levelViews } from "./player-progress";
import { deviceStore, useDataSources, type DataSources } from "./sources";

/** A level of the plan by its campaign and index (from 1); null when there is none. */
export function findLevel(campaignId: number, levelIndex: number): { campaign: StoryCampaign; level: StoryLevel } | null {
  const campaign = CAMPAIGNS.find((c) => c.id === campaignId);
  const level = campaign?.levels.find((l) => l.id === levelIndex);
  return campaign && level ? { campaign, level } : null;
}

/** The level after `levelIndex` of `campaignId`: the next of its campaign, or the first of the next campaign; null after the last. */
export function nextLevel(campaignId: number, levelIndex: number): { campaignId: number; levelIndex: number } | null {
  if (findLevel(campaignId, levelIndex + 1)) return { campaignId, levelIndex: levelIndex + 1 };
  if (findLevel(campaignId + 1, 1)) return { campaignId: campaignId + 1, levelIndex: 1 };
  return null;
}

export const levelPath = (campaignId: number, levelIndex: number) => `/story/${campaignId}/${levelIndex}`;

/**
 * The progress of each store, kept across the routes (the campaign list and a level read the same object). A write saves
 * it; with storage off it lives for the page. Another tab's write (the `storage` event) is read again.
 */
const held = new WeakMap<() => KeyValueStore | null, { progress: StoryProgress; saved: boolean; listeners: Set<() => void> }>();

function entry(store: () => KeyValueStore | null) {
  let found = held.get(store);
  if (!found) {
    found = { progress: loadProgress(store), saved: true, listeners: new Set() };
    held.set(store, found);
  }
  return found;
}

/**
 * `Story`'s views (#1192): the source's `story`, which only the chain's sources carry. Never probed on `views`: the mock's parts
 * and the chain's lazy proxy answer a function for every name (`routes/sources.ts`, `mock/app.ts`), whatever they serve.
 */
export function storyViews(sources: Pick<DataSources, "story">): StoryViews | null {
  return sources.story ?? null;
}

/**
 * The connected signer's `Story.submit_run` (#1192): only on a source that serves `Story` (`story`), whose signer is the chain's
 * writer; null on the mock (whose signer's proxy answers every name, and refuses the write), or with no wallet.
 */
export function storySigner(sources: Pick<DataSources, "story" | "signer">): { address: string; submitStoryRun(run: StoryRunRequest): Promise<WriteResult> } | null {
  if (!storyViews(sources)) return null;
  const s = sources.signer as { address: string; submitStoryRun?: (run: StoryRunRequest) => Promise<WriteResult> } | null | undefined;
  return s && typeof s.submitStoryRun === "function" ? (s as { address: string; submitStoryRun(run: StoryRunRequest): Promise<WriteResult> }) : null;
}

/** A read refused because the deployment does not serve it (`ViewError` `not-configured`: no `Story` address on this network). */
export const notServed = (error: unknown): boolean => (error as { kind?: unknown } | null)?.kind === "not-configured";

/**
 * The chain's Story read of the connected player (#1192), shared by the progress and the submit: `player` null without `story` or
 * a player, and `served` false once the deployment answered that it has no `Story` (the device keeps Story's progress then).
 */
function useChainStory(sources: DataSources) {
  const views = storyViews(sources);
  const player = views ? (sources.signer?.address ?? null) : null;
  const query = useQuery({
    queryKey: queryKeys.chain.storyProgress(player ?? "0x0"),
    queryFn: () => readChainStory(views as StoryViews, player as string),
    enabled: player !== null,
  });
  return { player, query, served: player !== null && !notServed(query.error) };
}

/** A player's stars on chain, by `levelKey`, and the best score of each level with stars (`best_score`). */
export type ChainStory = Readonly<Record<string, { stars: number; best: number }>>;

/**
 * The chain's Story progress of `playerId` (#1192): `Story.progress` of each campaign of the plan, and `best_score` of every level
 * with stars. The chain's best is read whatever the device holds: a level bettered on another device, or a device another account
 * played on, never shows its own best in place of the account's.
 */
export async function readChainStory(views: StoryViews, playerId: string, campaigns: readonly StoryCampaign[] = CAMPAIGNS): Promise<ChainStory> {
  const read = await Promise.all(campaigns.map((c) => views.storyProgress(playerId, c.id, c.levels.length)));
  const out: Record<string, { stars: number; best: number }> = {};
  await Promise.all(
    campaigns.flatMap((campaign, index) =>
      (read[index] as StoryCampaignProgress).stars.map(async (stars, at) => {
        if (stars === 0) return;
        out[levelKey(campaign.id, at + 1)] = { stars, best: await views.storyBestScore(playerId, campaign.id, at + 1) };
      }),
    ),
  );
  return out;
}

/**
 * The chain's progress as the client's (#1192): a level is finished as the chain says, with its stars and its best score. The
 * device lends its run of a level only when that run is the chain's best (the same score); a level the chain has not seen
 * finished is left out, whatever the device holds: the chain refuses what follows it.
 */
export function withChainStars(device: StoryProgress, chain: ChainStory, campaigns: readonly StoryCampaign[] = CAMPAIGNS): StoryProgress {
  const levels: Record<string, StoryProgress["levels"][string]> = {};
  for (const campaign of campaigns) {
    for (const level of campaign.levels) {
      const key = levelKey(campaign.id, level.id);
      const on = chain[key];
      if (!on) continue;
      const held = device.levels[key];
      const run = held && held.best === on.best ? held.run : { campaignId: campaign.id, levelIndex: level.id, moves: [] };
      levels[key] = { best: on.best, stars: on.stars as 1 | 2 | 3, run, deck: deckFingerprint(level) };
    }
  }
  return { v: 1, levels };
}

/**
 * Where the Story progress comes from: the device (no chain Story, or no player), or the chain, being read, read, or failed.
 * While the chain is read or after it failed, no level the chain has not confirmed opens (`progress` holds none).
 */
export type StorySourceState = { kind: "device" } | { kind: "loading" } | { kind: "ready" } | { kind: "error"; error: Error; retry: () => void };

/**
 * The Story progress of the player (#546, #1192): the best score, stars and best run of each level. On a source that serves
 * `Story` (the chain) with a connected player, it is the chain's (`withChainStars`), and nothing of the device's while the chain
 * is read or failed (`source` says which, with a retry); else the device's alone. `record` keeps a finished run on the device
 * (the stars never go down); `saved` is false when the browser refused the last write.
 */
export function useStoryProgress(): {
  progress: StoryProgress;
  source: StorySourceState;
  saved: boolean;
  record: (level: StoryLevel, run: ReturnType<StoryRun["submission"]>, score: number) => void;
} {
  const sources = useDataSources();
  const store = deviceStore(sources);
  const state = entry(store);
  const subscribe = useCallback(
    (listener: () => void) => {
      state.listeners.add(listener);
      return () => state.listeners.delete(listener);
    },
    [state],
  );
  const snapshot = useSyncExternalStore(
    subscribe,
    () => state.progress,
    () => EMPTY_PROGRESS,
  );

  useEffect(() => {
    const follow = (event: StorageEvent) => {
      if (event.key !== STORY_KEY) return;
      state.progress = loadProgress(store);
      for (const listener of state.listeners) listener();
    };
    window.addEventListener("storage", follow);
    return () => window.removeEventListener("storage", follow);
  }, [state, store]);

  const record = useCallback(
    (level: StoryLevel, run: ReturnType<StoryRun["submission"]>, score: number) => {
      const next = recordRun(state.progress, level, run, score);
      if (next === state.progress) return;
      state.progress = next;
      state.saved = saveProgress(next, store);
      for (const listener of state.listeners) listener();
    },
    [state, store],
  );
  const { query: chain, served } = useChainStory(sources);
  const progress = useMemo(() => (!served ? snapshot : chain.data ? withChainStars(snapshot, chain.data) : EMPTY_PROGRESS), [served, chain.data, snapshot]);
  const { refetch } = chain;
  const source: StorySourceState = !served
    ? { kind: "device" }
    : chain.data
      ? { kind: "ready" }
      : chain.error
        ? { kind: "error", error: chain.error, retry: () => void refetch() }
        : { kind: "loading" };
  return { progress, source, saved: state.saved, record };
}

/**
 * What a run sent to `Story` was granted (#1192): its XP and the chest it won (its rank), from its `RunSubmitted`, and the player's
 * XP after it (`Account.player_level`, read once the run landed; null when that read failed or is not served).
 */
export interface StoryGrant {
  xp: number;
  chest: ChestRank | null;
  total: number | null;
}

/**
 * The connected player's `Story.submit_run` (#1192), null where the source does not send it: the finished run (the moves the
 * device recorded), replayed on chain; once it lands, the chain's Story progress and the player's level are read again.
 */
export function useStorySubmit(): ((run: StoryRunRequest) => Promise<StoryGrant>) | null {
  const sources = useDataSources();
  const { served } = useChainStory(sources);
  const signer = served ? storySigner(sources) : null;
  const client = useQueryClient();
  const submit = useCallback(
    async (run: StoryRunRequest): Promise<StoryGrant> => {
      if (!signer) throw new Error("Connect to send your run");
      try {
        const result = await signer.submitStoryRun(run);
        const fields = result.events.find((e) => e.name === "RunSubmitted")?.fields;
        const rank = Number(fields?.chest ?? 0);
        const level = levelViews(sources.views);
        const total = level ? await level.playerLevel(signer.address).then((l) => l.xp, () => null) : null;
        return { xp: Number(fields?.xp ?? 0), chest: rank >= 1 && rank <= 3 ? CHEST_RANKS[rank - 1]! : null, total };
      } finally {
        void client.invalidateQueries({ queryKey: queryKeys.chain.storyProgress(signer.address) });
        void client.invalidateQueries({ queryKey: queryKeys.chain.playerLevel(signer.address) });
      }
    },
    [signer, client, sources.views],
  );
  return signer ? submit : null;
}

/** Where the device keeps the campaigns whose unlock it has shown (#592): their ids, as a JSON array. */
export const UNLOCKS_KEY = "paved:story-unlocks:v1";

/** The ids shown per store when the browser refuses storage: the animation then plays once per page, not on every visit. */
const shownHere = new WeakMap<() => KeyValueStore | null, Set<number>>();

function readShown(store: () => KeyValueStore | null): Set<number> {
  const memory = shownHere.get(store) ?? new Set<number>();
  shownHere.set(store, memory);
  try {
    const raw = store()?.getItem(UNLOCKS_KEY);
    const ids: unknown = raw ? JSON.parse(raw) : [];
    if (Array.isArray(ids)) for (const id of ids) if (typeof id === "number") memory.add(id);
  } catch {
    // A refused or broken read: what this page has shown stands.
  }
  return memory;
}

/**
 * The campaigns that opened since this device last showed the campaign list (#592): their cards play the unlock once (the
 * lock goes, the blur lifts; finishing the Tutorial opens every other campaign at once, each card playing it as it comes in view).
 * A campaign open from the start (the first) never plays it. Read once per mount; the
 * effect then records them, so the next visit shows them open at once.
 */
export function useCampaignUnlocks(campaigns: readonly StoryCampaign[], progress: StoryProgress): readonly number[] {
  const store = deviceStore(useDataSources());
  const [fresh] = useState(() => {
    const shown = readShown(store);
    return campaigns.filter((c) => campaignRequirement(campaigns, c).needed > 0 && campaignUnlocked(progress, campaigns, c) && !shown.has(c.id)).map((c) => c.id);
  });
  useEffect(() => {
    if (fresh.length === 0) return;
    const shown = readShown(store);
    for (const id of fresh) shown.add(id);
    try {
      store()?.setItem(UNLOCKS_KEY, JSON.stringify([...shown].sort((a, b) => a - b)));
    } catch {
      // Storage off: the page's memory keeps it.
    }
  }, [fresh, store]);
  return fresh;
}

/** Where the device keeps the levels whose deck it has presented (#593): their `campaign-level` keys, as a JSON array. */
export const PRESENTED_KEY = "paved:story-decks:v1";

/** The keys presented per store when the browser refuses storage: the presentation then shows once per page. */
const presentedHere = new WeakMap<() => KeyValueStore | null, Set<string>>();

function readPresented(store: () => KeyValueStore | null): Set<string> {
  const memory = presentedHere.get(store) ?? new Set<string>();
  presentedHere.set(store, memory);
  try {
    const raw = store()?.getItem(PRESENTED_KEY);
    const keys: unknown = raw ? JSON.parse(raw) : [];
    if (Array.isArray(keys)) for (const key of keys) if (typeof key === "string") memory.add(key);
  } catch {
    // A refused or broken read: what this page has presented stands.
  }
  return memory;
}

/**
 * Whether this device has presented the deck of a level (#593): read once per mount, so a level opens on its presentation
 * the first time only; `markPresented` records it (a replay, or the next visit, goes straight to the board).
 */
export function useDeckPresented(campaignId: number, levelIndex: number): { presented: boolean; markPresented: () => void } {
  const store = deviceStore(useDataSources());
  const key = `${campaignId}-${levelIndex}`;
  const [presented] = useState(() => readPresented(store).has(key));
  const markPresented = useCallback(() => {
    const shown = readPresented(store);
    if (shown.has(key)) return;
    shown.add(key);
    try {
      store()?.setItem(PRESENTED_KEY, JSON.stringify([...shown]));
    } catch {
      // Storage off: the page's memory keeps it.
    }
  }, [store, key]);
  return { presented, markPresented };
}

/** A run of `level`, one per mounted level page: its engine kept between moves, `restart` starts the level again. */
export function useStoryRun(campaign: StoryCampaign, level: StoryLevel): { run: StoryRun; snapshot: StorySnapshot } {
  const [run] = useState(() => new StoryRun(campaign, level));
  const subscribe = useCallback((listener: () => void) => run.subscribe(listener), [run]);
  const snapshot = useSyncExternalStore(subscribe, () => run.snapshot, () => run.snapshot);
  return { run, snapshot };
}

/** The task the claim credits: `TUTORIAL_FINISHED` (quests.md), which completes First Stone. */
export const TUTORIAL_TASK = 10;

/**
 * The outcome of one `Missions.claim_tutorial()`. The call is idempotent (D-21, P-49): the first emits
 * `AchievementProgressed { task 10 }`, a later one nothing, so the receipt tells them apart.
 */
export function claimOutcome(result: WriteResult): "claimed" | "already-claimed" {
  const credited = result.events.some((e) => e.name === "AchievementProgressed" && Number(e.fields.taskId) === TUTORIAL_TASK);
  return credited ? "claimed" : "already-claimed";
}

/** `Missions.tutorial_claimed(player)`: a claim made before needs no transaction. Disabled without a player. */
export function useTutorialClaimed(playerId: string | null): UseQueryResult<boolean> {
  const { views } = useDataSources();
  return useQuery({
    queryKey: queryKeys.chain.tutorialClaimed(playerId ?? "0x0"),
    queryFn: () => views.tutorialClaimed(playerId as string),
    enabled: playerId !== null,
  });
}

/**
 * First Stone (D-21), claimed with the signer's `claimTutorial` once Tutorial level 1 is finished (#546). Without a signer
 * it is refused before anything is sent (the page offers Connect instead). A claim sets the claimed read.
 */
export function useTutorialClaim() {
  const { signer = null } = useDataSources();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async () => {
      if (!signer) throw new Error("Connect a wallet to claim First Stone.");
      return { address: signer.address, outcome: claimOutcome(await signer.claimTutorial()) };
    },
    onSuccess: ({ address }) => queryClient.setQueryData(queryKeys.chain.tutorialClaimed(address), true),
  });
}
