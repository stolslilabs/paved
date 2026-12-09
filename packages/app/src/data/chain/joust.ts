import { ViewError, joustContext, type GuildViews, type wire } from "@paved/chain";
import {
  GUILD_RANK,
  JOUST_GAMES,
  JOUST_LOSS_COBBLES,
  JOUST_WIN_COBBLES,
  joustBoostOf,
  joustEndsAt,
  joustExpected,
  joustOpensAt,
  type GuildEmblem,
  type JoustOutcome,
  type JoustPhase,
} from "@paved/game-core";
import type { JoustGameRecord, JoustGameResult, JoustGuild, JoustRanking, JoustResult, JoustSide, JoustSource, JoustState } from "../joust-source";
import { chainProfile, noGame, type PlayChain } from "./play";
import { playTrial, trialRecord } from "./puzzle";

// The Joust on chain (#1329): `Guild`'s weeks, teams and jousters, its games `Trial`'s in the Joust's context (`joustContext(week,
// day)`, the week's boost the context's), and the Rust indexer's routes for what the contract keeps no list of: a side's top ten and
// totals, the viewer's place, the settlements and the ranking (`/v1/joust/*`), and a guild's name and members (`/v1/guilds/{id}`).

/** The ranking's page: the indexer's largest (`LIMIT_MAX`). */
const RANKING_LIMIT = 100;

/** `Guild`'s outcomes by the indexer's code (`JOUST_OUTCOME`). */
const OUTCOMES: Record<number, JoustOutcome | "bye"> = { 1: "win", 2: "loss", 3: "draw", 4: "bye" };

/** An emblem's four bytes, low first (`guild::rules::emblem_valid`): the icon, the shield's two colours, the charge's colour. */
export const emblemOf = (word: number): GuildEmblem => ({ icon: word & 0xff, primary: (word >>> 8) & 0xff, secondary: (word >>> 16) & 0xff, charge: (word >>> 24) & 0xff });

/** A guild as the Joust shows it; a guild the indexer has no name for (gone, or not indexed yet) is named by its id. */
const shownGuild = (id: number, name: string | null, emblem: number | null): JoustGuild => ({ id, name: name ?? `Guild ${id}`, emblem: emblemOf(emblem ?? 0) });

/** The Cobbles an outcome pays each jouster who played: a win's and a bye's, else the losers' (a draw's too), as `joust::rules::cobbles`. */
const cobblesOf = (outcome: JoustOutcome | "bye"): number => (outcome === "win" || outcome === "bye" ? JOUST_WIN_COBBLES : JOUST_LOSS_COBBLES);

/**
 * A side of a match from the indexer's. `jousters` is the members who finished a game (the indexer counts no game entered and
 * unfinished); `gamesLeft` is the games its `members` (the roster as the guild stands now: the chain keeps the one of the draw only
 * as a count of games) have not entered.
 */
function sideOf(side: wire.JoustSide, members: number): JoustSide {
  return {
    guild: shownGuild(side.guild_id, side.name, side.emblem),
    rating: side.rating,
    total: side.total,
    jousters: side.played,
    gamesLeft: Math.max(0, members * JOUST_GAMES - side.games),
    top: side.top.map((j) => ({ profile: chainProfile(j.player_id, j.name), best: j.best, played: Math.min(JOUST_GAMES, j.games) })),
  };
}

export function chainJoust(chain: PlayChain): JoustSource {
  const { guild, trial } = chain.views;

  /** A guild's members since before `opensAt` (those who may joust that week), from the indexer; 0 for a guild it does not know. */
  const eligibleOf = async (guildId: number, opensAt: number): Promise<number> => {
    const answer = await chain
      .indexer()
      .guild(guildId)
      .catch(() => null);
    return answer ? answer.members.filter((m) => m.joined_at < opensAt).length : 0;
  };

  /** A week's times: `Guild.joust_week`'s once a guild registered, else the client's calendar (the contract's default). */
  const timesOf = async (views: GuildViews, week: number): Promise<{ opensAt: number; endsAt: number }> => {
    const w = await views.joustWeek(week);
    return { opensAt: w.opens || joustOpensAt(week), endsAt: w.ends || joustEndsAt(week) };
  };

  /** The joust of `week` of guild `guildId` as `viewer` lived it, once settled; null: it did not joust, or is not settled. */
  const resultOf = async (week: number, guildId: number, viewer: string): Promise<JoustResult | null> => {
    const a = await chain.indexer().joustWeek(week, guildId, viewer);
    const side = a.side;
    const settled = side?.settlement;
    if (!side || !settled) return null;
    const outcome = OUTCOMES[settled.outcome] ?? "bye";
    const theirs = a.opponent;
    const me = a.me && a.me.guild_id === guildId ? a.me : null;
    const champion = side.top[0];
    return {
      week,
      own: { guild: shownGuild(side.guild_id, side.name, side.emblem), total: side.total },
      opponent: theirs ? { guild: shownGuild(theirs.guild_id, theirs.name, theirs.emblem), total: theirs.total } : null,
      outcome,
      ratingBefore: settled.before,
      ratingAfter: settled.after,
      expected: theirs ? joustExpected(side.rating, theirs.rating) : 1,
      best: me?.best ?? null,
      place: me?.place ?? null,
      champion: champion ? { name: champion.name ?? "A jouster", score: champion.best } : null,
      cobbles: me?.claim?.cobbles ?? (me?.best != null ? cobblesOf(outcome) : 0),
      claimed: me?.claim != null,
    };
  };

  /** A game's week, day and guild, from its start: the calendar at that second (no indexer needed). */
  const contextOf = async (start: number) => {
    const clock = await guild.clock(start);
    return { week: clock.period, day: clock.day };
  };

  const game = async (gameId: number): Promise<JoustGameRecord> => {
    const { game: view, ...record } = await trialRecord(trial, gameId, "Joust");
    const { week, day } = await contextOf(view.startTime);
    const [jouster, deckSeed, { endsAt }] = await Promise.all([guild.jouster(view.playerId, week), trial.deckSeed(joustContext(week, day)), timesOf(guild, week)]);
    // The game's number among its player's of the week: the indexer's; just after its start (not indexed yet), the games entered so far.
    const number = await chain
      .indexer()
      .joustGame(gameId)
      .then((a) => a.game)
      .catch(() => jouster.games);
    return { ...record, deckSeed, week, guild: jouster.guild, boost: joustBoostOf(week), game: Math.max(1, number), endsAt };
  };

  return {
    async state(viewer) {
      const now = await chain.now();
      const clock = await guild.clock(now);
      const week = clock.period;
      const phase: JoustPhase = clock.phase >= 1 ? "live" : "registration";
      const [{ opensAt, endsAt }, deckSeed] = await Promise.all([timesOf(guild, week), trial.deckSeed(joustContext(week, clock.day))]);
      const base = { week, phase, boost: joustBoostOf(week), opensAt, endsAt, deckSeed };
      if (viewer === null) return { ...base, guild: null, registered: false, match: null, me: null, result: null };

      const [membership, lastJouster] = await Promise.all([guild.membership(viewer), guild.jouster(viewer, week - 1)]);
      // Last week's result: the guild the viewer's games recorded, else their guild now.
      const lastGuild = lastJouster.games > 0 ? lastJouster.guild : membership.guild;
      const result = lastGuild ? await resultOf(week - 1, lastGuild, viewer) : null;
      if (membership.guild === 0) return { ...base, guild: null, registered: false, match: null, me: null, result };

      const id = membership.guild;
      const [view, rating, team, info] = await Promise.all([
        guild.guild(id),
        guild.rating(id),
        guild.team(week, id),
        chain
          .indexer()
          .guild(id)
          .catch(() => null),
      ]);
      const members = info ? info.members.filter((m) => m.joined_at < opensAt).length : 0;
      const shown: JoustState["guild"] = {
        ...shownGuild(id, info?.guild.name ?? null, view.emblem),
        rating,
        members,
        canRegister: membership.rank >= GUILD_RANK.officer,
      };
      let match: JoustState["match"] = null;
      let me: JoustState["me"] = null;
      if (phase === "live" && team.registered) {
        const [a, jouster] = await Promise.all([chain.indexer().joustWeek(week, id, viewer), guild.jouster(viewer, week)]);
        if (a.side) {
          const opponent = a.opponent ? sideOf(a.opponent, await eligibleOf(a.opponent.guild_id, opensAt)) : null;
          match = { own: sideOf(a.side, members), opponent, expected: a.opponent ? joustExpected(a.side.rating, a.opponent.rating) : 1 };
        }
        const eligible = membership.joinedAt < opensAt;
        const open = jouster.open && jouster.gameId !== 0 ? { id: jouster.gameId, score: (await trial.game(jouster.gameId)).score } : null;
        me = {
          eligible,
          played: jouster.games,
          left: eligible ? Math.max(0, JOUST_GAMES - jouster.games) : 0,
          best: a.me?.best ?? null,
          place: a.me?.place ?? null,
          open,
        };
      }
      return { ...base, guild: shown, registered: team.registered, match, me, result };
    },

    async ranking(viewer): Promise<JoustRanking> {
      const own = viewer === null ? 0 : (await guild.membership(viewer)).guild;
      const a = await chain.indexer().joustRanking({ limit: RANKING_LIMIT, guild: own || null });
      return {
        jousts: a.jousts,
        entries: a.entries.map((e) => ({ place: e.place, guild: shownGuild(e.guild_id, e.name, e.emblem), rating: e.rating, change: e.change })),
        own: own || null,
        peak: a.own?.peak ?? null,
      };
    },

    game,

    async result(gameId): Promise<JoustGameResult> {
      const view = await trial.game(gameId);
      if (BigInt(view.playerId) === 0n) throw noGame("Joust");
      if (!view.over) throw new ViewError("not-available", "Joust: the game is not over");
      const a = await chain.indexer().joustGame(gameId);
      const [jouster, { endsAt }] = await Promise.all([guild.jouster(view.playerId, a.week), timesOf(guild, a.week)]);
      return {
        gameId,
        score: a.score ?? view.score,
        game: a.game,
        left: Math.max(0, JOUST_GAMES - jouster.games),
        bestBefore: a.best_before,
        bestAfter: a.best_after,
        totalBefore: a.total_before ?? 0,
        totalAfter: a.total_after ?? 0,
        // From the game's end (the indexer's `recorded` lags the end by its indexing).
        late: view.endTime >= endsAt,
      };
    },

    async register() {
      const writes = chain.writes().guild;
      const { guild: id } = await guild.membership(writes.player);
      await writes.register(id);
    },

    async start() {
      const clock = await guild.clock(await chain.now());
      const { gameId } = await chain.writes().trial.start(joustContext(clock.period, clock.day));
      return game(gameId);
    },

    async play(_player, gameId, move) {
      return playTrial(chain, gameId, move);
    },

    async claim(_player, week) {
      const { cobbles } = await chain.writes().guild.claim(week);
      return { cobbles };
    },
  };
}
