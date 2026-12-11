import { shortString } from "starknet";
import type { Codecs } from "./abis";
import type { DecodedEvent } from "./codec";
import { ContractReader, ContractWriter, SCHEDULE_KIND, clockAt, eventOf, hex, int, list, struct, type Clock, type Refusals } from "./contract";
import type { Deployment } from "./deployment";
import { TRIAL_KIND, trialContext } from "./trial";
import type { CallProvider } from "./views";
import type { PavedWriter, WriteResult } from "./writer";

// `Guild` (#1196, #1229; `docs/architecture/joust.md`, `social.md`): the guilds (created, joined, ranked) and the weekly Joust they
// play. A guild's Officer or Leader registers it in the registration phase; anyone pairs the week once the joust opens (a VRF
// draw); each member plays at most three `Trial` games of kind 2, one a day of the joust; anyone settles a guild's joust once the
// week is over; each member who finished a game claims. The signed join requests and invitations are the social service's (S5).

/** A guild (`guild`): live, its ranks' word, its settings, its creation. */
export interface GuildView {
  live: boolean;
  joinType: number;
  minLevel: number;
  minCrowns: number;
  emblem: number;
  createdAt: number;
}

/** A player's membership (`membership`): the guild (0: none), the rank, the time joined. */
export interface Membership {
  guild: number;
  rank: number;
  joinedAt: number;
}

/** A week of the Joust (`joust_week`): its bands, whether paired, and its times. */
export interface JoustWeek {
  bands: number;
  paired: boolean;
  start: number;
  opens: number;
  ends: number;
}

/** A guild's week (`team`). */
export interface JoustTeam {
  registered: boolean;
  band: number;
  index: number;
  entrants: number;
  played: number;
  eleventh: number;
  outcome: number;
  total: number;
}

/** A player's week (`jouster`): the guild, the games, the open game, the best, the member number, claimed. */
export interface Jouster {
  guild: number;
  games: number;
  open: boolean;
  gameId: number;
  best: number;
  scored: boolean;
  member: number;
  claimed: boolean;
}

/** The Joust's games: a `Trial` game of kind 2, its period the week, its sub the day of the week. */
export const joustContext = (week: number, day: number): bigint => trialContext({ kind: TRIAL_KIND.joust, period: week, sub: day });

/** The Joust's outcomes (`joust::rules`). */
export const JOUST_OUTCOME = { win: 1, loss: 2, draw: 3, bye: 4 } as const;

/** A guild's name as the contract takes it: a short string. */
export const guildName = (name: string): string => shortString.encodeShortString(name);

export class GuildViews extends ContractReader {
  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs) {
    super("Guild", provider, deployment, codecs);
  }

  /** The Joust's calendar at `now` (seconds). */
  clock(now: number): Promise<Clock> {
    return clockAt(this, SCHEDULE_KIND.joust, now);
  }

  async guild(guildId: number): Promise<GuildView> {
    const s = struct(await this.read("guild", [guildId]));
    return { live: s.live === true, joinType: int(s.joinType), minLevel: int(s.minLevel), minCrowns: int(s.minCrowns), emblem: int(s.emblem), createdAt: int(s.createdAt) };
  }

  async membership(player: string): Promise<Membership> {
    const s = struct(await this.read("membership", [player]));
    return { guild: int(s.guild), rank: int(s.rank), joinedAt: int(s.joinedAt) };
  }

  async guildOfName(name: string): Promise<number> {
    return int(await this.read("guild_of_name", [guildName(name)]));
  }

  async joustWeek(week: number): Promise<JoustWeek> {
    const s = struct(await this.read("joust_week", [week]));
    return { bands: int(s.bands), paired: s.paired === true, start: int(s.start), opens: int(s.opens), ends: int(s.ends) };
  }

  async team(week: number, guildId: number): Promise<JoustTeam> {
    const s = struct(await this.read("team", [week, guildId]));
    return {
      registered: s.registered === true,
      band: int(s.band),
      index: int(s.index),
      entrants: int(s.entrants),
      played: int(s.played),
      eleventh: int(s.eleventh),
      outcome: int(s.outcome),
      total: int(s.total),
    };
  }

  async jouster(player: string, week: number): Promise<Jouster> {
    const s = struct(await this.read("jouster", [player, week]));
    return {
      guild: int(s.guild),
      games: int(s.games),
      open: s.open === true,
      gameId: int(s.gameId),
      best: int(s.best),
      scored: s.scored === true,
      member: int(s.member),
      claimed: s.claimed === true,
    };
  }

  /** A guild's top ten of a week: each member's number and best. */
  async top(week: number, guildId: number): Promise<{ member: number; score: number }[]> {
    return list(await this.read("top", [week, guildId])).map((p) => ({ member: int(struct(p).member), score: int(struct(p).score) }));
  }

  async rating(guildId: number): Promise<number> {
    return int(await this.read("rating", [guildId]));
  }

  /** A registered guild's opponent once paired: 0 a bye. */
  async opponentOf(week: number, guildId: number): Promise<number> {
    return int(await this.read("opponent_of", [week, guildId]));
  }

  async pairSalt(week: number): Promise<string> {
    return hex(await this.read("pair_salt", [week]));
  }
}

export type GuildRefusal =
  | "level-too-low"
  | "already-in-guild"
  | "name-taken"
  | "create-too-soon"
  | "full"
  | "requirements"
  | "rank"
  | "registered"
  | "registration-closed"
  | "last-not-settled"
  | "not-open"
  | "paired"
  | "not-paired"
  | "not-the-day"
  | "game-open"
  | "no-game-left"
  | "not-in-guild"
  | "joined-late"
  | "not-over"
  | "settled"
  | "not-settled"
  | "no-game"
  | "claimed";

export const GUILD_REFUSALS: Refusals<GuildRefusal> = {
  "level-too-low": { revert: "Guild: level too low", text: "Your level is too low for this." },
  "already-in-guild": { revert: "Guild: already in a guild", text: "You are in a guild already." },
  "name-taken": { revert: "Guild: name taken", text: "That name is taken." },
  "create-too-soon": { revert: "Guild: create too soon", text: "You can create one guild a day." },
  full: { revert: "Guild: full", text: "This guild is full." },
  requirements: { revert: "Guild: requirements", text: "You do not meet this guild's requirements." },
  rank: { revert: "Joust: officer or leader", text: "Only an Officer or the Leader can register the guild." },
  registered: { revert: "Joust: registered", text: "The guild is registered for this week already." },
  "registration-closed": { revert: "Joust: registration closed", text: "Registration for this week's Joust is closed." },
  "last-not-settled": { revert: "Joust: last joust not settled", text: "The guild's last joust is not settled yet." },
  "not-open": { revert: "Joust: joust not open", text: "The joust is not open yet." },
  paired: { revert: "Joust: already paired", text: "This week is paired already." },
  "not-paired": { revert: "Joust: not paired", text: "This week is not paired yet." },
  "not-the-day": { revert: "Joust: not the day", text: "A joust game is played on its own day." },
  "game-open": { revert: "Joust: a game is open", text: "Finish your open game first." },
  "no-game-left": { revert: "Joust: no game left", text: "You played your three games this week." },
  "not-in-guild": { revert: "Joust: in no guild", text: "Join a guild to joust." },
  "joined-late": { revert: "Joust: joined after the draw", text: "You joined after this week's pairing." },
  "not-over": { revert: "Joust: not over", text: "The week is not over yet." },
  settled: { revert: "Joust: settled", text: "This joust is settled already." },
  "not-settled": { revert: "Joust: not settled", text: "Your guild's joust is not settled yet." },
  "no-game": { revert: "Joust: no game played", text: "You finished no game this week: nothing to claim." },
  claimed: { revert: "Joust: claimed", text: "You claimed this week already." },
};

/** A guild's creation: its name (3 to 20 letters, digits and single spaces), emblem, join type and requirements. */
export interface CreateGuild {
  name: string;
  emblem: number;
  joinType: number;
  minLevel: number;
  minCrowns: number;
}

export class GuildWrites extends ContractWriter<GuildRefusal> {
  readonly views: GuildViews;

  constructor(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">) {
    super("Guild", provider, deployment, codecs, writer, GUILD_REFUSALS);
    this.views = new GuildViews(provider, deployment, codecs);
  }

  /** Creates a guild led by the player (from level 2). The receipt's `GuildCreated` names it. */
  async create(guild: CreateGuild): Promise<WriteResult & { guildId: number }> {
    const result = await this.send(() => [this.call("create", [guildName(guild.name), guild.emblem, guild.joinType, guild.minLevel, guild.minCrowns])]);
    const created = eventOf(result.events, "GuildCreated");
    if (!created) throw new Error("Guild.create: no GuildCreated in the receipt");
    return { ...result, guildId: int(created.fields.guildId) };
  }

  /** Joins an Open guild whose requirements the player meets. */
  join(guildId: number): Promise<WriteResult> {
    return this.send(() => [this.call("join", [guildId])]);
  }

  leave(): Promise<WriteResult> {
    return this.send(() => [this.call("leave")]);
  }

  /** Registers the guild for this week's Joust: its Officer or Leader. */
  register(guildId: number): Promise<WriteResult> {
    return this.send(() => [this.call("register", [guildId])]);
  }

  /** Pairs a week once its joust opens: anyone, once, its draw requested first (`pair_salt(week)`). */
  pair(week: number): Promise<WriteResult> {
    return this.send(() => [this.call("pair", [week])], () => this.views.pairSalt(week));
  }

  /** Settles a guild's joust and its opponent's once the week is over: anyone. */
  settle(week: number, guildId: number): Promise<WriteResult> {
    return this.send(() => [this.call("settle", [week, guildId])]);
  }

  /** The player's Cobbles of a settled week. */
  async claim(week: number): Promise<WriteResult & { cobbles: number }> {
    const result = await this.send(() => [this.call("claim", [week])]);
    return { ...result, cobbles: int(eventOf(result.events, "JoustClaimed")?.fields.cobbles) };
  }
}

/** A `JoustSettled` of a receipt for `guildId`: the opponent, the total, the outcome and the ratings. */
export function joustSettledOf(events: readonly DecodedEvent[], guildId: number): { opponent: number; outcome: number; before: number; after: number } | null {
  const e = events.find((x) => x.name === "JoustSettled" && int(x.fields.guildId) === guildId);
  return e ? { opponent: int(e.fields.opponent), outcome: int(e.fields.outcome), before: int(e.fields.before), after: int(e.fields.after) } : null;
}

/** A guild's name back from its felt (a `GuildCreated`'s `name`). */
export const guildNameOf = (felt: string): string => shortString.decodeShortString(hex(felt));
