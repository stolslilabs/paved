import { ViewError, tournamentContext, type wire } from "@paved/chain";
import {
  TOURNAMENT_BYE,
  TOURNAMENT_CHAMPION_COBBLES,
  TOURNAMENT_COBBLES,
  TOURNAMENT_LEAGUES,
  TOURNAMENT_ROUNDS,
  TOURNAMENT_SEATS,
  TOURNAMENT_VACANT,
  tournamentFirstRound,
  tournamentGameOf,
  tournamentNextRound,
  tournamentWinner,
  type TournamentGame,
  type TournamentPhase,
} from "@paved/game-core";
import type {
  TournamentGameRecord,
  TournamentGameResult,
  TournamentMatch,
  TournamentPlayed,
  TournamentPlayer,
  TournamentRun,
  TournamentSource,
  TournamentStatus,
  TournamentStep,
} from "../tournament-source";
import { afterStep, noGame, once, type PlayChain } from "./play";
import { playTrial, trialRecord } from "./puzzle";

// The Tournament on chain (#1329): `Tournament`'s calendar and entrants, its games `Trial`'s in the round's context
// (`tournamentContext(week, round)`), and the brackets from the Rust indexer (`/v1/tournament/weeks/*`): the contract stores no
// bracket, only each player's slot and each duel. A bracket is played again here as the mock plays its own (`mock/tournament.ts`):
// its seats from the draw, each round whose day is over sending its winners on by game-core's rules (the contract's).

const DAY_S = 86_400;

/** The end of the UTC day of `seconds`: a round's end (a round is its day). */
const dayEnd = (seconds: number): number => (Math.floor(seconds / DAY_S) + 1) * DAY_S;

/** A player of a bracket: their indexer name (a player with no name is "Player"); every one of them has a profile on chain. */
const shown = (player: string, name: string | null): TournamentPlayer => ({ address: player, name: name ?? "Player", profile: true });

/** A bracket of the indexer's, played again up to the rounds whose day is over. */
interface Bracket {
  players: TournamentPlayer[];
  /** `rounds[0]` is the draw's seats (round 1's); `rounds[r]` the seats round `r` sent on, once its day is over. */
  rounds: number[][];
  /** The game a player (by number) entered in a round, as the indexer has it. */
  gameOf(player: number, round: number): wire.KnockoutGame | null;
}

/**
 * A game as the bracket shows it: its score once `Trial` recorded it, else 0 (an open game's score is not indexed; the viewer's own
 * open game shows its live score in `open`), its end time, and whether it ended in its round.
 */
const playedOf = (g: wire.KnockoutGame | null): TournamentPlayed | null => g && { score: g.score ?? 0, at: g.time ?? 0, over: g.score !== null };

/** How a game counts once its round is over (`tournamentGameOf`): unrecorded, it counts 0 after every finished game. */
const countedOf = (g: wire.KnockoutGame | null, roundEnd: number): TournamentGame | null =>
  g && tournamentGameOf({ score: g.score ?? 0, at: g.time ?? 0, end: g.score !== null && g.time !== null ? g.time : null }, roundEnd);

function bracketOf(a: wire.KnockoutBracketAnswer, roundsOver: number, roundEnd: (round: number) => number): Bracket {
  const entrants = [...a.entrants].sort((x, y) => x.seat - y.seat);
  const players = entrants.map((e) => shown(e.player_id, e.name));
  const numberOf = new Map(entrants.map((e, i) => [BigInt(e.player_id), i]));
  const seats = new Array<number>(TOURNAMENT_SEATS).fill(TOURNAMENT_BYE);
  entrants.forEach((e, i) => (seats[e.seat] = i));
  const games = new Map(a.games.map((g) => [`${numberOf.get(BigInt(g.player_id))}:${g.round}`, g]));
  const gameOf = (player: number, round: number) => games.get(`${player}:${round}`) ?? null;
  const rounds = [seats];
  for (let round = 1; round <= Math.min(roundsOver, TOURNAMENT_ROUNDS); round++) {
    rounds.push(tournamentNextRound(rounds[round - 1]!, (p) => countedOf(gameOf(p, round), roundEnd(round))));
  }
  return { players, rounds, gameOf };
}

/** A player's path through `bracket`: each round they were in, with its duel as far as it is known (the mock's `pathOf`). */
function pathOf(b: Bracket, me: number): TournamentStep[] {
  const seat0 = b.rounds[0]!.indexOf(me);
  const path: TournamentStep[] = [];
  for (let round = 1; round <= Math.min(b.rounds.length, TOURNAMENT_ROUNDS); round++) {
    const seats = b.rounds[round - 1]!;
    const seat = seat0 >> (round - 1);
    if (seats[seat] !== me) break;
    const other = seats[seat ^ 1]!;
    const kind = other === TOURNAMENT_BYE ? "bye" : other === TOURNAMENT_VACANT ? "walkover" : "duel";
    const decided = b.rounds[round];
    path.push({
      round,
      kind,
      opponent: other >= 0 ? b.players[other]! : null,
      own: kind === "bye" ? null : playedOf(b.gameOf(me, round)),
      theirs: other >= 0 ? playedOf(b.gameOf(other, round)) : null,
      outcome: !decided ? "pending" : decided[seat >> 1] !== me ? "lost" : kind === "bye" ? "skipped" : "won",
    });
  }
  return path;
}

/** The last eight of `bracket`: the matches of the quarter-finals on, for the rounds whose seats are known (the mock's `finalsOf`). */
function finalsOf(b: Bracket): TournamentMatch[] {
  const matches: TournamentMatch[] = [];
  for (let round = 4; round <= Math.min(b.rounds.length, TOURNAMENT_ROUNDS); round++) {
    const seats = b.rounds[round - 1]!;
    const side = (p: number) => (p >= 0 ? { player: b.players[p]!, score: b.gameOf(p, round)?.score ?? null } : null);
    for (let i = 0; i < seats.length; i += 2) {
      const through = b.rounds[round]?.[i / 2];
      matches.push({ round, a: side(seats[i]!), b: side(seats[i + 1]!), winner: through === undefined || through < 0 ? null : through === seats[i] ? "a" : "b" });
    }
  }
  return matches;
}

export function chainTournament(chain: PlayChain): TournamentSource {
  const { tournament, trial } = chain.views;

  /** The calendar now: the week, today's round (0 Monday, the registration) and the phase. */
  const today = async () => {
    const now = await chain.now();
    const clock = await tournament.clock(now);
    return { now, week: clock.period, round: clock.day, phase: (clock.phase >= 1 ? "rounds" : "registration") as TournamentPhase };
  };

  /** The end of round `round` of `week`, from today's: the rounds are the week's days. */
  const roundEndOf = (now: number, current: { week: number; round: number }) => (week: number, round: number) =>
    dayEnd(now) + ((week - current.week) * 7 + round - current.round) * DAY_S;

  /** `player`'s run of `week` (null: not in it, or not drawn yet), its rounds over by `roundsOver`. */
  const runOf = async (week: number, player: string, roundsOver: number, roundEnd: (round: number) => number): Promise<{ run: TournamentRun; groupPlayers: number } | null> => {
    const answer = await chain.indexer().tournamentWeek(week, player);
    const own = answer.run;
    if (!own?.seat) return null;
    const { seat } = own;
    const bracket = bracketOf(await chain.indexer().tournamentBracket(week, seat.into, seat.bracket), roundsOver, roundEnd);
    const me = bracket.rounds[0]![seat.seat]!;
    const path = pathOf(bracket, me);
    const last = path[path.length - 1];
    if (!last) return null;
    const champion = bracket.rounds.length > TOURNAMENT_ROUNDS && bracket.rounds[TOURNAMENT_ROUNDS]![0] === me;
    const status: TournamentStatus = champion ? "champion" : last.outcome !== "pending" ? "out" : last.kind === "bye" ? "waiting" : !last.own ? "to-play" : last.own.over ? "played" : "playing";
    const openGame = status === "playing" ? bracket.gameOf(me, last.round) : null;
    const open = openGame ? { id: openGame.game_id, score: (await trial.game(openGame.game_id)).score } : null;
    const played = path.some((s) => s.own !== null);
    const cobbles = own.claim?.cobbles ?? (!played ? 0 : champion ? TOURNAMENT_CHAMPION_COBBLES : (TOURNAMENT_COBBLES[last.round - 1] ?? 0));
    const over = status === "out" || status === "champion";
    const claimed = own.claim !== null;
    const run: TournamentRun = {
      week,
      league: TOURNAMENT_LEAGUES[seat.into] ?? TOURNAMENT_LEAGUES[0],
      registeredIn: TOURNAMENT_LEAGUES[own.group] ?? TOURNAMENT_LEAGUES[0],
      bracket: seat.bracket + 1,
      brackets: seat.brackets,
      players: seat.size,
      path,
      status,
      reached: last.round,
      firstDuel: tournamentFirstRound(bracket.rounds[0]!, seat.seat),
      open,
      cobbles,
      claimable: over && cobbles > 0 && !claimed,
      claimed,
      finals: finalsOf(bracket),
    };
    return { run, groupPlayers: seat.players };
  };

  /** The run of `week` as of now: the rounds over are those before today's (every one of a past week). */
  const runAt = async (week: number, player: string) => {
    const t = await today();
    const end = roundEndOf(t.now, t);
    const roundsOver = week < t.week ? TOURNAMENT_ROUNDS : week === t.week ? t.round - 1 : 0;
    return runOf(week, player, roundsOver, (round) => end(week, round));
  };

  const game = async (gameId: number): Promise<TournamentGameRecord> => {
    const { game: view, ...record } = await trialRecord(trial, gameId, "Tournament");
    // The game's week and round: the calendar at its start (a round is its day).
    const clock = await tournament.clock(view.startTime);
    const week = clock.period;
    const round = clock.day;
    const deckSeed = await trial.deckSeed(tournamentContext(week, round));
    // The opponent's score as the bracket has it; null when the indexer cannot say (none, or not reached).
    const step = await runAt(week, view.playerId)
      .then((found) => found?.run.path.find((s) => s.round === round) ?? null)
      .catch(() => null);
    return { ...record, deckSeed, week, round, endsAt: dayEnd(view.startTime), target: step?.theirs?.score ?? null };
  };

  return {
    async state(viewer) {
      const t = await today();
      const deckSeed = t.round === 0 ? null : await trial.deckSeed(tournamentContext(t.week, t.round));
      const base = { week: t.week, phase: t.phase, round: t.round, endsAt: dayEnd(t.now), deckSeed };
      // Without a viewer, or before they register, the chain does not know their league (`Matchmaker`'s, not read here): no league,
      // no entrants counted.
      if (viewer === null) return { ...base, league: null, registered: false, entrants: 0, run: null, last: null };
      const entrant = await tournament.entrant(viewer, t.week);
      const [run, last] = await Promise.all([runAt(t.week, viewer), runAt(t.week - 1, viewer)]);
      const entrants = run ? run.groupPlayers : entrant.registered ? await tournament.count(t.week, entrant.group) : 0;
      return {
        ...base,
        league: run ? run.run.league : entrant.registered ? (TOURNAMENT_LEAGUES[entrant.group] ?? null) : null,
        registered: entrant.registered,
        entrants,
        run: run?.run ?? null,
        last: last?.run ?? null,
      };
    },

    game,

    async result(gameId): Promise<TournamentGameResult> {
      const view = await trial.game(gameId);
      if (BigInt(view.playerId) === 0n) throw noGame("Tournament");
      if (!view.over) throw new ViewError("not-available", "Tournament: the game is not over");
      const clock = await tournament.clock(view.startTime);
      const round = clock.day;
      const step = (await runAt(clock.period, view.playerId))?.run.path.find((s) => s.round === round);
      const own: TournamentGame = { score: view.score, at: view.endTime };
      const theirs = step?.theirs ? { score: step.theirs.score, at: step.theirs.at } : null;
      const standing = !step ? "lost" : step.outcome === "won" ? "won" : step.outcome === "lost" ? "lost" : step.kind === "duel" && !step.theirs ? "waiting" : tournamentWinner(own, theirs) === "a" ? "ahead" : "behind";
      return {
        gameId,
        score: view.score,
        round,
        opponent: step?.opponent ?? null,
        theirs: step?.theirs ?? null,
        standing,
        secures: round >= TOURNAMENT_ROUNDS ? TOURNAMENT_CHAMPION_COBBLES : (TOURNAMENT_COBBLES[round] ?? 0),
      };
    },

    async register() {
      await chain.writes().tournament.register();
    },

    // A week's games start once it is drawn (`Tournament: not drawn`): anyone may draw it once registration closes, so the first
    // game of the week draws it (another player's draw first is the state wanted).
    async start() {
      const t = await today();
      const writes = chain.writes();
      const { gameId } = await afterStep(
        () => writes.trial.start(tournamentContext(t.week, t.round)),
        { reason: "not-drawn", revert: "Tournament: not drawn" },
        () => once(() => writes.tournament.draw(t.week), { reason: "drawn", revert: "Tournament: already drawn" }),
      );
      return game(gameId);
    },

    async play(_player, gameId, move) {
      return playTrial(chain, gameId, move);
    },

    async claim(_player, week) {
      const { cobbles } = await chain.writes().tournament.claim(week);
      return { cobbles };
    },
  };
}
