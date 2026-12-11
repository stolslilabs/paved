import { EXPEDITION_BAG_SIZE, IndexerError, ViewError, bagPlans, cardsOf, type wire } from "@paved/chain";
import {
  CENTER,
  EXPEDITION_MAPS,
  EXPEDITION_TIERS,
  Expedition,
  PlanType,
  expeditionNextTier,
  expeditionSeasonOf,
  expeditionTierOf,
  type ExpeditionEntry,
} from "@paved/game-core";
import type { ExpeditionBoardRecord, ExpeditionBoardState, ExpeditionResult, ExpeditionSource } from "../expedition-source";
import { noGame, type PlayChain } from "./play";

// The Expedition on chain (#1329): `Voyage`'s boards, and their history from the Rust indexer (`/v1/expedition/weeks/*`). The device
// plays a board on game-core's `Expedition` as the mock's (`ExpeditionGame`), but the cards are the chain's: each day's draw is a VRF
// pick among the week's bag. So a board's record carries the order the chain drew the cards in (`order`, game-core's scripted draw)
// and the week's bag (`bag`), and its log names each card by its place in that order: replayed, it is the chain's board. Here each
// draw's cards are those its hand gained, then as many stand-ins as it lost (never held, so never read), the bag's rest padding the
// order to its 42 cards (`toCome`). A move sent names the chain's card of that place again.

const PLANS = Object.values(PlanType);
const DAY_S = 86_400;
/** A place of the order whose card the chain did not say (a card lost to a full hand, or still to come): never in hand. */
const UNKNOWN = -1;

/** The objectives' bits (`ExpeditionOwn.done`): bit `i` is the map's objective `i` (the crossroads, the ruin, the villages, the landmark). */
const doneBit = (done: number, i: number): boolean => ((done >> i) & 1) === 1;

/** A board replayed from the chain's draws and moves: its record, its engine, the chain's card of each place of its order, its moves. */
interface Replica {
  record: ExpeditionBoardRecord;
  engine: Expedition;
  cards: number[];
  moves: number;
}

/** A draw the indexer may not have yet: one `open` sent, from its receipt. */
interface Drawn {
  day: number;
  hand: bigint;
  lost: number;
}

/** A move the indexer may not have yet: one `play` sent and landed, its number `n` on the board (1 the first). */
interface Moved {
  n: number;
  card: number;
  orientation: number;
  x: number;
  y: number;
}

/**
 * What this device sent to a board and the indexer may not have yet, in the order sent: each landed write, kept until the indexer
 * answers with it (a draw by its day, a move by its number). So a board read while the indexer lags is the chain's, not the indexer's.
 */
type Sent = ({ draw: Drawn } | { move: Moved })[];

const keyOf = (week: number, player: string): string => `${week}:${BigInt(player).toString(16)}`;

/**
 * The replica of a board from its draws and moves (the indexer's, in block order: a draw before a move of its block, as a move needs
 * its day drawn), `extra` a draw it has not indexed yet. Throws on a week compacted below the indexer's floor (its draws are gone).
 */
function replicaOf(week: number, player: string, answer: Pick<wire.ExpeditionBoardAnswer, "compacted" | "draws" | "moves">, bag: number[], endsAt: number, sent: Sent): Replica {
  if (answer.compacted) throw new Error("Expedition: this week's board is no longer kept in full");
  type Event = { block: number; draw: wire.ExpeditionDraw } | { block: number; move: Pick<wire.ExpeditionMove, "n" | "card" | "orientation" | "x" | "y"> };
  const events: Event[] = [...answer.draws.map((draw) => ({ block: draw.block, draw })), ...answer.moves.map((move) => ({ block: move.block, move }))];
  events.sort((a, b) => a.block - b.block || ("draw" in a ? 0 : 1) - ("draw" in b ? 0 : 1));
  // Then what this device sent that the indexer has not answered with yet, in the order sent (after every indexed event: it came later).
  const days = new Set(answer.draws.map((d) => d.day));
  const indexedMoves = answer.moves.reduce((n, m) => Math.max(n, m.n), 0);
  for (const step of sent) {
    if ("draw" in step) {
      const { day, hand, lost } = step.draw;
      if (!days.has(day)) events.push({ block: Number.MAX_SAFE_INTEGER, draw: { day, hand: Number(hand), drawn: 0, lost, block: 0 } });
    } else if (step.move.n > indexedMoves) events.push({ block: Number.MAX_SAFE_INTEGER, move: step.move });
  }

  const order: number[] = [];
  const cards: number[] = [];
  const placeOf = new Map<number, number>();
  const held = new Set<number>();
  const log: ExpeditionEntry[] = [];
  let moves = 0;
  const stand = bag[0] ?? 0;
  for (const event of events) {
    if ("draw" in event) {
      const { draw } = event;
      const fresh = cardsOf(BigInt(draw.hand)).filter((c) => !held.has(c));
      for (const c of fresh) {
        placeOf.set(c, order.length);
        cards.push(c);
        order.push(bag[c] ?? stand);
        held.add(c);
      }
      for (let n = 0; n < draw.lost; n++) {
        cards.push(UNKNOWN);
        order.push(stand);
      }
      log.push({ k: "draw", day: draw.day });
    } else {
      const { move } = event;
      const place = placeOf.get(move.card);
      if (place === undefined) throw new Error(`Expedition: move ${move.n} lays card ${move.card}, never drawn`);
      moves += 1;
      held.delete(move.card);
      log.push(move.orientation === 0 ? { k: "discard", card: place } : { k: "build", card: place, o: move.orientation, x: move.x - CENTER, y: move.y - CENTER });
    }
  }
  while (order.length < EXPEDITION_BAG_SIZE) {
    cards.push(UNKNOWN);
    order.push(stand);
  }
  const record: ExpeditionBoardRecord = { week, player, seed: "0x0", log, endsAt, order, bag };
  return { record, engine: replayed(week, log, order), cards, moves };
}

/** The board of `log` on the chain's `order` (the seed then unused). */
const replayed = (week: number, log: readonly ExpeditionEntry[], order: readonly number[]): Expedition =>
  Expedition.replay(
    week,
    0n,
    log,
    order.map((code) => PLANS[code]!),
  );

/** A replica's state as the week's page shows it (the mock's `boardStateOf`). */
function boardStateOf(engine: Expedition, day: number): ExpeditionBoardState {
  return {
    score: engine.score,
    boardScore: engine.boardScore,
    bonus: engine.bonus,
    hand: engine.hand.length,
    laid: engine.laid,
    toCome: engine.toCome,
    due: engine.due(day),
    objectives: engine.objectives(),
    days: engine.days.map((d) => ({ ...d })),
    tier: expeditionTierOf(engine.score),
    next: expeditionNextTier(engine.score),
  };
}

/** A finished week's result from the indexer's: the total and objectives the chain counted, the shares of the week's explorers. */
function resultOf(a: wire.ExpeditionWeekAnswer, claimed: boolean): ExpeditionResult | null {
  const own = a.own;
  if (!own) return null;
  const season = expeditionSeasonOf(a.week);
  const map = EXPEDITION_MAPS[season];
  const bonus = map.objectives.reduce((sum, o, i) => sum + (doneBit(own.done, i) ? o.bonus : 0), 0);
  const tier = own.tier > 0 ? (EXPEDITION_TIERS[own.tier - 1] ?? null) : null;
  return {
    week: a.week,
    season,
    map: map.name,
    score: own.total,
    boardScore: own.total - bonus,
    bonus,
    tier,
    landmarks: map.objectives.map((o, i) => ({ id: o.id, title: o.title, done: doneBit(own.done, i), share: a.explorers > 0 ? (a.objectives[i] ?? 0) / a.explorers : 0 })),
    explorers: a.explorers,
    cobbles: own.claim?.cobbles ?? own.cobbles,
    claimed: claimed || own.claim !== null,
  };
}

/** Null for the indexer's 404 of a board when this device sent its draws (`opened`), else the error again ("try again" for a 404). */
function notIndexed(error: unknown, opened: boolean): null {
  if (!(error instanceof IndexerError) || error.kind !== "not-found") throw error;
  if (opened) return null;
  throw new ViewError("not-available", "Expedition: the board is not indexed yet, try again");
}

export function chainExpedition(chain: PlayChain): ExpeditionSource {
  const { voyage } = chain.views;
  /** Each board's chain card by place, as last built: a move names a place, the contract a card. */
  const placed = new Map<string, number[]>();
  /** Each board's draws and moves sent from this device, until the indexer has them (`Sent`). */
  const journal = new Map<string, Sent>();
  /** Each board's moves as last replayed, then counted on with each move sent: the number of the next. */
  const movesOf = new Map<string, number>();
  const sentTo = (key: string): Sent => journal.get(key) ?? journal.set(key, []).get(key)!;

  /** The week now: its number, today (0 Monday) and its end (Sunday 24:00, from today: the week is seven days). */
  const today = async () => {
    const now = await chain.now();
    const clock = await voyage.clock(now);
    return { week: clock.period, day: clock.day, endsAt: (Math.floor(now / DAY_S) + 7 - clock.day) * DAY_S };
  };

  const replicaFor = async (week: number, player: string, endsAt: number): Promise<Replica> => {
    const view = await voyage.board(player, week);
    if (view.gameId === 0) throw noGame("Expedition");
    const key = keyOf(week, player);
    const sent = journal.get(key) ?? [];
    const [indexed, bag] = await Promise.all([
      chain
        .indexer()
        .expeditionBoard(week, player)
        .catch((error: unknown) => notIndexed(error, sent.some((s) => "draw" in s))),
      voyage.bag(week),
    ]);
    // A board the indexer has not indexed yet (its route's 404) that this device opened: the week's first open, its draws and moves
    // the receipts'. Without them the board cannot be built here: read again once the indexer has it.
    const answer = indexed ?? { compacted: false, draws: [], moves: [] };
    const replica = replicaOf(week, player, answer, bagPlans(bag, EXPEDITION_BAG_SIZE), endsAt, sent);
    // What the indexer answers with is no longer kept here.
    if (indexed) {
      const days = new Set(indexed.draws.map((d) => d.day));
      const indexedMoves = indexed.moves.reduce((n, m) => Math.max(n, m.n), 0);
      journal.set(key, sent.filter((step) => ("draw" in step ? !days.has(step.draw.day) : step.move.n > indexedMoves)));
    }
    placed.set(key, replica.cards);
    movesOf.set(key, replica.moves);
    return replica;
  };

  return {
    async state(viewer) {
      const t = await today();
      const season = expeditionSeasonOf(t.week);
      // The viewer's level is `Account`'s, not read here: null leaves the claim to the contract (refused `level` under 3).
      const base = { week: t.week, season, map: EXPEDITION_MAPS[season].name, day: t.day, endsAt: t.endsAt, level: null };
      if (viewer === null) return { ...base, board: null, result: null };
      const [view, last] = await Promise.all([voyage.board(viewer, t.week), voyage.board(viewer, t.week - 1)]);
      const board = view.gameId === 0 ? null : boardStateOf((await replicaFor(t.week, viewer, t.endsAt)).engine, t.day);
      const result = last.gameId === 0 ? null : resultOf(await chain.indexer().expeditionWeek(t.week - 1, viewer), last.claimed);
      return { ...base, board, result };
    },

    async board(player) {
      const t = await today();
      return (await replicaFor(t.week, player, t.endsAt)).record;
    },

    async open() {
      const t = await today();
      const writes = chain.writes().voyage;
      const { hand, lost } = await writes.open(t.week, t.day);
      sentTo(keyOf(t.week, writes.player)).push({ draw: { day: t.day, hand, lost } });
      return (await replicaFor(t.week, writes.player, t.endsAt)).record;
    },

    async play(_player, week, move) {
      const writes = chain.writes().voyage;
      const key = keyOf(week, writes.player);
      let card = placed.get(key)?.[move.card];
      if (card === undefined || card === UNKNOWN) card = (await replicaFor(week, writes.player, 0)).cards[move.card];
      if (card === undefined || card === UNKNOWN) throw new Error("Expedition: that card is not in your hand");
      if (movesOf.get(key) === undefined) await replicaFor(week, writes.player, 0);
      const [orientation, x, y] = move.k === "build" ? [move.o, CENTER + move.x, CENTER + move.y] : [0, 0, 0];
      await writes.play(card, orientation, x, y);
      // Landed: kept until the indexer has it, so a board read before then holds it (its card spent, its tile laid).
      const n = (movesOf.get(key) ?? 0) + 1;
      movesOf.set(key, n);
      sentTo(key).push({ move: { n, card, orientation, x, y } });
    },

    async claim(_player, week) {
      const { cobbles } = await chain.writes().voyage.claim(week);
      return { cobbles };
    },
  };
}
