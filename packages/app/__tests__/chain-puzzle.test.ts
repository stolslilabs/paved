import { describe, expect, it, vi } from "vitest";
import { CENTER, OrientationType, SeededChallenge, type SeededMove } from "@paved/game-core";
import type { DrawView, EventIndexer, EventViews, EventWrites, TrialGame, TrialTile } from "@paved/chain";
import { chainPuzzle } from "../src/data/chain/puzzle";
import type { PlayChain } from "../src/data/chain/play";
import { PuzzleGame } from "../src/data/puzzle-game";

// The Puzzle on chain (#1329): the source reads `Trial`'s game and plays it on the device as the mock's, its later draws the
// chain's. A seeded game stands for the chain: its tiles, its draws and its view are what `Trial` would answer.

const ORIENTATIONS = Object.values(OrientationType);
const PLAYER = "0xa11ce";
const SEED = 0x5eed_c0ffeen;
const DECK = 0xdec_5eedn;
const DAY = 20_822;
const GAME = 7;

/** A fake `Trial` on a seeded game: its views, and the writes that play it. */
function fakeChain(indexer: Partial<EventIndexer> = {}) {
  const chain = new SeededChallenge(SEED, BigInt(PLAYER), DECK);
  const sent: string[] = [];
  const game = async (): Promise<TrialGame> => {
    const v = chain.view();
    return { id: GAME, playerId: PLAYER, startTime: DAY * 86_400 + 60, endTime: chain.over ? DAY * 86_400 + 600 : 0, expiresAt: 0, ...v };
  };
  const trial = {
    game,
    tiles: async (): Promise<TrialTile[]> => chain.tiles().filter((t) => t.status !== 3),
    draw: async (): Promise<DrawView> => ({ gameId: GAME, salt: "0x1", ...chain.draw() }),
    deckSeed: async () => `0x${DECK.toString(16)}`,
    currentDay: async () => DAY,
    openGame: async () => (chain.over ? 0 : GAME),
  };
  const play = async (move: SeededMove) => {
    sent.push(move.kind);
    chain.play(move);
    return { transactionHash: "0x1", events: [] };
  };
  const writes = {
    trial: {
      start: vi.fn(async () => ({ transactionHash: "0x1", events: [], gameId: GAME })),
      build: async (_id: number, m: { orientation: number; x: number; y: number }) => play({ kind: "build", ...m }),
      discard: async () => play({ kind: "discard" }),
      surrender: async () => play({ kind: "surrender" }),
      claimPuzzle: vi.fn(async (days: readonly number[]) => ({ transactionHash: "0x1", events: [], cobbles: 250 * days.length })),
    },
  };
  const play_: PlayChain = {
    views: { trial } as unknown as EventViews,
    writes: () => writes as unknown as EventWrites,
    indexer: () => indexer as EventIndexer,
    now: async () => DAY * 86_400 + 100,
  };
  return { chain, sent, writes, source: chainPuzzle(play_) };
}

/** The first legal build of `game`'s hand, or a discard. */
function firstMove(game: SeededChallenge): SeededMove {
  const [first] = game.rules.legalPlacements(game.rules.hand!.plan);
  return first ? { kind: "build", orientation: ORIENTATIONS.indexOf(first.orientation), x: CENTER + first.x, y: CENTER + first.y } : { kind: "discard" };
}

describe("the Puzzle on chain (#1329)", () => {
  it("reads a game of Trial as a record the device replays to the chain's state", async () => {
    const { chain, source } = fakeChain();
    for (let n = 0; n < 6; n += 1) chain.play(firstMove(chain));
    const record = await source.game(GAME);
    expect(record).toMatchObject({ id: GAME, day: DAY, player: PLAYER, seed: chain.view().seed, deckSeed: `0x${DECK.toString(16)}`, over: false });
    expect(record.moves).toHaveLength(6);
    const replayed = SeededChallenge.replay(BigInt(record.seed), BigInt(record.player), record.moves, BigInt(record.deckSeed), undefined, record.drawn);
    expect(replayed.view()).toEqual(chain.view());
    expect(replayed.draw().next).toBe(chain.draw().next);
  });

  it("starts today's game and plays it on the board: each move's answer draws the chain's next tile", async () => {
    const { chain, sent, writes, source } = fakeChain();
    const record = await source.start(PLAYER);
    expect(writes.trial.start).toHaveBeenCalledWith(BigInt(1 + DAY * 256));
    const board = PuzzleGame.open(record, (move) => source.play(PLAYER, GAME, move));
    for (let n = 0; n < 5; n += 1) {
      const move = firstMove(chain);
      if (move.kind === "build") expect(board.place(move)).toBe(true);
      else expect(board.discard()).toBe(true);
      await board.idle();
      expect(board.snapshot.refused).toBeNull();
    }
    expect(sent).toHaveLength(5);
    expect(board.snapshot.state.game?.score).toBe(chain.score);
    expect(board.snapshot.state.hand).toEqual({ tileId: chain.view().tileId, plan: chain.view().plan });
    // The board holds the chain's tile in hand, drawn from the answer
    const next = firstMove(chain);
    if (next.kind === "build") expect(board.orientationsAt({ x: next.x, y: next.y })).toContain(next.orientation);
    expect(await source.activeGame(PLAYER)).toMatchObject({ id: GAME, moves: expect.any(Array) });
  });

  it("an id with no game is refused `game-not-found`", async () => {
    const { source } = fakeChain();
    const empty = chainPuzzle({
      views: { trial: { game: async () => ({ playerId: "0x0" }) } } as unknown as EventViews,
      writes: () => ({}) as EventWrites,
      indexer: () => ({}) as EventIndexer,
      now: async () => 0,
    });
    await expect(empty.game(99)).rejects.toMatchObject({ kind: "game-not-found" });
    expect(source).toBeTruthy();
  });

  it("the standing, the result and the prizes are the indexer's; the claim is IPuzzle's", async () => {
    const entry = { place: 1, player_id: PLAYER, name: "alice", score: 369 };
    const { source, writes } = fakeChain({
      puzzleStanding: async () => ({ day: DAY, ends_at: (DAY + 1) * 86_400, seed: "0xdec", entries: [entry], players: 1, me: { place: 1, score: 369 }, next_offset: null }) as never,
      puzzleResult: async () =>
        ({ game_id: GAME, player_id: PLAYER, day: DAY, score: 369, best_before: null, best_after: 369, place_before: null, place_after: 1, players: 1, late: false }) as never,
      puzzlePrizes: async () => ({ player_id: PLAYER, prizes: [{ day: DAY, score: 369, players: 1, top: [entry], claimed: false }] }) as never,
    });
    const standing = await source.standing(DAY, PLAYER);
    expect(standing).toMatchObject({ day: DAY, endsAt: (DAY + 1) * 86_400, seed: "0xdec", players: 1, me: { place: 1, score: 369 } });
    expect(standing.entries[0]).toMatchObject({ place: 1, score: 369, profile: { address: PLAYER, name: "alice" } });
    expect(await source.result(GAME)).toMatchObject({ gameId: GAME, bestBefore: null, bestAfter: 369, placeAfter: 1, late: false });
    expect(await source.prizes(PLAYER)).toMatchObject([{ day: DAY, claimed: false, top: [{ place: 1 }] }]);
    expect(await source.claim(PLAYER, [DAY])).toEqual({ cobbles: 250 });
    expect(writes.trial.claimPuzzle).toHaveBeenCalledWith([DAY]);
  });
});
