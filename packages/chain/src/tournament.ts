import type { Codecs } from "./abis";
import type { DecodedEvent } from "./codec";
import { ContractReader, ContractWriter, SCHEDULE_KIND, clockAt, eventOf, hex, int, list, struct, type Clock, type Refusals } from "./contract";
import type { Deployment } from "./deployment";
import { TRIAL_KIND, trialContext } from "./trial";
import type { CallProvider } from "./views";
import type { PavedWriter, WriteResult } from "./writer";

// The weekly Tournament (#1194, `docs/architecture/tournament.md`): a player registers on the week's day 0 in their league's
// group, anyone draws the week once its registration closes (a VRF draw), each round's game is a `Trial` game of kind 3 played
// on the round's day, and the run is claimed once over. The brackets are the indexer's (`/v1/tournament/weeks/{week}`), drawn
// with the contract's rules; the contract keeps each player's slot and each duel.

/** A player's slot of a week (`entrant`): registered, the group and index, the last round reached, claimed, and the seat once drawn. */
export interface TournamentEntrant {
  registered: boolean;
  group: number;
  index: number;
  last: number;
  claimed: boolean;
  into: number;
  seat: number;
  bracket: number;
}

/** Where a registered player plays (`place_of`): the group played in, the bracket, the seat, the bracket's players; zeros before the draw. */
export interface TournamentPlace {
  into: number;
  bracket: number;
  seat: number;
  players: number;
}

/** A duel (`duel`): the game played from a side of a round, its score and end time (0: none). */
export interface TournamentDuel {
  gameId: number;
  score: number;
  time: number;
}

/** The Tournament's game of a round: a `Trial` game of kind 3, its period the week, its sub the round. */
export const tournamentContext = (week: number, round: number): bigint => trialContext({ kind: TRIAL_KIND.tournament, period: week, sub: round });

export class TournamentViews extends ContractReader {
  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs) {
    super("Tournament", provider, deployment, codecs);
  }

  /** The calendar at `now` (seconds): the week, its day, whether it is open. */
  clock(now: number): Promise<Clock> {
    return clockAt(this, SCHEDULE_KIND.tournament, now);
  }

  async entrant(player: string, week: number): Promise<TournamentEntrant> {
    const s = struct(await this.read("entrant", [player, week]));
    return {
      registered: s.registered === true,
      group: int(s.group),
      index: int(s.index),
      last: int(s.last),
      claimed: s.claimed === true,
      into: int(s.into),
      seat: int(s.seat),
      bracket: int(s.bracket),
    };
  }

  async placeOf(player: string, week: number): Promise<TournamentPlace> {
    const [into, bracket, seat, players] = list(await this.read("place_of", [player, week]));
    return { into: int(into), bracket: int(bracket), seat: int(seat), players: int(players) };
  }

  /** The players registered in `group` for `week`. */
  async count(week: number, group: number): Promise<number> {
    return int(await this.read("count", [week, group]));
  }

  /** The week's word, `0x0` until drawn. */
  async word(week: number): Promise<string> {
    return hex(await this.read("word", [week]));
  }

  async duel(week: number, into: number, bracket: number, round: number, side: number): Promise<TournamentDuel> {
    const s = struct(await this.read("duel", [week, into, bracket, round, side]));
    return { gameId: int(s.gameId), score: int(s.score), time: int(s.time) };
  }

  async drawSalt(week: number): Promise<string> {
    return hex(await this.read("draw_salt", [week]));
  }
}

export type TournamentRefusal =
  | "registered"
  | "registration-closed"
  | "registration-open"
  | "drawn"
  | "not-drawn"
  | "not-registered"
  | "not-round-day"
  | "knocked-out"
  | "bye"
  | "round-played"
  | "run-not-over"
  | "no-game"
  | "claimed";

export const TOURNAMENT_REFUSALS: Refusals<TournamentRefusal> = {
  registered: { revert: "Tournament: registered", text: "You are registered for this week already." },
  "registration-closed": { revert: "Tournament: registration closed", text: "Registration closed: it is open on the week's first day." },
  "registration-open": { revert: "Tournament: registration open", text: "The week cannot be drawn while registration is open." },
  drawn: { revert: "Tournament: already drawn", text: "This week is drawn already." },
  "not-drawn": { revert: "Tournament: not drawn", text: "This week is not drawn yet." },
  "not-registered": { revert: "Tournament: not registered", text: "You are not registered for this week." },
  "not-round-day": { revert: "Tournament: not the round day", text: "Today is not your round's day." },
  "knocked-out": { revert: "Tournament: knocked out", text: "You are out of this week's Tournament." },
  bye: { revert: "Tournament: a bye", text: "You have a bye this round: you go through without playing." },
  "round-played": { revert: "Tournament: round played", text: "You played this round already." },
  "run-not-over": { revert: "Tournament: run not over", text: "Your run is not over yet." },
  "no-game": { revert: "Tournament: no game played", text: "You played no game this week: nothing to claim." },
  claimed: { revert: "Tournament: claimed", text: "You claimed this week already." },
};

export class TournamentWrites extends ContractWriter<TournamentRefusal> {
  readonly views: TournamentViews;

  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">) {
    super("Tournament", provider, deployment, codecs, writer, TOURNAMENT_REFUSALS);
    this.views = new TournamentViews(provider, deployment, codecs);
  }

  /** Registers for this week (its day 0), in the player's league's group. */
  register(): Promise<WriteResult> {
    return this.send(() => [this.call("register")]);
  }

  /** Draws a week once its registration closed: anyone, once, its draw requested first (`draw_salt(week)`). */
  draw(week: number): Promise<WriteResult> {
    return this.send(() => [this.call("draw", [week])], () => this.views.drawSalt(week));
  }

  /** The run's Cobbles once it is over. */
  async claim(week: number): Promise<WriteResult & { cobbles: number; reached: number; champion: boolean }> {
    const result = await this.send(() => [this.call("claim", [week])]);
    const claimed = tournamentClaimedOf(result.events);
    return { ...result, cobbles: claimed?.cobbles ?? 0, reached: claimed?.reached ?? 0, champion: claimed?.champion ?? false };
  }
}

/** A `TournamentClaimed` of a receipt: the last round reached, whether the bracket was won, the Cobbles. */
export function tournamentClaimedOf(events: readonly DecodedEvent[]): { week: number; reached: number; champion: boolean; cobbles: number } | null {
  const e = eventOf(events, "TournamentClaimed");
  return e ? { week: int(e.fields.week), reached: int(e.fields.reached), champion: e.fields.champion === true, cobbles: int(e.fields.cobbles) } : null;
}

/** A `TournamentRegistered` of a receipt: the week, the group and the index. */
export function tournamentRegisteredOf(events: readonly DecodedEvent[]): { week: number; group: number; index: number } | null {
  const e = eventOf(events, "TournamentRegistered");
  return e ? { week: int(e.fields.week), group: int(e.fields.group), index: int(e.fields.index) } : null;
}
