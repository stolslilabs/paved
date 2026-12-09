import { describe, expect, it, vi } from "vitest";
import { COLOSSUS_TIERS, Colossus, colossusChainHand, colossusChainSource, colossusDayOf, colossusWeekStart, type ColossusBoard } from "@paved/game-core";
import type { ColossusSite, EventIndexer, EventViews, EventWrites, wire } from "@paved/chain";
import { IndexerError, RefusedError, WriteError, colossusBoardCount } from "@paved/chain";
import { chainColossus } from "../src/data/chain/colossus";
import type { PlayChain } from "../src/data/chain/play";

// The Colossus on chain (#1329): the source reads the contract's site, cells, hands and builders, and derives the rest with game-core
// as the mock does. A fake `Colossus` stands for the contract: game-core's site on the chain's draws (`colossusChainSource`, from a
// seed), which the writes open, raise and build; the fake indexer logs its tiles in order as the Rust indexer does.

const WEEK = 2_978;
const ME = "0xa11ce";
const SEED = "0x5eed";
const RINGS = 1;
const AT = colossusWeekStart(WEEK) + 3_600;
const head = { version: 1 as const, status: "ok", head: { block: 1 }, behind: 0 };

/** A board's cells as the contract packs them: 0 a hole, `0x7f` sealed, else `4 (plan - 1) + orientation`, plus `0x80` for a stone. */
function cellsOf(board: ColossusBoard): number[] {
  return Array.from({ length: board.size * board.size }, (_, i) => {
    const x = i % board.size;
    const y = Math.floor(i / board.size);
    if (board.isSealed(x, y)) return 0x7f;
    const t = board.tileAt(x, y);
    return t ? 4 * (t.plan - 1) + t.orientation + (t.stone ? 0x80 : 0) : 0;
  });
}

function fakeChain() {
  const site = new Colossus(WEEK, RINGS, colossusChainSource(WEEK, BigInt(SEED)));
  const boards = colossusBoardCount(RINGS);
  let opened = false;
  const raised = new Set<number>();
  const used = new Set<number>();
  const tiles = new Map<number, wire.ColossusTile[]>();
  let lag = false;
  const result = { transactionHash: "0x1", events: [] };
  const writes = {
    colossus: {
      player: ME,
      open: vi.fn(async () => {
        opened = true;
        return result;
      }),
      raiseAll: vi.fn(async (_week: number, list: readonly number[]) => {
        for (const b of list) raised.add(b);
        return result;
      }),
      place: vi.fn(async (board: number, card: number, orientation: number, x: number, y: number) => {
        if (raised.size !== boards) throw new Error("Colossus: not raised");
        const move = site.build(ME, card, board, { orientation, x, y }, AT);
        used.add(card);
        (tiles.get(board) ?? tiles.set(board, []).get(board)!).push({ player_id: ME, card, plan: move.plan, orientation, x, y, stones: move.stones, block: 10, time: AT });
        return { ...result, stones: move.stones, gauge: move.after };
      }),
      claim: vi.fn(async (periods: readonly number[]) => ({ ...result, cobbles: 25 * periods.length })),
    },
  };
  const siteView = (): ColossusSite => ({
    opened,
    rings: opened ? RINGS : 0,
    stones: site.stones,
    builders: site.ranking().length,
    tiers: site.tierAt.reduce<number>((bits, at, i) => (at !== null && at > colossusWeekStart(WEEK) ? bits | (1 << i) : bits), 0),
    raised: raised.size,
  });
  const views = {
    colossus: {
      clock: async () => ({ period: WEEK, phase: 0, day: colossusDayOf(AT), open: true }),
      site: async () => siteView(),
      seed: async () => SEED,
      board: async (_week: number, b: number) => ({ raised: raised.has(b), holes: site.boards[b]!.holes, stones: site.boards[b]!.stones }),
      cells: async (_week: number, b: number) => cellsOf(site.boards[b]!),
      builder: async () => ({ used: [...used].reduce((m, c) => m | (1 << c), 0), tiles: site.builder(ME)?.tiles ?? 0, stones: site.builder(ME)?.stones ?? 0, at: AT, claimed: 0, topClaimed: false, inTop: true }),
      top: async () => site.ranking().map((b) => ({ player: b.address, stones: b.stones, at: b.at })),
      hand: async (_player: string, _week: number, day: number) => (opened ? colossusChainHand(BigInt(SEED), day, BigInt(ME)).map((c) => c.plan) : []),
    },
  };
  const builderOf = (place: number): wire.ColossusBuilder => ({ place, player_id: ME, name: "Alice", tiles: site.builder(ME)?.tiles ?? 0, stones: site.builder(ME)?.stones ?? 0, at: AT, cobbles: 150 });
  const indexer = {
    colossusWeek: async (week: number) => {
      if (week !== WEEK || !opened) throw new IndexerError("not-found", "no site");
      return {
        ...head,
        week,
        season: week % 4,
        rings: RINGS,
        seed: SEED,
        cells: site.cells,
        raised: raised.size,
        stones: site.stones,
        builders: site.ranking().length,
        heart_open: site.heartOpen,
        tiers: COLOSSUS_TIERS.map((t, i) => ({ tier: i, share: t.share, stones: site.stonesFor(t.share), cobbles: t.cobbles, reached_at: null })),
        completed: null,
        boards: [...raised].map((b) => ({ board: b, raised: 0, stones: site.boards[b]!.stones, holes: site.boards[b]!.holes, tiles: tiles.get(b)?.length ?? 0 })),
        top: site.builder(ME) ? [builderOf(1)] : [],
        own: { player_id: ME, place: site.builder(ME) ? 1 : null, tiles: 0, stones: 0, at: null, used: 0, claimed: 0, top_claimed: false, to_claim: 10, top_cobbles: 0, claims: [] },
      };
    },
    colossusBuilders: async () => ({ ...head, week: WEEK, builders: site.ranking().length, entries: site.builder(ME) ? [builderOf(1)] : [], own: site.builder(ME) ? { place: 1, stones: 0 } : null }),
    colossusBoard: async (week: number, b: number) => {
      if (!raised.has(b)) throw new IndexerError("not-found", "not raised");
      const laid = tiles.get(b) ?? [];
      return { ...head, week, board: b, size: site.boards[b]!.size, raised: 0, stones: 0, holes: 0, compacted: false, tiles: lag ? laid.slice(0, -1) : [...laid], sealed: [] };
    },
  };
  const chain: PlayChain = {
    views: views as unknown as EventViews,
    writes: () => writes as unknown as EventWrites,
    indexer: () => indexer as unknown as EventIndexer,
    now: async () => AT,
  };
  return { site, writes, indexer, source: chainColossus(chain), setLag: (on: boolean) => (lag = on) };
}

/** The first card of the viewer's hand that fits board 1, and its first legal placement there. */
async function firstTile(source: ReturnType<typeof chainColossus>) {
  const state = await source.state(ME);
  for (const card of state.me!.hand) {
    const options = await source.options(ME, 1, card.card);
    const first = options.placements[0];
    if (first) return { card: card.card, board: 1, x: first.x, y: first.y, orientation: first.orientation, stones: first.stones };
  }
  throw new Error("no card fits board 1");
}

describe("the Colossus on chain (#1329)", () => {
  it("reads the week before its site opens, for a visitor who does not open it: no stone, the lots its rings will have", async () => {
    const { source } = fakeChain();
    const OTHER = "0xb0b";
    const state = await source.state(OTHER);
    expect(state).toMatchObject({ week: WEEK, stones: 0, builders: 0, heartOpen: false, hardHoles: [], top: [] });
    expect(state.lots).toHaveLength(16);
    expect(state.me).toMatchObject({ hand: [], tiles: 0, place: null, behind: null });
    expect(state.result).toMatchObject({ week: WEEK - 1, stones: 0, me: null });
    await expect(source.board(OTHER, 1)).rejects.toMatchObject({ kind: "not-available" });
  });

  it("opens the site and raises its boards before a first tile, then reads the tile as the viewer's", async () => {
    const { site, writes, source } = fakeChain();
    const before = await source.board(ME, 1);
    expect(before.tiles.every((t) => t.prebuilt && !t.mine)).toBe(true);
    expect(before.hand).toHaveLength(3);
    const tile = await firstTile(source);
    const placed = await source.place(ME, tile);
    expect(writes.colossus.raiseAll).toHaveBeenCalledWith(WEEK, Array.from({ length: colossusBoardCount(RINGS) }, (_, b) => b));
    expect(placed).toMatchObject({ stones: tile.stones, after: site.stones, mine: { tiles: 1, place: 1, builders: 1 } });
    const board = await source.board(ME, 1);
    expect(board.tiles.filter((t) => t.mine)).toEqual([expect.objectContaining({ x: tile.x, y: tile.y, orientation: tile.orientation, prebuilt: false })]);
    expect(board.hand.map((c) => c.card)).not.toContain(tile.card);
    const state = await source.state(ME);
    expect(state.me).toMatchObject({ tiles: 1, place: 1, behind: 0, toClaim: 10 });
    expect(state.top[0]).toMatchObject({ place: 1, me: true, profile: { name: "Alice" } });
    expect(state.lots.find((l) => l.board === 1)).toMatchObject({ name: expect.any(String), cells: 64 });
  });

  it("refuses the options of a board the indexer has not caught up with", async () => {
    const { source, setLag } = fakeChain();
    await source.place(ME, await firstTile(source));
    const card = (await source.state(ME)).me!.hand[0]!.card;
    setLag(true);
    await expect(source.options(ME, 1, card)).rejects.toThrow(/caught up/);
  });

  it("claims a week's Cobbles", async () => {
    const { writes, source } = fakeChain();
    await expect(source.claim(ME, WEEK - 1)).resolves.toEqual({ cobbles: 25 });
    expect(writes.colossus.claim).toHaveBeenCalledWith([WEEK - 1]);
  });

  // A fresh site: no seed, so no board, no hand and no placement until someone opens it. The signer's visit opens it (#1329).
  it("opens a fresh site at the signer's first visit: its boards, its hand and its placements follow", async () => {
    const { writes, source } = fakeChain();
    expect(await source.board(ME, 1)).toMatchObject({ board: 1, open: true });
    expect(writes.colossus.open).toHaveBeenCalledTimes(1);
    const card = (await source.state(ME)).me!.hand[0]!.card;
    expect((await source.options(ME, 1, card)).placements.length).toBeGreaterThan(0);
    expect(writes.colossus.open).toHaveBeenCalledTimes(1);
  });

  it("opens no site for a visitor who is not the signer, and takes another builder's open first as the site wanted", async () => {
    const { writes, source } = fakeChain();
    await source.state(null);
    await source.state("0xb0b");
    expect(writes.colossus.open).not.toHaveBeenCalled();
    writes.colossus.open.mockRejectedValueOnce(new RefusedError("Colossus", "opened", "This week's site is open already.", "0x1"));
    await expect(source.state(ME)).resolves.toBeDefined();
  });

  // The contract ranks a builder from their first tile, with no stone too, and pays the top ten's place whatever their stones.
  it("counts the top ten's Cobbles in last week's result for a builder ranked with no stone", async () => {
    const { indexer, source } = fakeChain();
    const read = indexer.colossusWeek;
    indexer.colossusWeek = async (week: number) => {
      if (week !== WEEK - 1) return read(week);
      const tier = COLOSSUS_TIERS[0]!;
      return {
        ...head,
        week,
        season: week % 4,
        rings: RINGS,
        seed: SEED,
        cells: 64,
        raised: 13,
        stones: 0,
        builders: 1,
        heart_open: false,
        tiers: COLOSSUS_TIERS.map((t, i) => ({ tier: i, share: t.share, stones: 0, cobbles: t.cobbles, reached_at: i === 0 ? AT - 7 * 86_400 : null })),
        completed: null,
        boards: [],
        top: [{ place: 1, player_id: ME, name: "Alice", tiles: 1, stones: 0, at: AT - 7 * 86_400, cobbles: tier.cobbles + 150 }],
        own: { player_id: ME, place: 1, tiles: 1, stones: 0, at: AT - 7 * 86_400, used: 1, claimed: 1, top_claimed: true, to_claim: 0, top_cobbles: 0, claims: [{ tiers: 1, place: 1, cobbles: tier.cobbles + 150, block: 9 }] },
      } as never;
    };
    const { result } = await source.state(ME);
    expect(result?.me).toMatchObject({ place: 1, stones: 0, cobbles: COLOSSUS_TIERS[0]!.cobbles + 150 });
  });

  // Anyone may raise a board, once: another builder's raise first reverts our batch whole (`Colossus: raised`), and the first tile
  // goes on once every board is up.
  it("places the first tile when another builder raised every board first", async () => {
    const { writes, source, site } = fakeChain();
    writes.colossus.raiseAll.mockImplementationOnce(async (_week: number, list: readonly number[]) => {
      for (const b of list) await writes.colossus.raiseAll.getMockImplementation()!(_week, [b]);
      throw new RefusedError("Colossus", "raised", "That board is raised already.", "0x1");
    });
    const placed = await source.place(ME, await firstTile(source));
    expect(placed.after).toBe(site.stones);
    expect(writes.colossus.place).toHaveBeenCalledTimes(1);
  });

  it("raises the boards still down when another builder raised some of them first", async () => {
    const { writes, source } = fakeChain();
    const raise = writes.colossus.raiseAll.getMockImplementation()!;
    writes.colossus.raiseAll.mockImplementationOnce(async (week: number, list: readonly number[]) => {
      await raise(week, list.slice(0, 1));
      throw new WriteError("Transaction execution has failed: Colossus: raised");
    });
    await source.place(ME, await firstTile(source));
    const calls = writes.colossus.raiseAll.mock.calls.map(([, list]) => [...list]);
    expect(calls).toHaveLength(2);
    expect(calls[1]).toEqual(calls[0]!.slice(1));
    expect(writes.colossus.place).toHaveBeenCalledTimes(1);
  });
});
