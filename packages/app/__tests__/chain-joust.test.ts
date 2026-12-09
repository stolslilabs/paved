import { describe, expect, it, vi } from "vitest";
import { SeededChallenge, joustBoostOf, joustRatingChange } from "@paved/game-core";
import { RefusedError, WriteError, joustContext, type DrawView, type EventIndexer, type EventViews, type EventWrites, type TrialGame, type TrialTile, type wire } from "@paved/chain";
import { chainJoust, emblemOf } from "../src/data/chain/joust";
import type { PlayChain } from "../src/data/chain/play";

// The Joust on chain (#1329): `Guild`'s views and the indexer's routes mapped to the Joust's scene types, its games `Trial`'s in the
// Joust's context. Fakes stand for the chain: `Guild` and `Trial` answer fixtures, a seeded game is the game of `Trial`.

const FIRST_MONDAY = 345_600;
const WEEK_S = 604_800;
const DAY = 86_400;
const WEEK = 2_978;
const PLAYER = "0xa11ce";
const GUILD = 7;
const RIVAL = 9;
const GAME = 41;
const EMBLEM = 0x08030201;
const weekStart = FIRST_MONDAY + WEEK * WEEK_S;
const OPENS = weekStart + 4 * DAY;
const ENDS = weekStart + 7 * DAY;
/** Saturday of the week. */
const NOW = weekStart + 5 * DAY + 3_600;

const clockOf = (t: number) => {
  const day = Math.floor(((t - FIRST_MONDAY) % WEEK_S) / DAY);
  return { period: Math.floor((t - FIRST_MONDAY) / WEEK_S), phase: day >= 4 ? 1 : 0, day, open: true };
};

const side = (guild_id: number, name: string, total: number, top: wire.JoustJouster[], settlement: wire.JoustSettlement | null = null): wire.JoustSide => ({
  guild_id,
  name,
  emblem: EMBLEM,
  band: 1_000,
  index: 0,
  rating: guild_id === GUILD ? 1_040 : 1_000,
  total,
  eleventh: 0,
  played: top.length,
  games: top.reduce((n, j) => n + j.games, 0),
  top,
  settlement,
});

function fakeChain(now = NOW) {
  const game = new SeededChallenge(0x5eedn, BigInt(PLAYER), 0xdecn, joustBoostOf(WEEK));
  const trialGame = async (): Promise<TrialGame> => ({ id: GAME, playerId: PLAYER, startTime: NOW - 60, endTime: game.over ? NOW : 0, expiresAt: 0, ...game.view() });
  const trial = {
    game: trialGame,
    tiles: async (): Promise<TrialTile[]> => game.tiles().filter((t) => t.status !== 3),
    draw: async (): Promise<DrawView> => ({ gameId: GAME, salt: "0x1", ...game.draw() }),
    deckSeed: vi.fn(async (context: bigint) => (context === joustContext(WEEK, 5) ? "0xdec" : "0x0")),
  };
  const guild = {
    clock: async (t: number) => clockOf(t),
    joustWeek: async (week: number) => (week === WEEK ? { bands: 1, paired: true, start: weekStart, opens: OPENS, ends: ENDS } : { bands: 0, paired: false, start: 0, opens: 0, ends: 0 }),
    membership: async (player: string) => (BigInt(player) === BigInt(PLAYER) ? { guild: GUILD, rank: 3, joinedAt: OPENS - 10 * DAY } : { guild: 0, rank: 0, joinedAt: 0 }),
    jouster: async (_player: string, week: number) =>
      week === WEEK ? { guild: GUILD, games: 2, open: true, gameId: GAME, best: 900, scored: true, member: 1, claimed: false } : { guild: GUILD, games: 1, open: false, gameId: 0, best: 800, scored: true, member: 1, claimed: false },
    guild: async () => ({ live: true, joinType: 1, minLevel: 0, minCrowns: 0, emblem: EMBLEM, createdAt: 0 }),
    rating: async () => 1_040,
    team: async (week: number) => ({ registered: week === WEEK, band: 1_000, index: 0, entrants: 2, played: 1, eleventh: 0, outcome: 0, total: 900 }),
  };
  const me = (week: number): wire.JoustMe => ({ player_id: PLAYER, guild_id: GUILD, member: 1, games: week === WEEK ? 2 : 1, best: week === WEEK ? 900 : 800, place: 1, open_game: null, claim: null });
  const indexer = {
    guild: async (id: number) => ({
      guild: { guild_id: id, name: id === GUILD ? "Alpha" : "Beta", emblem: EMBLEM, join_type: 1, min_level: 0, min_crowns: 0, leader: PLAYER, members: 3, created_at: 0 },
      members: [
        { player_id: PLAYER, rank: 4, joined_at: OPENS - 10 * DAY },
        { player_id: "0xb0b", rank: 0, joined_at: OPENS - DAY },
        { player_id: "0xca7", rank: 0, joined_at: OPENS + DAY },
      ],
    }),
    joustWeek: async (week: number, guildId: number) => {
      const own = [{ player_id: PLAYER, name: "alice", member: 1, best: week === WEEK ? 900 : 800, games: week === WEEK ? 2 : 1 }];
      const theirs = [{ player_id: "0xd0d", name: null, member: 1, best: 700, games: 3 }];
      const settled = week < WEEK;
      return {
        week,
        paired: true,
        guilds: 2,
        side: side(guildId, "Alpha", own[0]!.best, own, settled ? { outcome: 1, before: 1_000, after: 1_016, block: 9 } : null),
        opponent: side(RIVAL, "Beta", 700, theirs, settled ? { outcome: 2, before: 1_000, after: 984, block: 9 } : null),
        bye: false,
        me: me(week),
      } satisfies Omit<wire.JoustWeekAnswer, "version" | "status" | "head" | "behind">;
    },
    joustRanking: vi.fn(async () => ({ jousts: 4, guilds: 2, entries: [{ place: 1, guild_id: GUILD, name: "Alpha", emblem: EMBLEM, rating: 1_040, change: 16 }], own: { place: 1, rating: 1_040, peak: 1_060 } })),
    joustGame: async () => ({ game_id: GAME, week: WEEK, player_id: PLAYER, guild_id: GUILD, game: 2, recorded: true, score: 900, best_before: 800, best_after: 900, total_before: 1_500, total_after: 1_600 }),
  };
  const writes = {
    guild: {
      player: PLAYER,
      register: vi.fn(async () => ({})),
      claim: vi.fn(async () => ({ cobbles: 50 })),
      pair: vi.fn(async () => ({})),
      settle: vi.fn(async () => ({})),
    },
    trial: { start: vi.fn(async () => ({ gameId: GAME })), build: vi.fn(async () => ({})), discard: vi.fn(async () => ({})), surrender: vi.fn(async () => ({})) },
  };
  const play: PlayChain = {
    views: { trial, guild } as unknown as EventViews,
    writes: () => writes as unknown as EventWrites,
    indexer: () => indexer as unknown as EventIndexer,
    now: async () => now,
  };
  return { game, writes, indexer, trial, guild, source: chainJoust(play) };
}

describe("the Joust on chain (#1329)", () => {
  it("reads the week: the calendar, the guild, the match from the indexer, the viewer's games, last week's settled result", async () => {
    const { source, game } = fakeChain();
    const state = await source.state(PLAYER);
    expect(state).toMatchObject({ week: WEEK, phase: "live", boost: joustBoostOf(WEEK), opensAt: OPENS, endsAt: ENDS, deckSeed: "0xdec", registered: true });
    expect(state.guild).toEqual({ id: GUILD, name: "Alpha", emblem: emblemOf(EMBLEM), rating: 1_040, members: 2, canRegister: true });
    expect(state.match?.own).toMatchObject({ total: 900, jousters: 1, gamesLeft: 4, top: [{ best: 900, played: 2, profile: { address: PLAYER, name: "alice" } }] });
    expect(state.match?.opponent).toMatchObject({ guild: { id: RIVAL, name: "Beta" }, total: 700, gamesLeft: 3 });
    expect(state.match?.expected).toBeGreaterThan(0.5);
    expect(state.me).toEqual({ eligible: true, played: 2, left: 1, best: 900, place: 1, open: { id: GAME, score: game.view().score } });
    expect(state.result).toMatchObject({ week: WEEK - 1, outcome: "win", ratingBefore: 1_000, ratingAfter: 1_016, best: 800, place: 1, cobbles: 50, claimed: false, champion: { name: "alice", score: 800 } });
  });

  it("reads the week without a viewer, and an emblem's four bytes", async () => {
    const { source } = fakeChain();
    expect(await source.state(null)).toMatchObject({ guild: null, registered: false, match: null, me: null, result: null });
    expect(emblemOf(EMBLEM)).toEqual({ icon: 1, primary: 2, secondary: 3, charge: 8 });
  });

  it("reads the ranking from the indexer, the viewer's guild and peak", async () => {
    const { source, indexer } = fakeChain();
    const ranking = await source.ranking(PLAYER);
    expect(ranking).toMatchObject({ jousts: 4, own: GUILD, peak: 1_060, entries: [{ place: 1, rating: 1_040, change: 16, guild: { id: GUILD, name: "Alpha" } }] });
    expect(indexer.joustRanking).toHaveBeenCalledWith({ limit: 100, guild: GUILD });
  });

  it("starts today's game in the Joust's context and reads it as a record with the week's boost", async () => {
    const { source, writes } = fakeChain();
    const record = await source.start(PLAYER);
    expect(writes.trial.start).toHaveBeenCalledWith(joustContext(WEEK, 5));
    expect(record).toMatchObject({ id: GAME, week: WEEK, guild: GUILD, boost: joustBoostOf(WEEK), game: 2, endsAt: ENDS, deckSeed: "0xdec", moves: [] });
  });

  it("refuses an open game's result, and reads a finished one's from the indexer", async () => {
    const { source, game } = fakeChain();
    await expect(source.result(GAME)).rejects.toMatchObject({ kind: "not-available" });
    game.play({ kind: "surrender" });
    expect(await source.result(GAME)).toEqual({ gameId: GAME, score: 900, game: 2, left: 1, bestBefore: 800, bestAfter: 900, totalBefore: 1_500, totalAfter: 1_600, late: false });
  });

  it("registers the signer's guild and claims through Guild", async () => {
    const { source, writes } = fakeChain(weekStart + DAY);
    await source.register(PLAYER);
    expect(writes.guild.register).toHaveBeenCalledWith(GUILD);
    expect(await source.claim(PLAYER, WEEK - 1)).toEqual({ cobbles: 50 });
    expect(writes.guild.claim).toHaveBeenCalledWith(WEEK - 1);
  });

  // The steps anyone may take, which the contract asks before a game, a claim or a registration: the client takes them (#1329).
  const refused = (revert: string) => new WriteError(`Transaction execution has failed: ${revert}`);

  it("pairs the week before its first game when nobody has, and starts again", async () => {
    const { source, writes } = fakeChain();
    writes.trial.start.mockRejectedValueOnce(refused("Joust: not paired"));
    expect(await source.start(PLAYER)).toMatchObject({ id: GAME });
    expect(writes.guild.pair).toHaveBeenCalledWith(WEEK);
    expect(writes.trial.start).toHaveBeenCalledTimes(2);
  });

  it("starts when another player paired the week first, and never pairs a paired week", async () => {
    const { source, writes } = fakeChain();
    writes.trial.start.mockRejectedValueOnce(refused("Joust: not paired"));
    writes.guild.pair.mockRejectedValueOnce(new RefusedError("Guild", "paired", "This week is paired already.", "0x1"));
    expect(await source.start(PLAYER)).toMatchObject({ id: GAME });
    await source.start(PLAYER);
    expect(writes.guild.pair).toHaveBeenCalledTimes(1);
  });

  it("settles a finished joust before its claim when nobody has", async () => {
    const { source, writes } = fakeChain(weekStart + DAY);
    writes.guild.claim.mockRejectedValueOnce(new RefusedError("Guild", "not-settled", "Your guild's joust is not settled yet.", "0x1"));
    expect(await source.claim(PLAYER, WEEK - 1)).toEqual({ cobbles: 50 });
    expect(writes.guild.settle).toHaveBeenCalledWith(WEEK - 1, GUILD);
    expect(writes.guild.claim).toHaveBeenCalledTimes(2);
  });

  it("settles the guild's last joust before it registers again", async () => {
    const { source, writes, guild } = fakeChain(weekStart + 7 * DAY + 3_600);
    guild.team = async (week: number) => ({ registered: week === WEEK, band: 1_000, index: 0, entrants: 2, played: 1, eleventh: 0, outcome: 0, total: 900 });
    writes.guild.register.mockRejectedValueOnce(refused("Joust: last joust not settled"));
    await source.register(PLAYER);
    expect(writes.guild.settle).toHaveBeenCalledWith(WEEK, GUILD);
    expect(writes.guild.register).toHaveBeenCalledTimes(2);
  });

  it("shows last week's result before anyone settles it, by the contract's rules on the totals", async () => {
    const { source, indexer } = fakeChain();
    const read = indexer.joustWeek;
    indexer.joustWeek = async (week: number, guildId: number) => {
      const a = await read(week, guildId);
      return { ...a, side: a.side && { ...a.side, settlement: null }, opponent: a.opponent && { ...a.opponent, settlement: null } };
    };
    const { result } = await source.state(PLAYER);
    expect(result).toMatchObject({ week: WEEK - 1, outcome: "win", ratingBefore: 1_040, ratingAfter: 1_040 + joustRatingChange(1_040, 1_000, "win"), cobbles: 50, claimed: false });
  });
});
