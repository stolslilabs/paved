import { IndexerError, indexerPlayerId, type IndexerAnswer, type IndexerClient } from "./indexer";
import type {
  ColossusBoardAnswer,
  ColossusBuildersAnswer,
  ColossusWeekAnswer,
  ExpeditionBoardAnswer,
  ExpeditionStandingAnswer,
  ExpeditionWeekAnswer,
  GuildAnswer,
  JoustGameAnswer,
  JoustRankingAnswer,
  JoustWeekAnswer,
  KnockoutBracketAnswer,
  KnockoutWeekAnswer,
  MasterpieceBoardAnswer,
  MasterpieceRankingAnswer,
  MasterpieceWeekAnswer,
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

  /** A live guild (`/v1/guilds/{id}`, #1230): its name, emblem and members, which the Joust's screens show. 404 for none. */
  guild(guildId: number): Promise<GuildAnswer> {
    return data(this.indexer.wire<GuildAnswer>(`/v1/guilds/${id(guildId, "guild id")}`));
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

  // The Masterpiece

  /** A week of the Masterpiece as `player` sees it: its counts, the tiers' bars, the master and the viewer's board. */
  masterpieceWeek(week: number, player?: string | null): Promise<MasterpieceWeekAnswer> {
    return data(this.indexer.wire<MasterpieceWeekAnswer>(`/v1/masterpiece/weeks/${id(week, "week")}`, { viewer: viewer(player) }));
  }

  /** A page of the week's counted boards by score, and the viewer's place. */
  masterpieceRanking(week: number, params: { limit?: number; offset?: number; viewer?: string | null } = {}): Promise<MasterpieceRankingAnswer> {
    return data(
      this.indexer.wire<MasterpieceRankingAnswer>(`/v1/masterpiece/weeks/${id(week, "week")}/ranking`, { limit: params.limit, offset: params.offset, viewer: viewer(params.viewer) }),
    );
  }

  /** A player's board of a week: the days' cards, its opens and moves in order, its claim. 404 for no board. */
  masterpieceBoard(week: number, player: string): Promise<MasterpieceBoardAnswer> {
    return data(this.indexer.wire<MasterpieceBoardAnswer>(`/v1/masterpiece/weeks/${id(week, "week")}/players/${indexerPlayerId(player)}`));
  }

  // The Colossus

  /** A week's site as `player` sees it: its gauge, tiers, boards, top ten and the viewer's week. 404 before the site opens. */
  colossusWeek(week: number, player?: string | null): Promise<ColossusWeekAnswer> {
    return data(this.indexer.wire<ColossusWeekAnswer>(`/v1/colossus/weeks/${id(week, "week")}`, { viewer: viewer(player) }));
  }

  /** A page of the week's builders by stones set, and the viewer's place. 404 before the site opens. */
  colossusBuilders(week: number, params: { limit?: number; offset?: number; viewer?: string | null } = {}): Promise<ColossusBuildersAnswer> {
    return data(
      this.indexer.wire<ColossusBuildersAnswer>(`/v1/colossus/weeks/${id(week, "week")}/builders`, { limit: params.limit, offset: params.offset, viewer: viewer(params.viewer) }),
    );
  }

  /** A raised board of a week's site: its counters, the tiles laid and the holes sealed, in order. 404 for a board not raised. */
  colossusBoard(week: number, board: number): Promise<ColossusBoardAnswer> {
    return data(this.indexer.wire<ColossusBoardAnswer>(`/v1/colossus/weeks/${id(week, "week")}/boards/${id(board, "board")}`));
  }
}
