import { describe, expect, it, vi } from "vitest";
import { CENTER, Expedition, OrientationType, PlanType, expeditionChainBag, type ExpeditionEntry } from "@paved/game-core";
import { IndexerError, type EventIndexer, type EventViews, type EventWrites, type wire } from "@paved/chain";
import { chainExpedition } from "../src/data/chain/expedition";
import type { PlayChain } from "../src/data/chain/play";
import { ExpeditionGame } from "../src/data/expedition-game";

// The Expedition on chain (#1329): a board is played on the device as the mock's, its cards the chain's. A fake `Voyage` stands for
// the chain: its own engine (game-core's, as the contract's rules) draws the week's bag in an order of its own (the VRF's picks), and
// the fake indexer logs its draws and moves as the Rust indexer does (chain cards, the contract's coordinates).

const FIRST_MONDAY = 345_600;
const WEEK_S = 604_800;
const DAY = 86_400;
const WEEK = 2_978;
const ME = "0xa11ce";
const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);
const weekStart = FIRST_MONDAY + WEEK * WEEK_S;

/** The week's bag in card order, as plan codes, and packed as `Voyage.bag` answers it (5 bits a card, 25 a 128-bit half). */
const BAG = expeditionChainBag(WEEK, 77n).map((p) => PLANS.indexOf(p));
const PACKED = `0x${BAG.reduce((w, code, c) => w | (BigInt(code) << (c < 25 ? BigInt(5 * c) : 128n + BigInt(5 * (c - 25)))), 0n).toString(16)}`;
/** The chain's picks: the order its draws take the bag's cards in. */
const PICKS = BAG.map((_, k) => (k * 11 + 5) % BAG.length);

const bitmap = (cards: readonly number[]): number => cards.reduce((m, c) => m + 2 ** c, 0);

/** A fake `Voyage` and indexer on one board; `lag` hides the last draw from the indexer (not indexed yet). */
function fakeChain() {
  const truth = new Expedition(WEEK, 0n, PICKS.map((c) => PLANS[BAG[c]!]!));
  const chainCard = (k: number) => PICKS[k]!;
  const draws: wire.ExpeditionDraw[] = [];
  const moves: wire.ExpeditionMove[] = [];
  let block = 10;
  let now = weekStart + 3_600;
  let lag = false;
  /** The indexer has not indexed the board at all yet: its route answers 404. */
  let unindexed = false;
  /** The indexer stopped at this many draws and moves (null: it follows the chain). */
  let frozen: { draws: number; moves: number } | null = null;
  const hand = () => bitmap(truth.hand.map((c) => chainCard(c.card)));
  const voyageWrites = {
    player: ME,
    open: vi.fn(async (_period: number, day: number) => {
      const { drawn, lost } = truth.draw(day);
      draws.push({ day, hand: hand(), drawn, lost, block: block++ });
      return { hand: BigInt(hand()), drawn, lost };
    }),
    play: vi.fn(async (card: number, orientation: number, x: number, y: number) => {
      const k = truth.hand.find((c) => chainCard(c.card) === card)?.card;
      if (k === undefined) throw new Error("Ration: not in hand");
      const entry: ExpeditionEntry = orientation === 0 ? { k: "discard", card: k } : { k: "build", card: k, o: orientation, x: x - CENTER, y: y - CENTER };
      truth.apply(entry);
      moves.push({ n: moves.length + 1, card, plan: BAG[card]!, orientation, x, y, total: truth.score, done: 0, block: block++ });
      return { total: truth.score };
    }),
    claim: vi.fn(async () => ({ tier: 1, cobbles: 25 })),
  };
  const voyage = {
    clock: async (t: number) => ({ period: Math.floor((t - FIRST_MONDAY) / WEEK_S), phase: 0, day: Math.floor(((t - FIRST_MONDAY) % WEEK_S) / DAY), open: true }),
    board: async (_player: string, period: number) =>
      period === WEEK && draws.length > 0
        ? { gameId: 3, hand: { last: truth.lastDay + 1, hand: BigInt(hand()), gone: 0n }, board: 0, total: truth.score, reached: 0, done: 0, surround: 0, claimed: false }
        : period === WEEK - 1
          ? { gameId: 2, hand: { last: 7, hand: 0n, gone: 0n }, board: 0, total: 2_000, reached: 0, done: 5, surround: 0, claimed: false }
          : { gameId: 0, hand: { last: 0, hand: 0n, gone: 0n }, board: 0, total: 0, reached: 0, done: 0, surround: 0, claimed: false },
    bag: async () => PACKED,
  };
  const indexer = {
    expeditionBoard: async (week: number, player: string) => {
      if (unindexed) throw new IndexerError("not-found", "Indexer HTTP 404: board not found");
      return { week, player_id: player, game_id: 3, compacted: false, draws: frozen ? draws.slice(0, frozen.draws) : lag ? draws.slice(0, -1) : [...draws], moves: frozen ? moves.slice(0, frozen.moves) : [...moves], claim: null };
    },
    expeditionWeek: async (week: number) => ({
      week,
      season: 0,
      bag: null,
      explorers: 10,
      objectives: [8, 4, 2, 1],
      tiers: [5, 2, 1, 0],
      claims: 3,
      own: { player_id: ME, game_id: 2, moves: 30, total: 2_000, done: 0b0101, tier: 1, cobbles: 25, claim: null },
    }),
  };
  const play: PlayChain = {
    views: { voyage } as unknown as EventViews,
    writes: () => ({ voyage: voyageWrites }) as unknown as EventWrites,
    indexer: () => indexer as unknown as EventIndexer,
    now: async () => now,
  };
  return {
    truth,
    voyageWrites,
    source: chainExpedition(play),
    /** Moves the chain's clock to `day` of the week. */
    toDay: (day: number) => (now = weekStart + day * DAY + 3_600),
    setLag: (value: boolean) => (lag = value),
    setUnindexed: (value: boolean) => (unindexed = value),
    /** The indexer stops where the chain is now (`true`), or catches up (`false`). */
    freeze: (on: boolean) => (frozen = on ? { draws: draws.length, moves: moves.length } : null),
    /** The chain's own move: the first legal build of its hand, else a discard. */
    chainMove: async () => {
      for (const card of truth.hand) {
        const [p] = truth.legalPlacements(card.plan);
        if (p) return voyageWrites.play(chainCard(card.card), ORIENTATIONS.indexOf(p.orientation), CENTER + p.x, CENTER + p.y);
      }
      return voyageWrites.play(chainCard(truth.hand[0]!.card), 0, 0, 0);
    },
  };
}

/** The plans of a hand, sorted. */
const plansOf = (hand: readonly { plan: PlanType | number }[]) => hand.map((c) => (typeof c.plan === "number" ? c.plan : PLANS.indexOf(c.plan))).sort((a, b) => a - b);

describe("the Expedition on chain (#1329)", () => {
  it("replays a board on the device to the chain's: its draws, a full hand's losses, its moves", async () => {
    const chain = fakeChain();
    await chain.voyageWrites.open(WEEK, 0);
    await chain.chainMove();
    await chain.chainMove();
    chain.toDay(2);
    const second = await chain.voyageWrites.open(WEEK, 2);
    expect(second.lost).toBeGreaterThan(0);
    await chain.chainMove();

    const record = await chain.source.board(ME);
    expect(record.order).toHaveLength(42);
    expect(record.bag).toEqual(BAG);
    const board = ExpeditionGame.open(record, null);
    expect(board.snapshot.score).toBe(chain.truth.score);
    expect(board.snapshot.toCome).toBe(chain.truth.toCome);
    expect(board.snapshot.lastDay).toBe(2);
    expect(plansOf(board.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
    expect(board.bag).toEqual(BAG.map((c) => PLANS[c]));

    const state = await chain.source.state(ME);
    expect(state).toMatchObject({ week: WEEK, day: 2, endsAt: weekStart + 7 * DAY, level: null });
    expect(state.board).toMatchObject({ score: chain.truth.score, hand: chain.truth.hand.length, laid: chain.truth.laid, toCome: chain.truth.toCome });
    expect(state.board!.days[2]).toEqual(chain.truth.days[2]);
  });

  it("sends the device's moves as the chain's cards, in the contract's coordinates", async () => {
    const chain = fakeChain();
    await chain.voyageWrites.open(WEEK, 0);
    const record = await chain.source.board(ME);
    const board = ExpeditionGame.open(record, (move) => chain.source.play(ME, WEEK, move));
    for (let n = 0; n < 4; n++) {
      const placed = [1, 2, 3, 4].some((o) => {
        const [slot] = board.slots(o);
        return slot ? board.place({ orientation: o, ...slot }) : false;
      });
      if (!placed) board.discard();
      await board.idle();
      expect(board.snapshot.refused).toBeNull();
    }
    expect(chain.voyageWrites.play).toHaveBeenCalledTimes(4);
    expect(board.snapshot.score).toBe(chain.truth.score);
    expect(plansOf(board.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
  });

  it("opens the day's draw: the record holds it from the receipt before the indexer has it", async () => {
    const chain = fakeChain();
    await chain.voyageWrites.open(WEEK, 0);
    await chain.chainMove();
    chain.toDay(1);
    chain.setLag(true);
    const record = await chain.source.open(ME);
    expect(chain.voyageWrites.open).toHaveBeenLastCalledWith(WEEK, 1);
    const board = ExpeditionGame.open(record, null);
    expect(board.snapshot.lastDay).toBe(1);
    expect(plansOf(board.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
    expect(board.snapshot.toCome).toBe(chain.truth.toCome);
  });

  // The week's first open lands on chain before the indexer knows the board (its route's 404): the receipt's draw is the board.
  it("opens the week's first draw while the indexer has not indexed the board yet", async () => {
    const chain = fakeChain();
    chain.setUnindexed(true);
    const record = await chain.source.open(ME);
    expect(chain.voyageWrites.open).toHaveBeenCalledWith(WEEK, 0);
    const board = ExpeditionGame.open(record, null);
    expect(board.snapshot.lastDay).toBe(0);
    expect(plansOf(board.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
    expect(board.snapshot.toCome).toBe(chain.truth.toCome);
    // Read again before the indexer has it, the board is still the receipt's.
    expect((await chain.source.board(ME)).log).toEqual(record.log);
  });

  // A board read again while the indexer lags (#1329): the moves this device sent and the chain took are on it, their cards spent.
  /** Plays `count` moves on `board`: a tile where one fits, else a discard. */
  const playOn = async (board: ExpeditionGame, count: number) => {
    for (let n = 0; n < count; n++) {
      const placed = [1, 2, 3, 4].some((o) => {
        const [slot] = board.slots(o);
        return slot ? board.place({ orientation: o, ...slot }) : false;
      });
      if (!placed) board.discard();
      await board.idle();
      expect(board.snapshot.refused).toBeNull();
    }
  };

  it("reopens a board the indexer has not indexed at all with the moves the chain took: spent cards stay spent", async () => {
    const chain = fakeChain();
    chain.setUnindexed(true);
    const play = (move: Parameters<typeof chain.source.play>[2]) => chain.source.play(ME, WEEK, move);
    await playOn(ExpeditionGame.open(await chain.source.open(ME), play), 1);
    const reopened = ExpeditionGame.open(await chain.source.board(ME), play);
    expect(plansOf(reopened.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
    expect(reopened.snapshot.score).toBe(chain.truth.score);
    // And it plays on: the hand's cards are the chain's.
    await playOn(reopened, 1);
    expect(chain.voyageWrites.play).toHaveBeenCalledTimes(2);
    expect(reopened.snapshot.score).toBe(chain.truth.score);
  });

  it("reopens a board the indexer is behind on with every draw and move since, and drops them once it catches up", async () => {
    const chain = fakeChain();
    const play = (move: Parameters<typeof chain.source.play>[2]) => chain.source.play(ME, WEEK, move);
    await playOn(ExpeditionGame.open(await chain.source.open(ME), play), 2);
    chain.freeze(true);
    await playOn(ExpeditionGame.open(await chain.source.board(ME), play), 2);
    chain.toDay(1);
    await playOn(ExpeditionGame.open(await chain.source.open(ME), play), 1);
    const behind = ExpeditionGame.open(await chain.source.board(ME), play);
    expect(behind.snapshot.lastDay).toBe(1);
    expect(plansOf(behind.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
    expect(behind.snapshot.score).toBe(chain.truth.score);
    chain.freeze(false);
    const caught = ExpeditionGame.open(await chain.source.board(ME), play);
    expect(plansOf(caught.snapshot.hand)).toEqual(plansOf(chain.truth.hand));
    expect(caught.snapshot.score).toBe(chain.truth.score);
    await playOn(caught, 1);
    expect(caught.snapshot.score).toBe(chain.truth.score);
  });

  it("asks to try again for a board the indexer has not indexed and this device did not open", async () => {
    const chain = fakeChain();
    await chain.voyageWrites.open(WEEK, 0);
    chain.setUnindexed(true);
    await expect(chain.source.board(ME)).rejects.toMatchObject({ kind: "not-available" });
  });

  it("refuses a board not opened, and reads last week's result from the indexer", async () => {
    const chain = fakeChain();
    await expect(chain.source.board(ME)).rejects.toMatchObject({ kind: "game-not-found" });
    const state = await chain.source.state(ME);
    expect(state.board).toBeNull();
    expect(state.result).toMatchObject({ week: WEEK - 1, score: 2_000, bonus: 300 + 900, boardScore: 800, tier: { id: "scout" }, explorers: 10, cobbles: 25, claimed: false });
    expect(state.result!.landmarks.map((l) => [l.id, l.done, l.share])).toEqual([
      ["crossroads", true, 0.8],
      ["ruin", false, 0.4],
      ["villages", true, 0.2],
      ["landmark", false, 0.1],
    ]);
    expect(await chain.source.claim(ME, WEEK - 1)).toEqual({ cobbles: 25 });
  });
});
