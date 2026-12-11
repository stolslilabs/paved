import { describe, expect, it, vi } from "vitest";
import { SeededChallenge, TOURNAMENT_COBBLES } from "@paved/game-core";
import { RefusedError, WriteError, tournamentContext, type DrawView, type EventIndexer, type EventViews, type EventWrites, type TrialGame, type TrialTile, type wire } from "@paved/chain";
import { chainTournament } from "../src/data/chain/tournament";
import type { PlayChain } from "../src/data/chain/play";

// The Tournament on chain (#1329): the calendar and the entrants are `Tournament`'s, the bracket the indexer's, played again round by
// round as the mock's; the games are `Trial`'s in the round's context. Fakes answer fixtures: four players seated 0 to 3 of a bracket
// of the Silver group, the viewer at seat 0.

const FIRST_MONDAY = 345_600;
const WEEK_S = 604_800;
const DAY = 86_400;
const WEEK = 2_978;
const ME = "0xa11ce";
const GAME = 55;
const weekStart = FIRST_MONDAY + WEEK * WEEK_S;
const at = (day: number, second = 3_600) => weekStart + day * DAY + second;

const clockOf = (t: number) => {
  const day = Math.floor(((t - FIRST_MONDAY) % WEEK_S) / DAY);
  return { period: Math.floor((t - FIRST_MONDAY) / WEEK_S), phase: day >= 1 ? 1 : 0, day, open: true };
};

const PLAYERS = [ME, "0xb0b", "0xca7", "0xd0d"];
const NAMES = ["alice", "bob", null, "dora"];

/** A game of the bracket: `score` null for one open (or unfinished at its round's end). */
const knock = (round: number, seat: number, score: number | null, id = 100 + round * 10 + seat): wire.KnockoutGame => ({
  round,
  side: seat >> (round - 1),
  player_id: PLAYERS[seat]!,
  name: NAMES[seat] ?? null,
  game_id: id,
  score,
  time: score === null ? null : at(round, 7_200 + seat),
});

function fakeChain(now: number, games: wire.KnockoutGame[]) {
  const game = new SeededChallenge(0x5eedn, BigInt(ME), 0xdecn);
  const trial = {
    game: async (): Promise<TrialGame> => ({ id: GAME, playerId: ME, startTime: at(2, 60), endTime: game.over ? at(2, 600) : 0, expiresAt: 0, ...game.view() }),
    tiles: async (): Promise<TrialTile[]> => game.tiles().filter((t) => t.status !== 3),
    draw: async (): Promise<DrawView> => ({ gameId: GAME, salt: "0x1", ...game.draw() }),
    deckSeed: async (context: bigint) => `0x${context.toString(16)}`,
  };
  const tournament = {
    clock: async (t: number) => clockOf(t),
    entrant: async (_p: string, week: number) => ({ registered: week === WEEK, group: 3, index: 0, last: 0, claimed: false, into: 3, seat: 0, bracket: 0 }),
    count: async () => 4,
  };
  const indexer = {
    tournamentWeek: async (week: number) => ({
      week,
      groups: [0, 0, 0, 4, 0, 0, 0, 0, 0],
      drawn: true,
      run: week === WEEK ? { player_id: ME, group: 3, index: 0, seat: { into: 3, bracket: 0, seat: 0, size: 4, brackets: 1, players: 4 }, steps: [], claim: null } : null,
    }),
    tournamentBracket: vi.fn(async () => ({ week: WEEK, into: 3, bracket: 0, entrants: PLAYERS.map((p, seat) => ({ seat, player_id: p, name: NAMES[seat] ?? null })), games })),
  };
  const writes = {
    tournament: { register: vi.fn(async () => ({})), claim: vi.fn(async () => ({ cobbles: 10 })), draw: vi.fn(async () => ({})) },
    trial: { start: vi.fn(async () => ({ gameId: GAME })), build: vi.fn(async () => ({})), discard: vi.fn(async () => ({})), surrender: vi.fn(async () => ({})) },
  };
  const play: PlayChain = {
    views: { trial, tournament } as unknown as EventViews,
    writes: () => writes as unknown as EventWrites,
    indexer: () => indexer as unknown as EventIndexer,
    now: async () => now,
  };
  return { game, writes, indexer, source: chainTournament(play) };
}

/** Round 1 played: the viewer beat bob, dora beat the nameless player. */
const ROUND_1 = [knock(1, 0, 300), knock(1, 1, 200), knock(1, 2, 100), knock(1, 3, 150)];

describe("the Tournament on chain (#1329)", () => {
  it("reads the registration day: no deck, the viewer registered in their group, no run before the draw", async () => {
    const { source } = fakeChain(at(0), []);
    const state = await source.state(ME);
    expect(state).toMatchObject({ week: WEEK, phase: "registration", round: 0, endsAt: weekStart + DAY, deckSeed: null, league: "Silver", registered: true, entrants: 4, last: null });
  });

  it("plays the bracket again from the indexer's games: a round won, today's duel to play", async () => {
    const { source } = fakeChain(at(2), ROUND_1);
    const state = await source.state(ME);
    expect(state).toMatchObject({ phase: "rounds", round: 2, deckSeed: `0x${tournamentContext(WEEK, 2).toString(16)}`, league: "Silver", entrants: 4 });
    expect(state.run).toMatchObject({ league: "Silver", registeredIn: "Silver", bracket: 1, brackets: 1, players: 4, status: "to-play", reached: 2, firstDuel: 1, open: null, cobbles: TOURNAMENT_COBBLES[1] });
    expect(state.run!.path).toEqual([
      { round: 1, kind: "duel", opponent: { address: "0xb0b", name: "bob", profile: true }, own: { score: 300, at: at(1, 7_200), over: true }, theirs: { score: 200, at: at(1, 7_201), over: true }, outcome: "won" },
      { round: 2, kind: "duel", opponent: { address: "0xd0d", name: "dora", profile: true }, own: null, theirs: null, outcome: "pending" },
    ]);
  });

  it("shows the open game, then the final standing once the rounds go on: a bye skips, the run goes on", async () => {
    const playing = fakeChain(at(2), [...ROUND_1, knock(2, 0, null, GAME), knock(2, 3, 250)]);
    const run = (await playing.source.state(ME)).run!;
    expect(run.status).toBe("playing");
    expect(run.open).toEqual({ id: GAME, score: playing.game.view().score });
    expect(run.path[1]).toMatchObject({ theirs: { score: 250, over: true }, outcome: "pending" });

    const later = fakeChain(at(3), [...ROUND_1, knock(2, 0, 400, GAME), knock(2, 3, 250)]);
    const after = (await later.source.state(ME)).run!;
    expect(after.path.map((s) => [s.round, s.kind, s.outcome])).toEqual([
      [1, "duel", "won"],
      [2, "duel", "won"],
      [3, "bye", "pending"],
    ]);
    expect(after.status).toBe("waiting");
  });

  it("starts today's round's game in its context and reads it with its target", async () => {
    const { source, writes } = fakeChain(at(2), [...ROUND_1, knock(2, 3, 250)]);
    const record = await source.start(ME);
    expect(writes.trial.start).toHaveBeenCalledWith(tournamentContext(WEEK, 2));
    expect(record).toMatchObject({ id: GAME, week: WEEK, round: 2, endsAt: weekStart + 3 * DAY, target: 250, deckSeed: `0x${tournamentContext(WEEK, 2).toString(16)}` });
  });

  it("refuses an open game's result; a finished one stands against the opponent's", async () => {
    const { source, game } = fakeChain(at(2), [...ROUND_1, knock(2, 3, 1_000_000)]);
    await expect(source.result(GAME)).rejects.toMatchObject({ kind: "not-available" });
    game.play({ kind: "surrender" });
    expect(await source.result(GAME)).toMatchObject({ gameId: GAME, round: 2, standing: "behind", opponent: { address: "0xd0d" }, secures: TOURNAMENT_COBBLES[2] });
  });

  it("registers and claims through Tournament", async () => {
    const { source, writes } = fakeChain(at(0), []);
    await source.register(ME);
    expect(writes.tournament.register).toHaveBeenCalled();
    expect(await source.claim(ME, WEEK - 1)).toEqual({ cobbles: 10 });
    expect(writes.tournament.claim).toHaveBeenCalledWith(WEEK - 1);
  });

  // The week's draw, which anyone sends once registration closes and every game asks first: the client sends it (#1329).
  it("draws the week before its first game when nobody has, and starts again", async () => {
    const { source, writes } = fakeChain(at(2), [...ROUND_1, knock(2, 3, 250)]);
    writes.trial.start.mockRejectedValueOnce(new WriteError("Transaction execution has failed: Tournament: not drawn"));
    expect(await source.start(ME)).toMatchObject({ id: GAME });
    expect(writes.tournament.draw).toHaveBeenCalledWith(WEEK);
    expect(writes.trial.start).toHaveBeenCalledTimes(2);
  });

  it("starts when another player drew the week first; a drawn week is never drawn again", async () => {
    const { source, writes } = fakeChain(at(2), [...ROUND_1, knock(2, 3, 250)]);
    writes.trial.start.mockRejectedValueOnce(new WriteError("Transaction execution has failed: Tournament: not drawn"));
    writes.tournament.draw.mockRejectedValueOnce(new RefusedError("Tournament", "drawn", "This week is drawn already.", "0x1"));
    expect(await source.start(ME)).toMatchObject({ id: GAME });
    await source.start(ME);
    expect(writes.tournament.draw).toHaveBeenCalledTimes(1);
  });
});
