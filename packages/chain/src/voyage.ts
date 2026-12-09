import type { Codecs } from "./abis";
import type { DecodedEvent } from "./codec";
import { ContractReader, ContractWriter, SCHEDULE_KIND, big, clockAt, eventOf, hex, int, struct, type Clock, type Refusals } from "./contract";
import type { Deployment } from "./deployment";
import { trialGame, type TrialGame } from "./trial";
import type { CallProvider } from "./views";
import type { PavedWriter, WriteResult } from "./writer";

// `Voyage` (#1197, `docs/architecture/expedition.md`): the Expedition's boards. A week's bag of 42 cards is drawn at its first
// open; each day a player opens their board (a VRF draw of the day's rations into their hand of 12 at most), lays or discards
// the cards in hand on the season's map, and claims their tier once the week is over (at level 3).

/** A board's hand (`ration::rules::Hand`): the last day drawn, the cards held (bit `c`: card `c` of the bag) and those gone. */
export interface RationHand {
  last: number;
  hand: bigint;
  gone: bigint;
}

/** A player's board of a week (`board`): the game (0: none), the hand, the total, the objectives and the claim. */
export interface ExpeditionBoard {
  gameId: number;
  hand: RationHand;
  board: number;
  total: number;
  reached: number;
  done: number;
  surround: number;
  claimed: boolean;
}

/** Bits a plan code takes in a packed bag, and cards in its low half (`ration::rules`). */
const PLAN_BITS = 5n;
const LOW_CARDS = 25;

/** The plan code of card `card` of a packed bag (`ration::rules::plan_of`): 5 bits a card, 25 cards a 128-bit half. */
export function bagPlan(bag: string | bigint, card: number): number {
  const word = BigInt(bag);
  const half = card < LOW_CARDS ? word & ((1n << 128n) - 1n) : word >> 128n;
  const at = BigInt(card < LOW_CARDS ? card : card - LOW_CARDS) * PLAN_BITS;
  return Number((half >> at) & 0x1fn);
}

/** The plan codes of a packed bag of `size` cards. */
export const bagPlans = (bag: string | bigint, size: number): number[] => Array.from({ length: size }, (_, card) => bagPlan(bag, card));

/** The cards of a bitmap, lowest first. */
export function cardsOf(bitmap: bigint): number[] {
  const out: number[] = [];
  for (let card = 0; bitmap >> BigInt(card) !== 0n; card++) if ((bitmap >> BigInt(card)) & 1n) out.push(card);
  return out;
}

/** The Expedition's bag: 42 cards. */
export const EXPEDITION_BAG_SIZE = 42;

const rationHand = (value: unknown): RationHand => {
  const s = struct(value as never);
  return { last: int(s.last), hand: big(s.hand), gone: big(s.gone) };
};

export class VoyageViews extends ContractReader {
  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs) {
    super("Voyage", provider, deployment, codecs);
  }

  /** The Expedition's calendar at `now` (seconds). */
  clock(now: number): Promise<Clock> {
    return clockAt(this, SCHEDULE_KIND.expedition, now);
  }

  async board(player: string, period: number): Promise<ExpeditionBoard> {
    const s = struct(await this.read("board", [player, period]));
    return {
      gameId: int(s.gameId),
      hand: rationHand(s.hand),
      board: int(s.board),
      total: int(s.total),
      reached: int(s.reached),
      done: int(s.done),
      surround: int(s.surround),
      claimed: s.claimed === true,
    };
  }

  /** The week's packed bag, `0x0` before its first draw (`bagPlans` unpacks it). */
  async bag(period: number): Promise<string> {
    return hex(await this.read("bag", [period]));
  }

  async drawSalt(player: string, period: number, day: number): Promise<string> {
    return hex(await this.read("draw_salt", [player, period, day]));
  }

  /** The board's engine game (`IGameView.game`). */
  async game(gameId: number): Promise<TrialGame> {
    return trialGame(await this.read("game", [gameId]));
  }
}

export type VoyageRefusal = "closed" | "wrong-period" | "drawn" | "draw-first" | "no-board" | "off-map" | "off-trail" | "not-in-hand" | "not-over" | "no-tier" | "claimed" | "level";

export const VOYAGE_REFUSALS: Refusals<VoyageRefusal> = {
  closed: { revert: "Expedition: closed", text: "This week's Expedition is closed." },
  "wrong-period": { revert: "Expedition: not this week", text: "That is not this week's Expedition." },
  drawn: { revert: "Expedition: day drawn", text: "You drew today's cards already." },
  "draw-first": { revert: "Expedition: draw first", text: "Draw today's cards first." },
  "no-board": { revert: "Expedition: no board", text: "You have no board this week." },
  "off-map": { revert: "Expedition: off the map", text: "That cell is off the map." },
  "off-trail": { revert: "Expedition: not on the trail", text: "Lay the tile next to your trail." },
  "not-in-hand": { revert: "Ration: not in hand", text: "That card is not in your hand." },
  "not-over": { revert: "Expedition: week not over", text: "The week is not over yet." },
  "no-tier": { revert: "Expedition: no tier reached", text: "Your board reached no tier this week." },
  claimed: { revert: "Expedition: already claimed", text: "You claimed this week already." },
  level: { revert: "Purse: level too low", text: "The Expedition's tiers are paid from level 3." },
};

export class VoyageWrites extends ContractWriter<VoyageRefusal> {
  readonly views: VoyageViews;

  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">) {
    super("Voyage", provider, deployment, codecs, writer, VOYAGE_REFUSALS);
    this.views = new VoyageViews(provider, deployment, codecs);
  }

  /** Today's draw of the player's board of `period` (`day`: today in the week), its draw requested first. */
  async open(period: number, day: number): Promise<WriteResult & { hand: bigint; drawn: number; lost: number }> {
    const result = await this.send(() => [this.call("open", [period])], () => this.views.drawSalt(this.player, period, day));
    const drawn = eventOf(result.events, "ExpeditionDrawn");
    return { ...result, hand: big(drawn?.fields.hand), drawn: int(drawn?.fields.drawn), lost: int(drawn?.fields.lost) };
  }

  /** Card `card` of the hand laid with `orientation` (1 North to 4 West) at `(x, y)`, or discarded (`orientation` 0). */
  async play(card: number, orientation: number, x: number, y: number): Promise<WriteResult & { total: number }> {
    const result = await this.send(() => [this.call("play", [card, orientation, x, y])]);
    return { ...result, total: int(eventOf(result.events, "ExpeditionPlayed")?.fields.total) };
  }

  /** The tier of a week that is over. */
  async claim(period: number): Promise<WriteResult & { tier: number; cobbles: number }> {
    const result = await this.send(() => [this.call("claim", [period])]);
    const claimed = expeditionClaimedOf(result.events);
    return { ...result, tier: claimed?.tier ?? 0, cobbles: claimed?.cobbles ?? 0 };
  }
}

export function expeditionClaimedOf(events: readonly DecodedEvent[]): { period: number; tier: number; cobbles: number } | null {
  const e = eventOf(events, "ExpeditionClaimed");
  return e ? { period: int(e.fields.period), tier: int(e.fields.tier), cobbles: int(e.fields.cobbles) } : null;
}
