import type { Codecs } from "./abis";
import type { DecodedEvent } from "./codec";
import { ContractReader, ContractWriter, big, eventOf, eventsOf, hex, int, list, struct, type Refusals } from "./contract";
import type { Deployment } from "./deployment";
import { drawView, type CallProvider, type DrawView } from "./views";
import type { BuildMove, PavedWriter, WriteResult } from "./writer";

// `Trial` (#1193, #1329): the games of the Puzzle and of the weekly events (the Joust's and the Tournament's). A game is started
// in a context (`docs/architecture/puzzle-mode.md`; `paved::trial::context`): the kind, the period (the Puzzle's day, the event's
// week) and the round. Its moves are `Challenge`'s (build, discard, surrender), each draw on the VRF. The Puzzle's prizes are
// claimed here (`IPuzzle.claim`); the events' through their organisers (`tournament.ts`, `guild.ts`).

/** `Trial`'s context kinds (`paved::trial::context`): not the calendar's (`SCHEDULE_KIND`). */
export const TRIAL_KIND = { puzzle: 1, joust: 2, tournament: 3 } as const;

/** A game's context: its kind, its period (the Puzzle's day, the event's week) and its round (the Joust's day, the Tournament's round). */
export interface TrialContext {
  kind: number;
  period: number;
  sub: number;
}

/** The packed word `Trial.start` takes: `kind + period * 2^8 + sub * 2^40`. */
export function trialContext(context: TrialContext): bigint {
  const { kind, period, sub } = context;
  if (![kind, period, sub].every((n) => Number.isInteger(n) && n >= 0)) throw new Error(`Not a Trial context: ${JSON.stringify(context)}`);
  if (kind > 0xff || period > 0xffffffff || sub > 0xff) throw new Error(`Not a Trial context: ${JSON.stringify(context)}`);
  return BigInt(kind) + (BigInt(period) << 8n) + (BigInt(sub) << 40n);
}

/** The context of a packed word. */
export function unpackTrialContext(word: bigint | number | string): TrialContext {
  const w = BigInt(word);
  return { kind: Number(w & 0xffn), period: Number((w >> 8n) & 0xffffffffn), sub: Number((w >> 40n) & 0xffn) };
}

/** The Puzzle's context of a day. */
export const puzzleContext = (day: number): bigint => trialContext({ kind: TRIAL_KIND.puzzle, period: day, sub: 0 });

/** `Trial.game(id)` (the engine's `GameView`): the player, the score, the tile in hand, the counts and the times. */
export interface TrialGame {
  id: number;
  playerId: string;
  seed: string;
  score: number;
  over: boolean;
  tileCount: number;
  placedCount: number;
  discardedCount: number;
  /** The tile in hand: its id and plan (0: none). */
  tileId: number;
  plan: number;
  remainingCount: number;
  deckSize: number;
  startTime: number;
  endTime: number;
  expiresAt: number;
}

/** One tile of `Trial.tiles(game, from, count)`: its status (placed, discarded), plan, orientation (1 North to 4 West) and cell. */
export interface TrialTile {
  id: number;
  status: number;
  plan: number;
  orientation: number;
  x: number;
  y: number;
}

/** A player's best of a Puzzle day (`IPuzzle.best`): zeros for none. */
export interface PuzzleBest {
  score: number;
  time: number;
  order: number;
}

/** A Puzzle day's first place (`IPuzzle.leader`): the player (null: none), the score, its time and order, whether claimed. */
export interface PuzzleLeader {
  player: string | null;
  score: number;
  time: number;
  order: number;
  claimed: boolean;
}

/** The engine's `GameView`, as `Trial`, `Voyage` and `Masterpiece` expose it. */
export const trialGame = (value: unknown): TrialGame => {
  const s = struct(value as never);
  return {
    id: int(s.id),
    playerId: hex(s.playerId),
    seed: hex(s.seed),
    score: int(s.score),
    over: s.over === true,
    tileCount: int(s.tileCount),
    placedCount: int(s.placedCount),
    discardedCount: int(s.discardedCount),
    tileId: int(s.tileId),
    plan: int(s.plan),
    remainingCount: int(s.remainingCount),
    deckSize: int(s.deckSize),
    startTime: int(s.startTime),
    endTime: int(s.endTime),
    expiresAt: int(s.expiresAt),
  };
};

/** Tiles read per `tiles` call. */
export const TILES_PAGE = 64;

/** `Trial`'s views. */
export class TrialViews extends ContractReader {
  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs) {
    super("Trial", provider, deployment, codecs);
  }

  async game(gameId: number): Promise<TrialGame> {
    return trialGame(await this.read("game", [gameId]));
  }

  /** Every tile of a game, read by pages. */
  async tiles(gameId: number): Promise<TrialTile[]> {
    const all: TrialTile[] = [];
    for (let from = 0; ; from += TILES_PAGE) {
      const page = list(await this.read("tiles", [gameId, from, TILES_PAGE])).map((t) => {
        const s = struct(t);
        return { id: int(s.id), status: int(s.status), plan: int(s.plan), orientation: int(s.orientation), x: int(s.x), y: int(s.y) };
      });
      all.push(...page);
      if (page.length < TILES_PAGE) return all;
    }
  }

  /** The deck seed of a context, `0x0` until its first start. */
  async deckSeed(context: bigint): Promise<string> {
    return hex(await this.read("deck_seed", [context]));
  }

  /** What a game's next build or discard draws (#645). */
  async draw(gameId: number): Promise<DrawView> {
    return drawView(struct(await this.read("draw", [gameId])));
  }

  /** The salt of `player`'s next start. */
  async spawnSalt(player: string): Promise<string> {
    return hex(await this.read("spawn_salt", [player]));
  }

  /** The Puzzle's day by the chain's clock. */
  async currentDay(): Promise<number> {
    return int(await this.read("current_day"));
  }

  /** The player's open Puzzle game of today, 0 for none. */
  async openGame(player: string): Promise<number> {
    return int(await this.read("open_game", [player]));
  }

  async best(day: number, player: string): Promise<PuzzleBest> {
    const [score, time, order] = list(await this.read("best", [day, player]));
    return { score: int(score), time: int(time), order: int(order) };
  }

  async leader(day: number): Promise<PuzzleLeader> {
    const [player, score, time, order, claimed] = list(await this.read("leader", [day]));
    return { player: big(player) === 0n ? null : hex(player), score: int(score), time: int(time), order: int(order), claimed: claimed === true };
  }
}

/** `Trial`'s refusals: the Puzzle's, and a move past its context's end. */
export type TrialRefusal = "game-open" | "day-over" | "day-not-open" | "day-not-over" | "not-winner" | "claimed" | "expired" | "unknown-kind";

export const TRIAL_REFUSALS: Refusals<TrialRefusal> = {
  "game-open": { revert: "Puzzle: a game is open", text: "Finish your open game first." },
  "day-over": { revert: "Puzzle: the day is over", text: "This day's Puzzle is over." },
  "day-not-open": { revert: "Puzzle: the day is not open", text: "This day's Puzzle has not started." },
  "day-not-over": { revert: "Puzzle: the day is not over", text: "The day is not over yet: claim it tomorrow." },
  "not-winner": { revert: "Puzzle: not the day's winner", text: "You did not finish first that day." },
  claimed: { revert: "Puzzle: already claimed", text: "That day's prize is already claimed." },
  expired: { revert: "Game: expired", text: "This game's time is over: surrender to close it." },
  "unknown-kind": { revert: "Trial: unknown kind", text: "This game is not one this network runs." },
};

/** `Trial`'s writes of one account. */
export class TrialWrites extends ContractWriter<TrialRefusal> {
  readonly views: TrialViews;

  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">) {
    super("Trial", provider, deployment, codecs, writer, TRIAL_REFUSALS);
    this.views = new TrialViews(provider, deployment, codecs);
  }

  /** `Trial.start(context)`, its draw requested first (`spawn_salt(player)`). The receipt's `TrialStarted` names the game. */
  async start(context: bigint): Promise<WriteResult & { gameId: number }> {
    const result = await this.send(() => [this.call("start", [context])], () => this.views.spawnSalt(this.player));
    const started = trialStartedOf(result.events);
    if (!started) throw new Error("Trial.start: no TrialStarted in the receipt");
    return { ...result, gameId: started.gameId };
  }

  /** Builds the tile in hand; the draw requested first when the move draws (`draw(game).draws`). */
  build(gameId: number, move: BuildMove): Promise<WriteResult> {
    return this.send(() => [this.call("build", [gameId, move.orientation, move.x, move.y])], () => this.nextSalt(gameId));
  }

  discard(gameId: number): Promise<WriteResult> {
    return this.send(() => [this.call("discard", [gameId])], () => this.nextSalt(gameId));
  }

  /** Ends a game; recorded only before its context's end (`TrialOver.recorded`). */
  surrender(gameId: number): Promise<WriteResult> {
    return this.send(() => [this.call("surrender", [gameId])]);
  }

  /** `IPuzzle.claim(days)`: 250 Cobbles for each day the player won (1 to 64 days). */
  async claimPuzzle(days: readonly number[]): Promise<WriteResult & { cobbles: number }> {
    const result = await this.send(() => [this.call("claim", [days])]);
    return { ...result, cobbles: eventsOf(result.events, "PuzzlePrizeClaimed").reduce((sum, e) => sum + int(e.fields.cobbles), 0) };
  }

  private async nextSalt(gameId: number): Promise<string | null> {
    const draw = await this.views.draw(gameId);
    return draw.draws ? draw.salt : null;
  }
}

/** A `TrialStarted` of a receipt: the game, its player, its context and deck seed. */
export function trialStartedOf(events: readonly DecodedEvent[]): { gameId: number; player: string; context: TrialContext; deckSeed: string } | null {
  const e = eventOf(events, "TrialStarted");
  if (!e) return null;
  return { gameId: int(e.fields.gameId), player: hex(e.fields.player), context: unpackTrialContext(big(e.fields.context)), deckSeed: hex(e.fields.deckSeed) };
}

/** A `TrialOver` of a receipt: the game's score, and whether it was recorded (ended before its context's end). */
export function trialOverOf(events: readonly DecodedEvent[]): { gameId: number; score: number; recorded: boolean } | null {
  const e = eventOf(events, "TrialOver");
  return e ? { gameId: int(e.fields.gameId), score: int(e.fields.score), recorded: e.fields.recorded === true } : null;
}
