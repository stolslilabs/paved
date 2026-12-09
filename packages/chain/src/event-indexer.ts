import { IndexerError, indexerPlayerId, type IndexerAnswer, type IndexerClient } from "./indexer";
import type {
  ExpeditionBoardAnswer,
  ExpeditionStandingAnswer,
  ExpeditionWeekAnswer,
  JoustGameAnswer,
  JoustRankingAnswer,
  JoustWeekAnswer,
  KnockoutBracketAnswer,
  KnockoutWeekAnswer,
  PlayerPuzzlePrizesAnswer,
  PlayerTrialPrizesAnswer,
  PuzzleResultAnswer,
  PuzzleStandingAnswer,
  TrialGameAnswer,
} from "./wire";

// The Rust indexer's routes of the Puzzle and the weekly events (#1229, `docs/architecture/services.md` 8.2), read with their wire
// types (`wire.ts`) through `IndexerClient.wire`. Each route's path and parameters are built here only; the answer is the route's,
// as is: the app's sources map it to their scene types. The TypeScript indexer serves none of them (`packages/indexer`, frozen
// since #1216): on a deployment indexed by it, each read is a 404 (`not-found`) and the sources say `unavailable`.

/** A period or an id in a path: a non-negative safe integer. */
function id(value: number, what: string): string {
  if (!Number.isSafeInteger(value) || value < 0) throw new IndexerError("rejected", `Not a ${what}: ${value}`);
  return String(value);
}

/** A player id in a query (`viewer`), or undefined for none. */
const viewer = (player: string | null | undefined): string | undefined => (player ? indexerPlayerId(player) : undefined);

/** The data of an answer, its envelope dropped. */
const data = async <T>(answer: Promise<IndexerAnswer<T>>): Promise<T> => (await answer).data;

export class EventIndexer {
  constructor(private readonly indexer: Pick<IndexerClient, "wire">) {}

  // Trial and the Puzzle

  /** A game of `Trial`: its context, deck seed, start and end. 404 (`not-found`) for no game, or a pruned one. */
  trialGame(gameId: number): Promise<TrialGameAnswer> {
    return data(this.indexer.wire<TrialGameAnswer>(`/v1/trial/games/${id(gameId, "game id")}`));
  }

  trialPrizes(player: string): Promise<PlayerTrialPrizesAnswer> {
    return data(this.indexer.wire<PlayerTrialPrizesAnswer>(`/v1/players/${indexerPlayerId(player)}/trial/prizes`));
  }

  /** A Puzzle day's ranking (`day` null: the served block's) as `viewer` sees it. */
  puzzleStanding(params: { day: number | null; viewer?: string | null; limit?: number; offset?: number }): Promise<PuzzleStandingAnswer> {
    return data(
      this.indexer.wire<PuzzleStandingAnswer>("/v1/puzzle/standing", {
        day: params.day === null ? undefined : id(params.day, "day"),
        viewer: viewer(params.viewer),
        limit: params.limit,
        offset: params.offset,
      }),
    );
  }

  /** A finished Puzzle game's effect on its player's day. */
  puzzleResult(gameId: number): Promise<PuzzleResultAnswer> {
    return data(this.indexer.wire<PuzzleResultAnswer>(`/v1/puzzle/games/${id(gameId, "game id")}`));
  }

  /** The days the player won, the newest first, each claimed or not. */
  puzzlePrizes(player: string): Promise<PlayerPuzzlePrizesAnswer> {
    return data(this.indexer.wire<PlayerPuzzlePrizesAnswer>(`/v1/players/${indexerPlayerId(player)}/puzzle/prizes`));
  }

  // The Tournament

  tournamentWeek(week: number, player?: string | null): Promise<KnockoutWeekAnswer> {
    return data(this.indexer.wire<KnockoutWeekAnswer>(`/v1/tournament/weeks/${id(week, "week")}`, { viewer: viewer(player) }));
  }

  tournamentBracket(week: number, into: number, bracket: number): Promise<KnockoutBracketAnswer> {
    return data(this.indexer.wire<KnockoutBracketAnswer>(`/v1/tournament/weeks/${id(week, "week")}/brackets/${id(into, "group")}/${id(bracket, "bracket")}`));
  }

  // The Joust

  joustWeek(week: number, guild: number, player?: string | null): Promise<JoustWeekAnswer> {
    return data(this.indexer.wire<JoustWeekAnswer>(`/v1/joust/weeks/${id(week, "week")}/guilds/${id(guild, "guild id")}`, { viewer: viewer(player) }));
  }

  joustRanking(params: { limit?: number; offset?: number; guild?: number | null } = {}): Promise<JoustRankingAnswer> {
    return data(this.indexer.wire<JoustRankingAnswer>("/v1/joust/ranking", { limit: params.limit, offset: params.offset, guild: params.guild ?? undefined }));
  }

  joustGame(gameId: number): Promise<JoustGameAnswer> {
    return data(this.indexer.wire<JoustGameAnswer>(`/v1/joust/games/${id(gameId, "game id")}`));
  }

  // The Expedition

  expeditionWeek(week: number, player?: string | null): Promise<ExpeditionWeekAnswer> {
    return data(this.indexer.wire<ExpeditionWeekAnswer>(`/v1/expedition/weeks/${id(week, "week")}`, { viewer: viewer(player) }));
  }

  expeditionBoard(week: number, player: string): Promise<ExpeditionBoardAnswer> {
    return data(this.indexer.wire<ExpeditionBoardAnswer>(`/v1/expedition/weeks/${id(week, "week")}/players/${indexerPlayerId(player)}`));
  }

  expeditionStanding(week: number, params: { limit?: number; offset?: number; viewer?: string | null } = {}): Promise<ExpeditionStandingAnswer> {
    return data(
      this.indexer.wire<ExpeditionStandingAnswer>(`/v1/expedition/weeks/${id(week, "week")}/standing`, { limit: params.limit, offset: params.offset, viewer: viewer(params.viewer) }),
    );
  }
}
