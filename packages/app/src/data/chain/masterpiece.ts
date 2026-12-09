import { IndexerError, MASTERPIECE_DAY_CARDS, bagPlans, masterpieceHand, type MasterpieceBoard, type MasterpieceViews, type wire } from "@paved/chain";
import {
  CENTER,
  MASTERPIECE_DAYS,
  MASTERPIECE_TIERS,
  MASTERPIECE_TILES,
  Masterpiece,
  PlanType,
  masterpieceChainPick,
  masterpieceEndsAt,
  type MasterpieceEntry,
  type MasterpieceKind,
  type MasterpieceSeason,
  type MasterpieceTier,
} from "@paved/game-core";
import {
  MASTERPIECE_TOP,
  type MasterpieceBoardRecord,
  type MasterpieceBoardState,
  type MasterpieceRecord,
  type MasterpieceResult,
  type MasterpieceRow,
  type MasterpieceSource,
  type MasterpieceState,
} from "../masterpiece-source";
import { noGame, type PlayChain } from "./play";

// The Masterpiece on chain (#1329): `Masterpiece`'s boards and calendar from its views, the week's counts, ranking, bars and history
// from the Rust indexer (`/v1/masterpiece/weeks/*`). The device plays a board on game-core's `Masterpiece` as the mock's
// (`MasterpieceGame`), but the order it draws its cards in is the chain's: a VRF pick at each pick, which the client cannot know
// ahead. So a board's record carries the order as far as the chain has fixed it (`order`): the plans of the cards played (the
// indexer's moves), the card in hand, then the picks the board will make among its days opened until its next open (game-core's
// `masterpieceChainPick` on the board's `gone`, `last` and `seed`). Each move answers that order again from the new card in hand.
//
// The chain asks a board to open each day before it plays (`open`, a VRF draw that also deals the day's cards): a move sent on a day
// not opened yet opens it first (the card in hand stays). A board with no card in hand and today not opened has nothing to play
// until it opens: the state then shows no board, so that the week's page offers to open it (`open`).

const PLANS = Object.values(PlanType);
const SEASONS: readonly MasterpieceSeason[] = ["winter", "spring", "summer", "autumn"];
/** The week's kind by the engine's category the indexer names (`rules::kind_of`). */
const KINDS: Record<number, MasterpieceKind> = { 3: "city", 2: "road", 5: "wonder", 1: "forest" };
/** The finished weeks the Hall reads, as the mock's: two of each kind. */
const HALL_WEEKS = 8;
/** What a reader of the ranking calls a builder with no name. */
const NO_NAME = "A builder";

const seasonOf = (season: number): MasterpieceSeason => SEASONS[season] ?? "winter";
const kindOf = (kind: number): MasterpieceKind => KINDS[kind] ?? "city";
/** A tier by the chain's number (5 the top 1 % to 1 every counted board); null for 0 (not counted). */
const tierOf = (tier: number): MasterpieceTier | null => (tier >= 1 && tier <= MASTERPIECE_TIERS.length ? MASTERPIECE_TIERS[MASTERPIECE_TIERS.length - tier]! : null);
const same = (a: string, b: string | null): boolean => b !== null && BigInt(a) === BigInt(b);

/** A read of the indexer that is null where it answers 404 (a week with no data, or a board not indexed). */
async function found<T>(read: Promise<T>): Promise<T | null> {
  try {
    return await read;
  } catch (error) {
    if (error instanceof IndexerError && error.kind === "not-found") return null;
    throw error;
  }
}

/** A board's log from the indexer's moves: orientation 0 a discard, else a build in the starter's coordinates. */
export function logOf(moves: readonly wire.MasterpieceMove[]): MasterpieceEntry[] {
  return moves.map((m) => (m.orientation === 0 ? { k: "discard" } : { k: "build", o: m.orientation, x: m.x - CENTER, y: m.y - CENTER }));
}

/**
 * The plans a board draws from its card in hand on, as far as the chain has fixed them: the card in hand, then the cards its days
 * opened still give, each picked as the contract picks (`masterpiece::rules::next_card`). The picks stop at a pending open (`exact`
 * false: today not opened yet), whose draw gives the board a new seed.
 */
export function upcomingOf(board: MasterpieceBoard, cards: readonly number[][], exact: boolean): number[] {
  const plan = (code: number): number => {
    const { day, card } = masterpieceHand(code)!;
    return cards[day]?.[card] ?? 0;
  };
  if (board.hand === 0) return [];
  const next = [plan(board.hand)];
  if (!exact) return next;
  let gone = board.gone;
  for (let pick = masterpieceChainPick(gone, board.last, BigInt(board.seed)); pick !== null; pick = masterpieceChainPick(gone, board.last, BigInt(board.seed))) {
    next.push(plan(pick + 1));
    gone |= 1n << BigInt(pick);
  }
  return next;
}

/** The twelve cards of each day a board has opened (every board's same), in card order. */
async function dealtOf(views: MasterpieceViews, week: number, last: number): Promise<number[][]> {
  return Promise.all(Array.from({ length: last }, async (_, day) => bagPlans(await views.cards(week, day), MASTERPIECE_DAY_CARDS)));
}

export function chainMasterpiece(chain: PlayChain): MasterpieceSource {
  const views = chain.views.masterpiece;

  /** The current week and today (0 Monday to 6 Sunday) on the contract's calendar. */
  const today = async (): Promise<{ week: number; day: number; now: number }> => {
    const now = await chain.now();
    const clock = await views.clock(now);
    return { week: clock.period, day: Math.min(clock.day, MASTERPIECE_DAYS - 1), now };
  };

  /** The board's moves from the indexer, checked against the view's count (the indexer may not have the last ones yet). */
  const movesOf = async (week: number, player: string, board: MasterpieceBoard): Promise<wire.MasterpieceMove[]> => {
    if (board.moves === 0) return [];
    const answer = await found(chain.indexer().masterpieceBoard(week, player));
    if (answer?.compacted) throw new Error("Masterpiece: this week's board is no longer kept in full");
    if (!answer || answer.moves.length !== board.moves) throw new Error("Masterpiece: the indexer has not caught up with this board yet, try again in a moment");
    return answer.moves;
  };

  /** The player's board of this week as the device replays it. */
  const recordOf = async (player: string): Promise<MasterpieceBoardRecord> => {
    const { week, day } = await today();
    const board = await views.board(player, week);
    if (board.gameId === 0) throw noGame("Masterpiece");
    const [moves, cards] = await Promise.all([movesOf(week, player, board), dealtOf(views, week, board.last)]);
    return {
      week,
      player,
      // The order is the chain's (`order`): the seed draws nothing on the device.
      seed: "0x0",
      log: logOf(moves),
      endsAt: masterpieceEndsAt(week),
      order: [...moves.map((m) => m.plan), ...upcomingOf(board, cards, board.last === day + 1)],
      cards,
    };
  };

  /** The viewer's board on the page of the week: the indexer's masterpiece, place and tier, the engine's prospect and days. */
  const boardStateOf = async (week: number, day: number, kind: MasterpieceKind, viewer: string, own: wire.MasterpieceOwn): Promise<MasterpieceBoardState> => {
    const moves = own.moves === 0 ? [] : ((await found(chain.indexer().masterpieceBoard(week, viewer)))?.moves ?? []);
    // The cards not played yet stand in for themselves: only the count of the week's tiles matters to `waiting` and `toCome`.
    const order = Array.from({ length: MASTERPIECE_TILES }, (_, place) => PLANS[moves[place]?.plan ?? 1]!);
    const engine = Masterpiece.replay(week, 0n, logOf(moves), order);
    return {
      piece: own.size > 0 ? { kind, size: own.size, points: own.points } : null,
      score: own.score,
      discards: own.discards,
      counted: own.counted,
      // The chain keeps no open structure: the engine's, on the board replayed (the indexer's moves).
      prospect: engine.prospect(),
      played: own.moves,
      laid: own.moves - own.discards,
      waiting: engine.waiting(day),
      toCome: engine.toCome(day),
      days: engine.days(),
      place: own.place,
      tier: tierOf(own.tier),
    };
  };

  const rowOf = (entry: wire.MasterpieceEntry, viewer: string | null): MasterpieceRow => ({
    place: entry.place,
    name: entry.name ?? NO_NAME,
    size: entry.size,
    score: entry.score,
    me: same(entry.player_id, viewer),
  });

  const resultOf = (answer: wire.MasterpieceWeekAnswer, viewer: string | null): MasterpieceResult | null => {
    const own = answer.own;
    if (!own) return null;
    return {
      week: answer.week,
      season: seasonOf(answer.season),
      kind: kindOf(answer.kind),
      piece: own.size > 0 ? { kind: kindOf(answer.kind), size: own.size, points: own.points } : null,
      score: own.score,
      discards: own.discards,
      place: own.place,
      builders: answer.builders,
      tier: tierOf(own.tier),
      master: answer.master && rowOf(answer.master, viewer),
      cobbles: own.cobbles,
      claimed: own.claim !== null,
    };
  };

  return {
    async state(viewer) {
      const { week, day } = await today();
      const indexer = chain.indexer();
      const [answer, last, board] = await Promise.all([
        indexer.masterpieceWeek(week, viewer),
        week > 0 && viewer !== null ? found(indexer.masterpieceWeek(week - 1, viewer)) : Promise.resolve(null),
        viewer === null ? Promise.resolve(null) : views.board(viewer, week),
      ]);
      // A board with nothing to play until today's open shows as not opened: the week's page opens it.
      const waitsOpen = board !== null && board.hand === 0 && board.last < day + 1;
      const own = viewer !== null && board !== null && board.gameId !== 0 && !waitsOpen ? answer.own : null;
      return {
        week,
        season: seasonOf(answer.season),
        kind: kindOf(answer.kind),
        day,
        endsAt: masterpieceEndsAt(week),
        builders: answer.builders,
        board: own && viewer !== null ? await boardStateOf(week, day, kindOf(answer.kind), viewer, own) : null,
        result: last && resultOf(last, viewer),
      };
    },

    async ranking(viewer) {
      const { week } = await today();
      const indexer = chain.indexer();
      const pastWeeks = Array.from({ length: HALL_WEEKS }, (_, i) => week - 1 - i).filter((w) => w >= 0);
      const [ranking, answer, past] = await Promise.all([
        indexer.masterpieceRanking(week, { limit: MASTERPIECE_TOP, viewer }),
        indexer.masterpieceWeek(week, viewer),
        Promise.all(pastWeeks.map((w) => found(indexer.masterpieceWeek(w)))),
      ]);
      const top = ranking.entries.map((e) => rowOf(e, viewer));
      const own = ranking.own;
      const me: MasterpieceRow | null =
        own && !top.some((r) => r.me)
          ? // The indexer's place names no builder: the viewer's own name is read apart (the profile), not here.
            { place: own.place, name: NO_NAME, size: answer.own?.size ?? 0, score: own.score, me: true }
          : null;
      const records = new Map<MasterpieceKind, MasterpieceRecord>();
      for (const w of past) {
        if (!w?.master) continue;
        const kind = kindOf(w.kind);
        const held = records.get(kind);
        if (!held || w.master.score > held.score) {
          records.set(kind, { kind, season: seasonOf(w.season), week: w.week, name: w.master.name ?? NO_NAME, size: w.master.size, score: w.master.score, me: same(w.master.player_id, viewer) });
        }
      }
      return {
        week,
        kind: kindOf(ranking.kind),
        builders: ranking.builders,
        top,
        me,
        bars: answer.bars.flatMap((b) => {
          const tier = tierOf(b.tier);
          return tier ? [{ tier, from: b.from }] : [];
        }),
        hall: (["city", "road", "wonder", "forest"] as const).flatMap((kind) => records.get(kind) ?? []),
      };
    },

    board: recordOf,

    async open(player) {
      const { week, day } = await today();
      const board = await views.board(player, week);
      if (board.gameId === 0 || board.last < day + 1) await chain.writes().masterpiece.open(week, day);
      return recordOf(player);
    },

    async play(player, week, move) {
      const current = await today();
      if (week !== current.week || current.now >= masterpieceEndsAt(week)) throw new Error("Masterpiece: the week is over");
      const writes = chain.writes().masterpiece;
      const before = await views.board(player, week);
      // A move on a day not opened yet opens it first: the card in hand stays, the picks after it are drawn again.
      if (before.last < current.day + 1) await writes.open(week, current.day);
      if (move.k === "build") await writes.play(move.o, CENTER + move.x, CENTER + move.y);
      else await writes.play(0, 0, 0);
      const after = await views.board(player, week);
      return { next: upcomingOf(after, await dealtOf(views, week, after.last), true) };
    },

    async claim(_player, week) {
      const { cobbles } = await chain.writes().masterpiece.claim(week);
      return { cobbles };
    },
  };
}
