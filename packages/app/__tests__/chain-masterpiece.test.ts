import { describe, expect, it, vi } from "vitest";
import { CENTER, Masterpiece, PlanType, masterpieceCards, masterpieceChainPick, masterpieceEndsAt, type PlaceMove } from "@paved/game-core";
import type { EventIndexer, EventViews, EventWrites, MasterpieceBoard, wire } from "@paved/chain";
import { chainMasterpiece } from "../src/data/chain/masterpiece";
import type { PlayChain } from "../src/data/chain/play";
import { MasterpieceGame } from "../src/data/masterpiece-game";

// The Masterpiece on chain (#1329): a board is played on the device as the mock's, in the order the chain draws its cards. A fake
// `Masterpiece` stands for the contract: each day's twelve cards, a board that opens a day (a new seed) and picks its next card as
// the contract picks (`masterpieceChainPick`), and its own engine (game-core's, as the contract's rules) to score the moves. The fake
// indexer logs the moves as the Rust indexer does (chain cards and plans, the contract's coordinates).

const WEEK = 2_978;
const ME = "0xa11ce";
const PLANS = Object.values(PlanType);
const NOW = masterpieceEndsAt(WEEK) - 6 * 86_400 - 3_600;

/** Each day's twelve cards as plan codes, and packed as `Masterpiece.cards` answers them (5 bits a card). */
const CARDS = Array.from({ length: 7 }, (_, day) => masterpieceCards(WEEK, day).map((p) => PLANS.indexOf(p)));
const packed = (day: number): string => `0x${CARDS[day]!.reduce((w, code, c) => w | (BigInt(code) << BigInt(5 * c)), 0n).toString(16)}`;

/** The first legal move of the board's tile in hand, in the chain's coordinates; null: none (a discard). */
function firstMove(game: MasterpieceGame): PlaceMove | null {
  for (const orientation of [1, 2, 3, 4]) {
    const slot = game.slots(orientation)[0];
    if (slot) return { orientation, ...slot };
  }
  return null;
}

function fakeChain() {
  let day = 0;
  let opens = 0;
  const board: MasterpieceBoard = { gameId: 0, last: 0, gone: 0n, hand: 0, seed: 0, moves: 0, discards: 0, points: 0, size: 0, bucket: 0, claimed: false };
  const order: PlanType[] = [];
  const log: wire.MasterpieceMove[] = [];
  const planOf = (code: number): number => CARDS[Math.floor((code - 1) / 12)]![(code - 1) % 12]!;
  const take = () => {
    const pick = masterpieceChainPick(board.gone, board.last, BigInt(board.seed));
    if (pick === null) return;
    board.hand = pick + 1;
    board.gone |= 1n << BigInt(pick);
    order.push(PLANS[planOf(board.hand)]!);
  };
  const result = { transactionHash: "0x1", events: [] };
  const writes = {
    masterpiece: {
      open: vi.fn(async (_week: number, d: number) => {
        if (board.gameId === 0) board.gameId = 41;
        opens += 1;
        board.last = d + 1;
        board.seed = (0x1234_5678 * opens) >>> 0;
        if (board.hand === 0) take();
        return { ...result, hand: board.hand };
      }),
      play: vi.fn(async (orientation: number, x: number, y: number) => {
        if (board.last !== day + 1) throw new Error("Masterpiece: open first");
        const card = board.hand;
        // The contract's engine: the moves so far, then this one.
        const played = Masterpiece.replay(WEEK, 0n, log.map((m) => (m.orientation === 0 ? { k: "discard" } : { k: "build", o: m.orientation, x: m.x - CENTER, y: m.y - CENTER })), order);
        played.apply(orientation === 0 ? { k: "discard" } : { k: "build", o: orientation, x: x - CENTER, y: y - CENTER });
        board.hand = 0;
        board.moves += 1;
        if (orientation === 0) board.discards += 1;
        take();
        log.push({ n: board.moves, card, plan: planOf(card), orientation, x, y, points: 0, size: 0, discards: board.discards, score: played.score, bucket: 0, hand: board.hand, block: 10 + board.moves });
        return { ...result, score: played.score, hand: board.hand };
      }),
      claim: vi.fn(async () => ({ ...result, tier: 2, cobbles: 20, place: 3 })),
    },
  };
  const views = {
    masterpiece: {
      clock: async () => ({ period: WEEK, phase: 0, day, open: true }),
      board: async () => ({ ...board }),
      cards: async (_week: number, d: number) => (d < board.last ? packed(d) : "0x0"),
    },
  };
  const own = (): wire.MasterpieceOwn => ({
    player_id: ME,
    game_id: board.gameId,
    opened: board.last,
    hand: board.hand,
    moves: board.moves,
    discards: board.discards,
    size: 9,
    points: 900,
    score: 850,
    bucket: 30,
    counted: true,
    place: 12,
    tier: 3,
    cobbles: 60,
    claim: null,
  });
  const head = { version: 1 as const, status: "ok", head: { block: 1 }, behind: 0 };
  const indexer = {
    masterpieceBoard: async () => ({ ...head, week: WEEK, player_id: ME, game_id: board.gameId, compacted: false, days: [], opens: [], moves: [...log], claim: null }),
    masterpieceWeek: async (week: number) => ({
      ...head,
      week,
      season: week % 4,
      kind: [3, 2, 5, 1][week % 4]!,
      boards: 40,
      builders: 30,
      bars: [5, 4, 3, 2, 1].map((tier) => ({ tier, place: tier, from: 1_000 - tier * 100 })),
      master: { place: 1, player_id: "0xb0b", name: "Bob", size: 20, points: 2_000, score: 1_950 + week - WEEK },
      claims: 0,
      own: week === WEEK && board.gameId !== 0 ? own() : week === WEEK - 1 ? { ...own(), claim: null } : null,
    }),
    masterpieceRanking: async () => ({
      ...head,
      week: WEEK,
      kind: [3, 2, 5, 1][WEEK % 4]!,
      builders: 30,
      entries: Array.from({ length: 10 }, (_, i) => ({ place: i + 1, player_id: `0x${(i + 2).toString(16)}`, name: i === 0 ? "Bob" : null, size: 20 - i, points: 2_000, score: 1_900 - i })),
      own: { place: 12, score: 850 },
    }),
  };
  const chain: PlayChain = {
    views: views as unknown as EventViews,
    writes: () => writes as unknown as EventWrites,
    indexer: () => indexer as unknown as EventIndexer,
    now: async () => NOW + day * 86_400,
  };
  return { board, order, log, writes, source: chainMasterpiece(chain), setDay: (d: number) => (day = d) };
}

describe("the Masterpiece on chain (#1329)", () => {
  it("opens today's board and plays it on the device in the chain's order, each move answering the next cards", async () => {
    const { board, order, log, writes, source } = fakeChain();
    const record = await source.open(ME);
    expect(writes.masterpiece.open).toHaveBeenCalledWith(WEEK, 0);
    expect(record.order).toHaveLength(12);
    expect(record.order![0]).toBe(PLANS.indexOf(order[0]!));
    expect(record.cards).toEqual([CARDS[0]]);

    const game = MasterpieceGame.open(record, 0, (move) => source.play(ME, WEEK, move));
    for (let n = 0; n < 12; n += 1) {
      expect(game.snapshot.hand).toBe(PLANS.indexOf(order[n]!));
      const move = firstMove(game);
      expect(move ? game.place(move) : game.discard()).toBe(true);
      await game.idle();
      expect(game.snapshot.refused).toBeNull();
    }
    expect(board.moves).toBe(12);
    expect(log).toHaveLength(12);
    // Today's twelve played: nothing waits until tomorrow's open.
    expect(game.snapshot).toMatchObject({ played: 12, hand: null, waiting: 0, toCome: 72 });

    // The record read again replays to the chain's board.
    const again = await source.board(ME);
    expect(again.log).toHaveLength(12);
    const replayed = Masterpiece.replay(WEEK, 0n, again.log, again.order!.map((c) => PLANS[c]!));
    expect(replayed.played).toBe(12);
  });

  it("shows no board while today waits its open with no card in hand, then opens it", async () => {
    const { writes, source, setDay } = fakeChain();
    await source.open(ME);
    const game = MasterpieceGame.open(await source.board(ME), 0, (move) => source.play(ME, WEEK, move));
    for (let n = 0; n < 12; n += 1) {
      const move = firstMove(game);
      if (move) game.place(move);
      else game.discard();
      await game.idle();
    }
    expect((await source.state(ME)).board).not.toBeNull();
    setDay(1);
    expect((await source.state(ME)).board).toBeNull();
    const record = await source.open(ME);
    expect(writes.masterpiece.open).toHaveBeenLastCalledWith(WEEK, 1);
    expect(record.cards).toHaveLength(2);
    expect(record.order).toHaveLength(24);
    expect((await source.state(ME)).board).toMatchObject({ played: 12, waiting: 12, toCome: 60, score: 850, place: 12, counted: true });
  });

  it("opens a new day before a move with yesterday's card in hand, and the board takes the chain's new order", async () => {
    const { order, writes, source, setDay } = fakeChain();
    const record = await source.open(ME);
    const game = MasterpieceGame.open(record, 0, (move) => source.play(ME, WEEK, move));
    game.discard();
    await game.idle();
    setDay(1);
    game.setDay(1);
    // The card in hand stays across the open; the picks after it are drawn again with the new seed.
    game.discard();
    await game.idle();
    expect(writes.masterpiece.open).toHaveBeenLastCalledWith(WEEK, 1);
    expect(game.snapshot.refused).toBeNull();
    expect(game.snapshot.hand).toBe(PLANS.indexOf(order[2]!));
  });

  it("maps the week, the ranking, the bars and the Hall from the indexer", async () => {
    const { source } = fakeChain();
    await source.open(ME);
    const state = await source.state(ME);
    expect(state).toMatchObject({ week: WEEK, day: 0, endsAt: masterpieceEndsAt(WEEK), builders: 30 });
    expect(state.board).toMatchObject({ score: 850, place: 12, tier: { id: "top20" }, piece: { size: 9, points: 900 } });
    expect(state.result).toMatchObject({ week: WEEK - 1, cobbles: 60, claimed: false, master: { name: "Bob", me: false } });
    const ranking = await source.ranking(ME);
    expect(ranking.top).toHaveLength(10);
    expect(ranking.me).toMatchObject({ place: 12, score: 850, size: 9, me: true });
    expect(ranking.bars.map((b) => b.tier.id)).toEqual(["top1", "top5", "top20", "top50", "counted"]);
    expect(ranking.hall).toHaveLength(4);
    expect(ranking.hall.every((r) => r.name === "Bob")).toBe(true);
  });

  it("claims a finished week's tier", async () => {
    const { writes, source } = fakeChain();
    await expect(source.claim(ME, WEEK - 1)).resolves.toEqual({ cobbles: 20 });
    expect(writes.masterpiece.claim).toHaveBeenCalledWith(WEEK - 1);
  });
});
