import type { Codecs } from "./abis";
import type { DecodedEvent } from "./codec";
import { ContractReader, ContractWriter, SCHEDULE_KIND, big, clockAt, eventOf, hex, int, list, struct, type Clock, type Refusals } from "./contract";
import type { Deployment } from "./deployment";
import { trialGame, type TrialGame } from "./trial";
import type { CallProvider } from "./views";
import type { PavedWriter, WriteResult } from "./writer";

// `Masterpiece` (#1198, `docs/architecture/masterpiece.md`): each week a player builds one board, twelve cards a day drawn in their
// own order (a VRF draw at the day's open), one card in hand at a time, laid or discarded. Its best structure of the week's kind
// is its masterpiece; a counted one (size 8 or more) places in the week's histogram, and its tier is claimed once the week is over.

/** A player's board of a week (`board`). `hand`: the card in hand, `1 + 12 d + c` (card `c` of day `d`), 0 none. */
export interface MasterpieceBoard {
  gameId: number;
  last: number;
  gone: bigint;
  hand: number;
  seed: number;
  moves: number;
  discards: number;
  points: number;
  size: number;
  bucket: number;
  claimed: boolean;
}

/** The cards of a day: twelve. */
export const MASTERPIECE_DAY_CARDS = 12;

/** The day and the card of a hand's code (`1 + 12 d + c`); null for 0. */
export function masterpieceHand(hand: number): { day: number; card: number } | null {
  if (hand <= 0) return null;
  return { day: Math.floor((hand - 1) / MASTERPIECE_DAY_CARDS), card: (hand - 1) % MASTERPIECE_DAY_CARDS };
}

export class MasterpieceViews extends ContractReader {
  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs) {
    super("Masterpiece", provider, deployment, codecs);
  }

  clock(now: number): Promise<Clock> {
    return clockAt(this, SCHEDULE_KIND.masterpiece, now);
  }

  async board(player: string, period: number): Promise<MasterpieceBoard> {
    const s = struct(await this.read("board", [player, period]));
    return {
      gameId: int(s.gameId),
      last: int(s.last),
      gone: big(s.gone),
      hand: int(s.hand),
      seed: int(s.seed),
      moves: int(s.moves),
      discards: int(s.discards),
      points: int(s.points),
      size: int(s.size),
      bucket: int(s.bucket),
      claimed: s.claimed === true,
    };
  }

  /** A day's packed cards (`bagPlans(cards, 12)`), `0x0` before their first draw. */
  async cards(period: number, day: number): Promise<string> {
    return hex(await this.read("cards", [period, day]));
  }

  /** The week's 96 counters, bucket 0 first. */
  async histogram(period: number): Promise<number[]> {
    return list(await this.read("histogram", [period])).map(int);
  }

  async drawSalt(player: string, period: number, day: number): Promise<string> {
    return hex(await this.read("draw_salt", [player, period, day]));
  }

  async game(gameId: number): Promise<TrialGame> {
    return trialGame(await this.read("game", [gameId]));
  }
}

export type MasterpieceRefusal = "closed" | "wrong-period" | "opened" | "open-first" | "no-board" | "no-tile" | "not-over" | "not-counted" | "claimed";

export const MASTERPIECE_REFUSALS: Refusals<MasterpieceRefusal> = {
  closed: { revert: "Masterpiece: closed", text: "This week's Masterpiece is closed." },
  "wrong-period": { revert: "Masterpiece: not this week", text: "That is not this week's Masterpiece." },
  opened: { revert: "Masterpiece: day opened", text: "You opened today's cards already." },
  "open-first": { revert: "Masterpiece: open first", text: "Open today's cards first." },
  "no-board": { revert: "Masterpiece: no board", text: "You have no board this week." },
  "no-tile": { revert: "Masterpiece: no tile in hand", text: "No tile is waiting: come back tomorrow." },
  "not-over": { revert: "Masterpiece: week not over", text: "The week is not over yet." },
  "not-counted": { revert: "Masterpiece: not counted", text: "Your masterpiece was not counted (size 8 or more)." },
  claimed: { revert: "Masterpiece: already claimed", text: "You claimed this week already." },
};

export class MasterpieceWrites extends ContractWriter<MasterpieceRefusal> {
  readonly views: MasterpieceViews;

  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">) {
    super("Masterpiece", provider, deployment, codecs, writer, MASTERPIECE_REFUSALS);
    this.views = new MasterpieceViews(provider, deployment, codecs);
  }

  /** Today's open of the player's board (`day`: today in the week), its draw requested first. Returns the card in hand. */
  async open(period: number, day: number): Promise<WriteResult & { hand: number }> {
    const result = await this.send(() => [this.call("open", [period])], () => this.views.drawSalt(this.player, period, day));
    return { ...result, hand: int(eventOf(result.events, "MasterpieceOpened")?.fields.hand) };
  }

  /** The card in hand laid with `orientation` (1 North to 4 West) at `(x, y)`, or discarded (`orientation` 0). */
  async play(orientation: number, x: number, y: number): Promise<WriteResult & { score: number; hand: number }> {
    const result = await this.send(() => [this.call("play", [orientation, x, y])]);
    const played = eventOf(result.events, "MasterpiecePlayed");
    return { ...result, score: int(played?.fields.score), hand: int(played?.fields.hand) };
  }

  async claim(period: number): Promise<WriteResult & { tier: number; cobbles: number; place: number }> {
    const result = await this.send(() => [this.call("claim", [period])]);
    const claimed = masterpieceClaimedOf(result.events);
    return { ...result, tier: claimed?.tier ?? 0, cobbles: claimed?.cobbles ?? 0, place: claimed?.place ?? 0 };
  }
}

export function masterpieceClaimedOf(events: readonly DecodedEvent[]): { period: number; place: number; counted: number; tier: number; cobbles: number } | null {
  const e = eventOf(events, "MasterpieceClaimed");
  return e ? { period: int(e.fields.period), place: int(e.fields.place), counted: int(e.fields.counted), tier: int(e.fields.tier), cobbles: int(e.fields.cobbles) } : null;
}
