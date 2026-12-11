import type { Codecs } from "./abis";
import type { DecodedEvent } from "./codec";
import { ContractReader, ContractWriter, SCHEDULE_KIND, clockAt, eventOf, hex, int, list, struct, type Clock, type Refusals } from "./contract";
import type { Deployment } from "./deployment";
import type { CallProvider } from "./views";
import type { PavedWriter, WriteResult } from "./writer";

// `Colossus` (#1199, `docs/architecture/colossus.md`): the weekly collective site. Anyone opens the week's site (a VRF draw of its
// seed and size) and raises each of its boards (the heart, board 0, and the districts); every builder receives three cards a day
// and lays them in the boards' holes; the stones a tile sets fill the gauge, whose tiers and the week's top ten are claimed.

/** A week's site (`site`): opened, its rings, the stones set, the builders, the tiers reached (a bitmap), the boards raised. */
export interface ColossusSite {
  opened: boolean;
  rings: number;
  stones: number;
  builders: number;
  tiers: number;
  raised: number;
}

/** A board's counters (`board`). */
export interface ColossusBoardCounters {
  raised: boolean;
  holes: number;
  stones: number;
}

/** A builder's week (`builder`): the cards used (a bitmap), the tiles and stones, the last tile's time, the claims. */
export interface ColossusBuilder {
  used: number;
  tiles: number;
  stones: number;
  at: number;
  claimed: number;
  topClaimed: boolean;
  inTop: boolean;
}

/** A place of the top ten (`top`). */
export interface ColossusPlace {
  player: string;
  stones: number;
  at: number;
}

/** A board's cell code (`cells`): 0 a hole, `0x7f` sealed, else `4 (plan - 1) + orientation`, plus `0x80` for a stone. */
export const COLOSSUS_CELL = { hole: 0, sealed: 0x7f, stone: 0x80 } as const;

/** A cell's tile: its plan and orientation (1 North to 4 West), whether a stone; null for a hole or a sealed cell. */
export function colossusCell(code: number): { plan: number; orientation: number; stone: boolean } | null {
  if (code === COLOSSUS_CELL.hole || code === COLOSSUS_CELL.sealed) return null;
  const tile = code & 0x7f;
  return { plan: Math.floor((tile - 1) / 4) + 1, orientation: ((tile - 1) % 4) + 1, stone: (code & COLOSSUS_CELL.stone) !== 0 };
}

export class ColossusViews extends ContractReader {
  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs) {
    super("Colossus", provider, deployment, codecs);
  }

  clock(now: number): Promise<Clock> {
    return clockAt(this, SCHEDULE_KIND.colossus, now);
  }

  async site(period: number): Promise<ColossusSite> {
    const s = struct(await this.read("site", [period]));
    return { opened: s.opened === true, rings: int(s.rings), stones: int(s.stones), builders: int(s.builders), tiers: int(s.tiers), raised: int(s.raised) };
  }

  async seed(period: number): Promise<string> {
    return hex(await this.read("seed", [period]));
  }

  async board(period: number, board: number): Promise<ColossusBoardCounters> {
    const s = struct(await this.read("board", [period, board]));
    return { raised: s.raised === true, holes: int(s.holes), stones: int(s.stones) };
  }

  /** A board's cells, rows from the south, west to east (`colossusCell` reads each). */
  async cells(period: number, board: number): Promise<number[]> {
    return list(await this.read("cells", [period, board])).map(int);
  }

  async builder(player: string, period: number): Promise<ColossusBuilder> {
    const s = struct(await this.read("builder", [player, period]));
    return {
      used: int(s.used),
      tiles: int(s.tiles),
      stones: int(s.stones),
      at: int(s.at),
      claimed: int(s.claimed),
      topClaimed: s.topClaimed === true,
      inTop: s.inTop === true,
    };
  }

  async top(period: number): Promise<ColossusPlace[]> {
    return list(await this.read("top", [period])).map((p) => {
      const s = struct(p);
      return { player: hex(s.player), stones: int(s.stones), at: int(s.at) };
    });
  }

  /** The plans of the three cards `player` receives on `day` (empty before the site opens). */
  async hand(player: string, period: number, day: number): Promise<number[]> {
    return list(await this.read("hand", [player, period, day])).map(int);
  }

  async drawSalt(period: number): Promise<string> {
    return hex(await this.read("draw_salt", [period]));
  }
}

export type ColossusRefusal =
  | "closed"
  | "wrong-period"
  | "opened"
  | "not-opened"
  | "no-board"
  | "raised"
  | "not-raised"
  | "heart-closed"
  | "complete"
  | "not-in-hand"
  | "not-a-hole"
  | "no-neighbors"
  | "cannot-place"
  | "dead-hole"
  | "dead-pair"
  | "no-tiling"
  | "not-over"
  | "nothing";

export const COLOSSUS_REFUSALS: Refusals<ColossusRefusal> = {
  closed: { revert: "Colossus: closed", text: "This week's Colossus is closed." },
  "wrong-period": { revert: "Colossus: wrong period", text: "That is not this week's Colossus." },
  opened: { revert: "Colossus: opened", text: "This week's site is open already." },
  "not-opened": { revert: "Colossus: not opened", text: "This week's site is not open yet." },
  "no-board": { revert: "Colossus: no such board", text: "The site has no such board." },
  raised: { revert: "Colossus: raised", text: "That board is raised already." },
  "not-raised": { revert: "Colossus: not raised", text: "The site's boards are not all raised yet." },
  "heart-closed": { revert: "Colossus: heart not open", text: "The heart opens when the gauge reaches 50%." },
  complete: { revert: "Colossus: complete", text: "The Colossus is complete." },
  "not-in-hand": { revert: "Colossus: not in hand", text: "That card is not in your hand." },
  "not-a-hole": { revert: "Colossus: not a hole", text: "That cell is not a hole." },
  "no-neighbors": { revert: "Tile: no neighbors", text: "Lay the tile next to another." },
  "cannot-place": { revert: "Tile: cannot place", text: "The tile's edges do not match there." },
  "dead-hole": { revert: "Colossus: hole no tile fits", text: "That would leave a hole no tile fits." },
  "dead-pair": { revert: "Colossus: pair no tiles fit", text: "That would leave two holes no tiles fit." },
  "no-tiling": { revert: "Colossus: no tile fits", text: "No tile fits there." },
  "not-over": { revert: "Colossus: week not over", text: "The week is not over yet." },
  nothing: { revert: "Colossus: nothing to claim", text: "Nothing to claim." },
};

export class ColossusWrites extends ContractWriter<ColossusRefusal> {
  readonly views: ColossusViews;

  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">) {
    super("Colossus", provider, deployment, codecs, writer, COLOSSUS_REFUSALS);
    this.views = new ColossusViews(provider, deployment, codecs);
  }

  /** Opens the week's site: anyone, once, its draw requested first (`draw_salt(period)`). */
  open(period: number): Promise<WriteResult> {
    return this.send(() => [this.call("open", [period])], () => this.views.drawSalt(period));
  }

  /** Raises a board of the week's site (0 the heart): anyone, once. */
  raise(period: number, board: number): Promise<WriteResult> {
    return this.send(() => [this.call("raise", [period, board])]);
  }

  /** Raises several boards of the week's site in one transaction (`raise` once each): a place asks every board raised. */
  raiseAll(period: number, boards: readonly number[]): Promise<WriteResult> {
    return this.send(() => boards.map((board) => this.call("raise", [period, board])));
  }

  /** Lays card `card` (`3 d + s`) of the hand with `orientation` (1 to 4) at `(x, y)` of `board`. Returns the stones set. */
  async place(board: number, card: number, orientation: number, x: number, y: number): Promise<WriteResult & { stones: number; gauge: number }> {
    const result = await this.send(() => [this.call("place", [board, card, orientation, x, y])]);
    const placed = eventOf(result.events, "TilePlaced");
    return { ...result, stones: int(placed?.fields.stones), gauge: int(placed?.fields.gauge) };
  }

  /** The tiers and the top ten's Cobbles of `periods`. */
  async claim(periods: readonly number[]): Promise<WriteResult & { cobbles: number }> {
    const result = await this.send(() => [this.call("claim", [periods])]);
    return { ...result, cobbles: result.events.filter((e) => e.name === "ColossusClaimed").reduce((sum, e) => sum + int(e.fields.cobbles), 0) };
  }
}

export function tilePlacedOf(events: readonly DecodedEvent[]): { board: number; stones: number; gauge: number; sealed: number[] } | null {
  const e = eventOf(events, "TilePlaced");
  return e ? { board: int(e.fields.board), stones: int(e.fields.stones), gauge: int(e.fields.gauge), sealed: list(e.fields.sealed ?? []).map(int) } : null;
}

/** The boards of a site of `rings` rings: the heart (board 0) and its districts (`colossus::rules::districts`: every lot but the heart's four). */
export function colossusBoardCount(rings: number): number {
  const lots = 2 * rings + 2;
  return lots * lots - 4 + 1;
}
