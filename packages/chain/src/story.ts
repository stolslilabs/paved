import type { Call } from "./writer";
import type { DecodedEvent } from "./codec";

// Story mode on chain (#1192, `docs/architecture/story-mode.md`): `Story` holds the campaigns, the levels and each player's best
// stars and score; `submit_run(campaign_id, level_index, moves)` replays a whole run in one transaction and grants the stars
// gained their spoils through `Account` (5 XP a new star, the level's chest on its first 3 stars), reported by `RunSubmitted`.

/** One move of a run as `submit_run` takes it (`StoryMove`): a discard, or a build at the chain's coordinates. */
export interface StoryMoveArg {
  discard: boolean;
  /** 1 North to 4 West; 0 for a discard. */
  orientation: number;
  x: number;
  y: number;
}

/** A finished run, as the client records it (game-core's `StorySubmission`). */
export interface StoryRunRequest {
  campaignId: number;
  levelIndex: number;
  moves: readonly StoryMoveArg[];
}

/** A player's stars in a campaign: `stars[l - 1]` those of level `l` (0 to 3), up to the campaign's level count; their sum. */
export interface StoryCampaignProgress {
  stars: number[];
  total: number;
}

/** The reads of `Story`. `RpcGameViews` serves them (`not-configured` without a Story address); the mock does not. */
export interface StoryViews {
  /** `Story.progress(player_id, campaign_id)`, cut to `levels` levels. */
  storyProgress(playerId: string, campaignId: number, levels: number): Promise<StoryCampaignProgress>;
  /** `Story.best_score(player_id, campaign_id, level_id)`: 0 for a level never finished. */
  storyBestScore(playerId: string, campaignId: number, levelId: number): Promise<number>;
}

/** The most levels a campaign holds (`MAX_LEVELS`): 2 bits each in a `u128`. */
export const STORY_MAX_LEVELS = 64;

/** The stars of the first `levels` levels of a progress word (2 bits per level, level 1 lowest), as `stars_at` reads them. */
export function storyStarsOf(word: bigint, levels: number): number[] {
  const out: number[] = [];
  for (let level = 0; level < Math.min(levels, STORY_MAX_LEVELS); level++) out.push(Number((word >> BigInt(2 * level)) & 3n));
  return out;
}

const U32 = 0xffff_ffff;
const hex = (n: number) => `0x${n.toString(16)}`;

/**
 * `Story.submit_run(campaign_id, level_index, moves)` at `story`: the campaign, the level's index and the span of moves, each
 * `(discard, orientation, x, y)`, a discard sent as zeros. Throws on a value the contract could not take.
 */
export function submitRunCall(story: string, run: StoryRunRequest): Call {
  const valid = (n: number, min: number, max: number) => Number.isInteger(n) && n >= min && n <= max;
  if (!valid(run.campaignId, 1, 255) || !valid(run.levelIndex, 1, STORY_MAX_LEVELS)) throw new Error(`Not a Story level: ${run.campaignId}-${run.levelIndex}`);
  if (run.moves.length === 0) throw new Error("A Story run has at least one move");
  const calldata = [hex(run.campaignId), hex(run.levelIndex), hex(run.moves.length)];
  for (const m of run.moves) {
    if (m.discard) {
      calldata.push("0x1", "0x0", "0x0", "0x0");
      continue;
    }
    if (!valid(m.orientation, 1, 4) || !valid(m.x, 0, U32) || !valid(m.y, 0, U32)) throw new Error(`Not a Story move: ${JSON.stringify(m)}`);
    calldata.push("0x0", hex(m.orientation), hex(m.x), hex(m.y));
  }
  return { contractAddress: story, entrypoint: "submit_run", calldata };
}

/** What a run's `RunSubmitted` says: its stars, the stars it gained, and their spoils (the XP, the chest's rank, 0 none). */
export interface StoryRunResult {
  score: number;
  stars: number;
  bestStars: number;
  gained: number;
  xp: number;
  /** 0 none, 1 basic, 2 rare, 3 epic. */
  chest: number;
}

/** The `RunSubmitted` of a `submit_run` receipt; null when it has none. */
export function storyRunOf(events: readonly DecodedEvent[]): StoryRunResult | null {
  const f = events.find((e) => e.name === "RunSubmitted")?.fields;
  if (!f) return null;
  return {
    score: Number(f.score ?? 0),
    stars: Number(f.stars ?? 0),
    bestStars: Number(f.bestStars ?? 0),
    gained: Number(f.gained ?? 0),
    xp: Number(f.xp ?? 0),
    chest: Number(f.chest ?? 0),
  };
}
