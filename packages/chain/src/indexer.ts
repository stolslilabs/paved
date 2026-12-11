// Typed client of the indexer's read API v1 (docs/architecture/indexer.md, section "Read API").
// Display only. Since D-20 the daily leaderboard is the indexer's own: the contracts keep no ranking.

import { nameKey } from "./avatar";

/** The only API version this client reads. */
export const INDEXER_API_VERSION = 1;

/** Blocks of lag above which an answer is marked behind (the indexer doc's `maxLag`). */
export const DEFAULT_MAX_LAG = 5;

/** Largest page the API serves (`limit` is 1 to 100). */
export const MAX_INDEXER_PAGE = 100;

/** Largest tournament id the API serves: its end time stays a safe JSON integer (indexer doc, P-19). */
export const MAX_TOURNAMENT_ID = Math.floor(Number.MAX_SAFE_INTEGER / 86400) - 1; // 104249991373 (P-19)

/** The contract that emitted a game's events: `challenge` only since D-21 (the on-chain Tutorial left; its games are dropped). */
export type IndexerContract = "challenge";

/** Non-ok statuses of the envelope: the indexer answers 503 with one of them. */
export type IndexerStatus = "loading" | "rewinding" | "halted";

export type IndexerErrorKind =
  /** No URL configured: nothing was asked. */
  | "not-configured"
  /** The request failed, timed out, or the gateway answered 5xx. */
  | "unreachable"
  /** The envelope's `version` is not 1. */
  | "wrong-version"
  /** 404: an unknown game or route. */
  | "not-found"
  /** 503 with `loading`, `rewinding` or `halted`: see `status`. */
  | "unavailable"
  /** 400, or any other refusal of a request. */
  | "rejected"
  /** The answer is not what the API's types say. */
  | "bad-response";

export class IndexerError extends Error {
  constructor(
    readonly kind: IndexerErrorKind,
    message: string,
    readonly detail: { status?: IndexerStatus; reason?: string; version?: unknown; httpStatus?: number } = {},
  ) {
    super(message);
    this.name = "IndexerError";
  }

  /** The indexer is up but not serving rows now: loading, rewinding or halted. */
  get status(): IndexerStatus | undefined {
    return this.detail.status;
  }
}

export interface IndexerHead {
  number: number;
  hash: string;
  timestamp: number;
}

/**
 * How current an answer is. `ok`: at most `maxLag` blocks behind. `behind`: more than that, the rows are
 * real but late and must be shown as such.
 */
export type Freshness = { kind: "ok" | "behind"; blocks: number };

/** Every successful answer: the rows (`data`) and the envelope read into typed states. */
export interface IndexerAnswer<T> {
  data: T;
  head: IndexerHead;
  /** Blocks between the indexer and the chain's head when it answered. */
  behind: number;
  freshness: Freshness;
}

export interface IndexerHeadInfo {
  state: string;
  chainId: string;
  fromBlock: number;
  contracts: Record<string, string>;
}

export interface TournamentSummary {
  id: number;
  startTime: number;
  endTime: number;
  gamesSpawned: number;
  players: number;
  bestScore: number;
}

export interface TournamentDetail {
  id: number;
  startTime: number;
  endTime: number;
  gamesSpawned: number;
  gamesFinished: number;
  players: number;
  bestScore: number;
  /** The day's paid games (E3, appended to v1); undefined from an indexer that predates it. */
  economy?: TournamentEconomy;
}

/** `GET /v1/tournaments/{id}` `economy` (E3): the UTC day's paid games and its mean. PAVED amounts are decimal strings. */
export interface TournamentEconomy {
  gamesPurchased: number;
  gamesRecorded: number;
  gamesSettled: number;
  /** The ids a keeper passes to `Economy.settle`. */
  unsettled: number[];
  rewards: string;
  closed: boolean;
  /** Null until `DayClosed`. */
  mean: number | null;
  weight: number | null;
  prior: number | null;
  emaAfter: number | null;
  closedAt: number | null;
}

export interface TournamentList {
  tournaments: TournamentSummary[];
  /** Pass as `before` for the next page; null on the last. */
  next: number | null;
}

/** One row of a leaderboard: a player and their best game of the day. */
export interface LeaderboardEntry {
  rank: number;
  playerId: string;
  bestScore: number;
  bestGameId: number;
  gamesPlayed: number;
  gamesFinished: number;
  finishedAt: number;
  /** The best game was a free one (cobbles v1: `GameSpawned.price` 0, a credit spent): it ranks like any game, marked. False from an indexer that predates it. */
  free: boolean;
  /** The Cartridge username the indexer has cached (N1), or null: not looked up yet, none, or an indexer that predates it. Display only. */
  name: string | null;
}

export interface Leaderboard {
  tournamentId: number;
  startTime: number;
  endTime: number;
  /** Players ranked. */
  total: number;
  entries: LeaderboardEntry[];
  /** Pass as `offset` for the next page; null on the last. */
  nextOffset: number | null;
}

/** A player the indexer has seen: the wallet address, from its first event (D-25 (E): no name on chain). */
export interface IndexedPlayer {
  playerId: string;
  /** As `LeaderboardEntry.name`. */
  name: string | null;
  created: number | null;
}

export interface PlayerStats {
  challengeGames: number;
  challengeFinished: number;
  /** 0 when no Challenge game finished; `challengeFinished` says whether 0 is a real score. */
  bestScore: number;
  /** E3 (appended to v1); undefined from an indexer that predates it. */
  paidGames?: number;
  settledGames?: number;
  /** PAVED, the sum of the settled rewards (decimal string). */
  rewards?: string;
}

/** `player` is null when the indexer has never seen this id. */
export interface PlayerProfile {
  player: IndexedPlayer | null;
  stats: PlayerStats | null;
}

export interface IndexedGame {
  contract: IndexerContract;
  gameId: number;
  mode: number;
  startTime: number;
  /** Day of the spawn (`GameSpawned.day_id`). */
  dayId: number;
  over: boolean;
  /** 0 while the game runs: the indexer answers null then, and the screens show "In progress". */
  score: number;
  /** The day the game counted for (`GameOver.day_id`); 0 when it ranks in no day (over after its day closed, or still running). */
  countedDayId: number;
  /** 0 while the game runs (`over` is false). */
  endTime: number;
  /** A free game (cobbles v1: `GameSpawned.price` 0, bought with a credit; it has no `economy`). False from an indexer that predates it. */
  free: boolean;
  /** The game's NFT id in the Collection (E5b, schema 5); null when it has none (minted before the Collection existed), undefined from an indexer that predates it: no NFT is shown then. */
  tokenId?: number | null;
  /** The terms of a bought game (E3); null for a game not bought, undefined from an indexer that predates E3. */
  economy?: GameEconomy | null;
}

/** `GameRow.economy` (E3). USDC and PAVED amounts are decimal strings; `threshold` is in points x 1,000. */
export interface GameEconomy {
  day: number;
  stake: number;
  /** USDC. */
  price: string;
  /** `0x` and 64 hex digits, or null without a referral. */
  referrer: string | null;
  /** USDC. */
  referral: string;
  /** PAVED. */
  burned: string;
  /** bps. */
  factor: number;
  /** `R`, PAVED. */
  reference: string;
  purchasedAt: number;
  recorded: boolean;
  /** False until recorded. */
  expired: boolean;
  settled: boolean;
  /** Null until settled. */
  threshold: number | null;
  /** PAVED, null until settled. */
  reward: string | null;
}

export interface PlayerGames {
  games: IndexedGame[];
  /** Pass as `before` for the next page; null on the last. */
  next: string | null;
}

/** A task of a definition or of a player's progress: the id the game reports and the count that completes it. */
export interface TaskTarget {
  taskId: number;
  total: number;
}

/** A player's progress on a task: `count` is the sum so far, at most `total`. */
export interface TaskProgress extends TaskTarget {
  count: number;
}

/** One daily quest as defined on chain (`GET /v1/definitions`). Titles are not on chain: the screens key them by `questId`. */
export interface QuestDefinition {
  questId: number;
  /** 0 and `endTime` 0: the schedule never ends; `duration` and `interval` 0 for a one-off quest. */
  startTime: number;
  endTime: number;
  duration: number;
  interval: number;
  tasks: TaskTarget[];
  /** Prerequisites as defined; the indexer does not apply them. */
  conditions: number[];
  definedAt: number;
  retired: boolean;
  retiredAt: number | null;
  /** The Cobbles a claim of it gives (`QuestCobblesSet`, cobbles v1), 0 for none. */
  cobbles: number;
  /** Its claim's period, a day or a week number (`QuestCobbles.kind`); null without Cobbles. */
  cobblesKind: "daily" | "weekly" | null;
}

export interface AchievementDefinition {
  achievementId: number;
  /** The window, 0 is open on that side. */
  startTime: number;
  endTime: number;
  tasks: TaskTarget[];
  /** Display only: nothing is granted for it. */
  points: number;
  definedAt: number;
  retired: boolean;
  retiredAt: number | null;
  /** The Cobbles a claim of it gives (`AchievementCobblesSet`, cobbles v1), 0 for none. */
  cobbles: number;
}

export interface Definitions {
  quests: QuestDefinition[];
  achievements: AchievementDefinition[];
}

export interface PlayerQuest {
  questId: number;
  /** The interval of the schedule the day falls in (0 for a one-off quest). */
  intervalId: number;
  tasks: TaskProgress[];
  completed: boolean;
  completedAt: number | null;
  retired: boolean;
}

/** A player's quests of one UTC day. A player the indexer does not know has zero counts. */
export interface PlayerQuests {
  playerId: string;
  /** `timestamp / 86400`, the tournament id of the day. */
  day: number;
  startTime: number;
  endTime: number;
  quests: PlayerQuest[];
}

export interface PlayerAchievement {
  achievementId: number;
  points: number;
  tasks: TaskProgress[];
  completed: boolean;
  completedAt: number | null;
  retired: boolean;
}

export interface PlayerAchievements {
  playerId: string;
  /** Points of the completed achievements, as the indexer sums them. Display only. */
  points: number;
  achievements: PlayerAchievement[];
}

/** A part of a referrer's earnings: how many purchases paid it, and their referral in USDC base units (a decimal string). */
export interface ReferralTotal {
  count: number;
  total: string;
}

/**
 * What a referrer earned (IX-COBBLES2, `/v1/players/:id/referrals`): the referral of every Challenge game bought through
 * its link (`Purchased`) and of every pack of Cobbles (`Sold`), each in USDC base units. `total` is the two together.
 */
export interface PlayerReferrals {
  playerId: string;
  total: string;
  games: ReferralTotal;
  packs: ReferralTotal;
}

/** An attack that ended (#643, `/v1/players/:id/defences` and `/attacks`): its sides, the stars and the crowns that moved. */
export interface IndexedAttack {
  attacker: string;
  /** The attack's id among its attacker's: `(attacker, id)` names it and its replay (`Arena.moves`). */
  id: number;
  defender: string;
  npc: boolean;
  /** The defender's score at the start: the stars' target. */
  target: number;
  tiles: number;
  score: number;
  stars: number;
  surrendered: boolean;
  /** The crowns the attacker won (1 to 3 stars) and lost (0 stars); the defender moved the other way. */
  gained: number;
  lost: number;
  openedAt: number;
  finishedAt: number;
}

/**
 * A claim of the Vault's USDC (D-31, `/v1/players/:id/vault/claims`): the holder's own (`claim`, paid to the holder) or the
 * owner's collect of a contract holder's (`collect`, paid to `recipient`, the owner). Both count in the Vault's `claimed_of`.
 */
export interface VaultClaim {
  kind: "claim" | "collect";
  /** USDC base units (6 decimals), a decimal string. */
  amount: string;
  /** Who a collect paid; null for a claim. */
  recipient: string | null;
  /** The claim's position: the block, the transaction's index in it and the event's index in it. */
  block: number;
  tx: number;
  idx: number;
  /** The transaction's hash, `0x` and 64 hex digits. */
  transactionHash: string;
  /** Time of the block of the claim (seconds). */
  claimedAt: number;
}

/**
 * `GET /v1/names/{name}` (PLAYER-RENAME): who holds a player name whatever its case, at the served block: the player whose name
 * set on chain it is, else a player whose Cartridge username (the indexer's cache, N1) it is and who set none on chain; null for
 * nobody the indexer knows. The chain refuses a name another player set; this tells the client of the Cartridge usernames too.
 */
export interface NameHolder {
  name: string;
  /** The holder, as the indexer pads it; null: nobody known. */
  playerId: string | null;
  source: "chain" | "cartridge" | null;
}

/**
 * A holder's claims of the Vault's USDC, newest first, and its totals over every one (not only this page): `claimed` and
 * `count` of its own claims, `collected` and `collectedCount` of the owner's collects. The earned, claimed and claimable
 * figures are the Vault's views; its `claimed_of` is `claimed` plus `collected`. An indexer of a deployment without a
 * Vault answers none.
 */
export interface PlayerVaultClaims {
  playerId: string;
  claimed: string;
  count: number;
  collected: string;
  collectedCount: number;
  claims: VaultClaim[];
  /** Pass as `before` for the next page; null on the last. */
  next: string | null;
}

export interface IndexerOptions {
  /** Base URL of the API, without the `/v1`. */
  url: string;
  /** For tests and non-browser hosts; defaults to the global `fetch`. */
  fetch?: typeof fetch;
  maxLag?: number;
  /** Time before a request counts as unreachable. */
  timeoutMs?: number;
}

/** Longest wait on a 429's `Retry-After`, in seconds: a page view is not held longer than this for a busy indexer. */
export const MAX_RETRY_AFTER_SECONDS = 10;

/** `Retry-After` as whole seconds (the indexer sends delta-seconds); null when absent or not a plain non-negative integer. */
function retryAfterSeconds(response: Response): number | null {
  const raw = response.headers?.get("retry-after")?.trim();
  return raw && /^\d{1,9}$/.test(raw) ? Number(raw) : null;
}

type Obj = Record<string, unknown>;

function busy(httpStatus: number, why: string): IndexerError {
  return new IndexerError("rejected", `Indexer is busy (429): ${why}`, { httpStatus });
}

function failedByStatus(httpStatus: number): IndexerError {
  if (httpStatus === 404) return new IndexerError("not-found", "Not found", { httpStatus });
  return new IndexerError(httpStatus >= 500 ? "unreachable" : "rejected", `Indexer answered ${httpStatus}`, { httpStatus });
}

const bad = (what: string): never => {
  throw new IndexerError("bad-response", `Indexer answer: ${what}`);
};

const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const obj = (v: unknown, what: string): Obj => (isObj(v) ? v : bad(`${what} is not an object`));
const num = (o: Obj, key: string, what: string): number => {
  const v = o[key];
  return typeof v === "number" && Number.isSafeInteger(v) && v >= 0 ? v : bad(`${what}.${key} is not a count`);
};
const str = (o: Obj, key: string, what: string): string => {
  const v = o[key];
  return typeof v === "string" ? v : bad(`${what}.${key} is not a string`);
};
const bool = (o: Obj, key: string, what: string): boolean => {
  const v = o[key];
  return typeof v === "boolean" ? v : bad(`${what}.${key} is not a boolean`);
};
/** A key the doc lists as nullable: `null` is an answer, a missing key is not. */
const orNull = <T>(o: Obj, key: string, read: (o: Obj, key: string, what: string) => T, what: string): T | null =>
  o[key] === null ? null : key in o ? read(o, key, what) : bad(`${what}.${key} is missing`);
/** A count that is null only while the game runs: a finished game answers every one of them. */
const numUnlessRunning = (o: Obj, key: string, what: string, over: boolean): number =>
  o[key] === null ? (over ? bad(`${what}.${key} is null on a finished game`) : 0) : num(o, key, what);
/** `name` (N1, appended to v1): a string, null, or missing (an indexer that predates it); anything else is a bad answer. */
const nameOf = (o: Obj, what: string): string | null => {
  const v = o.name;
  if (v === undefined || v === null) return null;
  return typeof v === "string" ? v : bad(`${what}.name is not a string`);
};
const list = (o: Obj, key: string, what: string): unknown[] => {
  const v = o[key];
  return Array.isArray(v) ? v : bad(`${what}.${key} is not a list`);
};

function parseSummary(v: unknown, what: string): TournamentSummary {
  const o = obj(v, what);
  return {
    id: num(o, "id", what),
    startTime: num(o, "start_time", what),
    endTime: num(o, "end_time", what),
    gamesSpawned: num(o, "games_spawned", what),
    players: num(o, "players", what),
    bestScore: num(o, "best_score", what),
  };
}

/** An amount of USDC or PAVED: a decimal string (a `u256` does not fit a JSON number). */
const amount = (o: Obj, key: string, what: string): string => {
  const v = str(o, key, what);
  return /^(0|[1-9][0-9]{0,77})$/.test(v) ? v : bad(`${what}.${key} is not an amount`);
};
const present = (o: Obj, key: string): boolean => o[key] !== undefined;

function parseTournamentEconomy(v: unknown, what: string): TournamentEconomy {
  const o = obj(v, what);
  return {
    gamesPurchased: num(o, "games_purchased", what),
    gamesRecorded: num(o, "games_recorded", what),
    gamesSettled: num(o, "games_settled", what),
    unsettled: list(o, "unsettled", what).map((id) => (typeof id === "number" && Number.isSafeInteger(id) && id >= 0 ? id : bad(`${what}.unsettled has a bad id`))),
    rewards: amount(o, "rewards", what),
    closed: bool(o, "closed", what),
    mean: orNull(o, "mean", num, what),
    weight: orNull(o, "weight", num, what),
    prior: orNull(o, "prior", num, what),
    emaAfter: orNull(o, "ema_after", num, what),
    closedAt: orNull(o, "closed_at", num, what),
  };
}

function parseGameEconomy(v: unknown, what: string): GameEconomy {
  const o = obj(v, what);
  return {
    day: num(o, "day", what),
    stake: num(o, "stake", what),
    price: amount(o, "price", what),
    referrer: orNull(o, "referrer", str, what),
    referral: amount(o, "referral", what),
    burned: amount(o, "burned", what),
    factor: num(o, "factor", what),
    reference: amount(o, "reference", what),
    purchasedAt: num(o, "purchased_at", what),
    recorded: bool(o, "recorded", what),
    expired: bool(o, "expired", what),
    settled: bool(o, "settled", what),
    threshold: orNull(o, "threshold", num, what),
    reward: orNull(o, "reward", amount, what),
  };
}

/** One tournament: the list route's fields plus `games_finished`, which the list leaves out. */
function parseTournament(v: unknown, what: string): TournamentDetail {
  return { ...parseSummary(v, what), gamesFinished: num(obj(v, what), "games_finished", what) };
}

/** Cobbles v1's `free`: absent (an indexer before it) is false; present, it must be a boolean. */
const freeOf = (o: Obj, what: string): boolean => (present(o, "free") ? bool(o, "free", what) : false);

function parseEntry(v: unknown, what: string): LeaderboardEntry {
  const o = obj(v, what);
  return {
    rank: num(o, "rank", what),
    playerId: str(o, "player_id", what),
    bestScore: num(o, "best_score", what),
    bestGameId: num(o, "best_game_id", what),
    gamesPlayed: num(o, "games_played", what),
    gamesFinished: num(o, "games_finished", what),
    finishedAt: num(o, "finished_at", what),
    free: freeOf(o, what),
    name: nameOf(o, what),
  };
}

function parseGame(v: unknown, what: string): IndexedGame {
  const o = obj(v, what);
  const contract = str(o, "contract", what);
  if (contract !== "challenge") bad(`${what}.contract is ${contract}`);
  const over = bool(o, "over", what);
  // "As built": a running game answers null for these three, read as 0; `over` says which.
  const game: IndexedGame = {
    contract: contract as IndexerContract,
    gameId: num(o, "game_id", what),
    mode: num(o, "mode", what),
    startTime: num(o, "start_time", what),
    dayId: num(o, "day_id", what),
    over,
    score: numUnlessRunning(o, "score", what, over),
    countedDayId: numUnlessRunning(o, "counted_day_id", what, over),
    endTime: numUnlessRunning(o, "end_time", what, over),
    free: freeOf(o, what),
  };
  // Schema 5: `token_id` is a safe integer or null. Absent (an older answer) stays undefined; a wrong type is a bad answer.
  if (present(o, "token_id")) game.tokenId = orNull(o, "token_id", num, what);
  if (present(o, "economy")) game.economy = o.economy === null ? null : parseGameEconomy(o.economy, `${what}.economy`);
  return game;
}

function parseTasks<T extends TaskTarget>(v: unknown, what: string, count: boolean): T[] {
  const tasks = (Array.isArray(v) ? v : bad(`${what} is not a list`)).map((t, i): TaskTarget | TaskProgress => {
    const o = obj(t, `${what}[${i}]`);
    const target = { taskId: num(o, "task_id", `${what}[${i}]`), total: num(o, "total", `${what}[${i}]`) };
    if (!count) return target;
    const seen = num(o, "count", `${what}[${i}]`);
    if (seen > target.total) bad(`${what}[${i}].count is above total`);
    return { ...target, count: seen };
  });
  if (tasks.length === 0) bad(`${what} is empty`);
  return tasks as T[];
}

/** Completion and its time go together: a completed one has a time, an incomplete one has none. */
function parseCompletion(o: Obj, what: string, tasks: TaskProgress[]): { completed: boolean; completedAt: number | null } {
  const completed = bool(o, "completed", what);
  const completedAt = orNull(o, "completed_at", num, what);
  if (completed !== (completedAt !== null)) bad(`${what}.completed and completed_at disagree`);
  if (completed !== tasks.every((t) => t.count === t.total)) bad(`${what}.completed does not match its tasks`);
  return { completed, completedAt };
}

function parseQuestDefinition(v: unknown, what: string): QuestDefinition {
  const o = obj(v, what);
  const conditions = list(o, "conditions", what);
  if (!conditions.every((c) => typeof c === "number" && Number.isSafeInteger(c) && c >= 0)) bad(`${what}.conditions is not a list of ids`);
  const retired = bool(o, "retired", what);
  const retiredAt = orNull(o, "retired_at", num, what);
  if (retired !== (retiredAt !== null)) bad(`${what}.retired and retired_at disagree`);
  return {
    questId: num(o, "quest_id", what),
    startTime: num(o, "start_time", what),
    endTime: num(o, "end_time", what),
    duration: num(o, "duration", what),
    interval: num(o, "interval", what),
    tasks: parseTasks<TaskTarget>(o.tasks, `${what}.tasks`, false),
    conditions: conditions as number[],
    definedAt: num(o, "defined_at", what),
    retired,
    retiredAt,
    ...questCobbles(o, what),
  };
}

/**
 * A quest's Cobbles and their kind go together: a kind with Cobbles, null without. An indexer that predates cobbles v1
 * sends neither field: a quest with none (0, null), as `name` and `free` read from such an indexer (#549).
 */
function questCobbles(o: Obj, what: string): { cobbles: number; cobblesKind: "daily" | "weekly" | null } {
  if (o.cobbles === undefined && o.cobbles_kind === undefined) return { cobbles: 0, cobblesKind: null };
  const cobbles = num(o, "cobbles", what);
  const kind = o.cobbles_kind;
  if (kind !== null && kind !== "daily" && kind !== "weekly") bad(`${what}.cobbles_kind is not daily, weekly or null`);
  if ((cobbles === 0) !== (kind === null)) bad(`${what}.cobbles and cobbles_kind disagree`);
  return { cobbles, cobblesKind: kind as "daily" | "weekly" | null };
}

function parseAchievementDefinition(v: unknown, what: string): AchievementDefinition {
  const o = obj(v, what);
  const retired = bool(o, "retired", what);
  const retiredAt = orNull(o, "retired_at", num, what);
  if (retired !== (retiredAt !== null)) bad(`${what}.retired and retired_at disagree`);
  return {
    achievementId: num(o, "achievement_id", what),
    startTime: num(o, "start_time", what),
    endTime: num(o, "end_time", what),
    tasks: parseTasks<TaskTarget>(o.tasks, `${what}.tasks`, false),
    points: num(o, "points", what),
    definedAt: num(o, "defined_at", what),
    retired,
    retiredAt,
    // Absent from an indexer that predates cobbles v1: none (#549).
    cobbles: o.cobbles === undefined ? 0 : num(o, "cobbles", what),
  };
}

function parsePlayerQuest(v: unknown, what: string): PlayerQuest {
  const o = obj(v, what);
  const tasks = parseTasks<TaskProgress>(o.tasks, `${what}.tasks`, true);
  return { questId: num(o, "quest_id", what), intervalId: num(o, "interval_id", what), tasks, ...parseCompletion(o, what, tasks), retired: bool(o, "retired", what) };
}

function parsePlayerAchievement(v: unknown, what: string): PlayerAchievement {
  const o = obj(v, what);
  const tasks = parseTasks<TaskProgress>(o.tasks, `${what}.tasks`, true);
  return { achievementId: num(o, "achievement_id", what), points: num(o, "points", what), tasks, ...parseCompletion(o, what, tasks), retired: bool(o, "retired", what) };
}

/** The player an answer is about must be the one asked, so a mixed-up answer is never shown as theirs. */
function parseAttack(v: unknown, what: string): IndexedAttack {
  const o = obj(v, what);
  return {
    attacker: str(o, "attacker", what),
    id: num(o, "id", what),
    defender: str(o, "defender", what),
    npc: bool(o, "npc", what),
    target: num(o, "target", what),
    tiles: num(o, "tiles", what),
    score: num(o, "score", what),
    stars: num(o, "stars", what),
    surrendered: bool(o, "surrendered", what),
    gained: num(o, "gained", what),
    lost: num(o, "lost", what),
    openedAt: num(o, "opened_at", what),
    finishedAt: num(o, "finished_at", what),
  };
}

function parseVaultClaim(v: unknown, what: string): VaultClaim {
  const o = obj(v, what);
  const kind = str(o, "kind", what);
  if (kind !== "claim" && kind !== "collect") bad(`${what}.kind is not claim or collect`);
  const recipient = orNull(o, "recipient", str, what);
  // A collect pays the owner, named; a claim pays the holder itself.
  if ((kind === "collect") !== (recipient !== null)) bad(`${what}.kind and recipient disagree`);
  const amountOf = amount(o, "amount", what);
  if (amountOf === "0") bad(`${what}.amount is 0`);
  const hash = str(o, "transaction_hash", what);
  if (!/^0x[0-9a-f]{64}$/.test(hash)) bad(`${what}.transaction_hash is not a hash`);
  return {
    kind: kind as VaultClaim["kind"],
    amount: amountOf,
    recipient,
    block: num(o, "block", what),
    tx: num(o, "tx", what),
    idx: num(o, "idx", what),
    transactionHash: hash,
    claimedAt: num(o, "claimed_at", what),
  };
}

function answerPlayer(b: Obj, asked: string, what: string): string {
  const id = str(b, "player_id", what);
  if (id !== asked) bad(`${what}.player_id is not the player asked`);
  return id;
}

/** A player id as the API writes it: `0x`, 64 lowercase hex digits. Throws on anything else. */
export function indexerPlayerId(id: string | bigint): string {
  let value: bigint;
  try {
    value = BigInt(id);
  } catch {
    throw new IndexerError("rejected", `Not a player id: ${String(id)}`);
  }
  if (value < 0n || value >= 1n << 252n) throw new IndexerError("rejected", `Not a player id: ${String(id)}`);
  return `0x${value.toString(16).padStart(64, "0")}`;
}

function tournamentPath(id: number | bigint): string {
  const ok = typeof id === "number" ? Number.isSafeInteger(id) && id >= 0 && id <= MAX_TOURNAMENT_ID : id >= 0n && id <= BigInt(MAX_TOURNAMENT_ID);
  if (!ok) throw new IndexerError("rejected", `Not a tournament id: ${id}`);
  return String(id);
}

/** Reads the indexer's API v1. One instance per base URL; it holds no state. */
export class IndexerClient {
  readonly maxLag: number;
  private readonly base: string;
  private readonly doFetch: typeof fetch;
  private readonly timeoutMs: number;

  constructor(options: IndexerOptions) {
    this.base = options.url.replace(/\/+$/, "");
    this.doFetch = options.fetch ?? ((input, init) => globalThis.fetch(input, init));
    this.maxLag = options.maxLag ?? DEFAULT_MAX_LAG;
    this.timeoutMs = options.timeoutMs ?? 10_000;
  }

  async head(): Promise<IndexerAnswer<IndexerHeadInfo>> {
    return this.get("/v1/head", {}, (b) => {
      // `checks` is not read (as built: `checks.definitions_excluded`); it may be absent.
      return {
        state: str(b, "state", "head"),
        chainId: str(b, "chain_id", "head"),
        fromBlock: num(b, "from_block", "head"),
        // `contracts.collection` is null without a Collection (E5b), as `contracts.arena` without an Arena (#643): those nulls are
        // left out, so they are undefined then. A null elsewhere is a bad answer.
        contracts: Object.fromEntries(
          Object.entries(obj(b.contracts, "contracts"))
            .filter(([k, v]) => !((k === "collection" || k === "arena") && v === null))
            .map(([k, v]) => [k, typeof v === "string" ? v : bad(`contracts.${k}`)]),
        ),
      };
    });
  }

  /** Tournaments newest first; `before` is a previous page's `next`. */
  async tournaments(params: { limit?: number; before?: number } = {}): Promise<IndexerAnswer<TournamentList>> {
    if (params.before !== undefined) tournamentPath(params.before);
    return this.get("/v1/tournaments", params, (b) => ({
      tournaments: list(b, "tournaments", "tournaments").map((t, i) => parseSummary(t, `tournaments[${i}]`)),
      next: orNull(b, "next", num, "tournaments"),
    }));
  }

  /** A day with no game answers zeros, never not-found. */
  async tournament(id: number | bigint): Promise<IndexerAnswer<TournamentDetail>> {
    return this.get(`/v1/tournaments/${tournamentPath(id)}`, {}, (b) => {
      // E3's `economy` is the answer's own key, next to `tournament`.
      const detail = parseTournament(b.tournament, "tournament");
      if (present(b, "economy")) detail.economy = parseTournamentEconomy(b.economy, "economy");
      return detail;
    });
  }

  async leaderboard(id: number | bigint, params: { limit?: number; offset?: number } = {}): Promise<IndexerAnswer<Leaderboard>> {
    return this.get(`/v1/tournaments/${tournamentPath(id)}/leaderboard`, params, (b) => ({
      tournamentId: num(b, "tournament_id", "leaderboard"),
      startTime: num(b, "start_time", "leaderboard"),
      endTime: num(b, "end_time", "leaderboard"),
      total: num(b, "total", "leaderboard"),
      entries: list(b, "entries", "leaderboard").map((e, i) => parseEntry(e, `entries[${i}]`)),
      nextOffset: orNull(b, "next_offset", num, "leaderboard"),
    }));
  }

  /** An unknown player is `player: null`, not an error. */
  async player(playerId: string | bigint): Promise<IndexerAnswer<PlayerProfile>> {
    return this.get(`/v1/players/${indexerPlayerId(playerId)}`, {}, (b) => {
      const player = b.player === null ? null : obj(b.player, "player");
      // An unknown player has no stats; the route may leave the key out then, never for a known one.
      const stats = b.stats === null || (b.stats === undefined && player === null) ? null : obj(b.stats, "stats");
      return {
        player: player && { playerId: str(player, "player_id", "player"), name: nameOf(player, "player"), created: orNull(player, "created", num, "player") },
        stats: stats && {
          challengeGames: num(stats, "challenge_games", "stats"),
          challengeFinished: num(stats, "challenge_finished", "stats"),
          bestScore: num(stats, "best_score", "stats"),
          ...(present(stats, "paid_games") ? { paidGames: num(stats, "paid_games", "stats") } : {}),
          ...(present(stats, "settled_games") ? { settledGames: num(stats, "settled_games", "stats") } : {}),
          ...(present(stats, "rewards") ? { rewards: amount(stats, "rewards", "stats") } : {}),
        },
      };
    });
  }

  /** Games newest first; `before` is a previous page's `next`. */
  async playerGames(playerId: string | bigint, params: { contract?: IndexerContract; limit?: number; before?: string } = {}): Promise<IndexerAnswer<PlayerGames>> {
    return this.get(`/v1/players/${indexerPlayerId(playerId)}/games`, params, (b) => ({
      games: list(b, "games", "games").map((g, i) => parseGame(g, `games[${i}]`)),
      next: orNull(b, "next", str, "games"),
    }));
  }

  /** The player's row of that day, or null: "your rank today" without paging the board. */
  async playerTournament(playerId: string | bigint, id: number | bigint): Promise<IndexerAnswer<LeaderboardEntry | null>> {
    return this.get(`/v1/players/${indexerPlayerId(playerId)}/tournaments/${tournamentPath(id)}`, {}, (b) =>
      b.entry === null ? null : parseEntry(b.entry, "entry"),
    );
  }

  /** One game; not-found when the indexer has no such game. */
  async game(contract: IndexerContract, gameId: number): Promise<IndexerAnswer<IndexedGame>> {
    if (!Number.isSafeInteger(gameId) || gameId < 0) throw new IndexerError("rejected", `Not a game id: ${gameId}`);
    return this.get(`/v1/games/${contract}/${gameId}`, {}, (b) => parseGame(b.game, "game"));
  }

  /** The quests and achievements as defined on chain, retired ones included (flagged). */
  async definitions(): Promise<IndexerAnswer<Definitions>> {
    return this.get("/v1/definitions", {}, (b) => ({
      quests: list(b, "quests", "definitions").map((q, i) => parseQuestDefinition(q, `quests[${i}]`)),
      achievements: list(b, "achievements", "definitions").map((a, i) => parseAchievementDefinition(a, `achievements[${i}]`)),
    }));
  }

  /** A player's quests of one UTC day (`day` = `timestamp / 86400`; the served block's day when left out). */
  async playerQuests(playerId: string | bigint, params: { day?: number } = {}): Promise<IndexerAnswer<PlayerQuests>> {
    const id = indexerPlayerId(playerId);
    if (params.day !== undefined) tournamentPath(params.day);
    return this.get(`/v1/players/${id}/quests`, params, (b) => {
      const day = num(b, "day", "quests");
      if (params.day !== undefined && day !== params.day) bad("quests.day is not the day asked");
      return {
        playerId: answerPlayer(b, id, "quests"),
        day,
        startTime: num(b, "start_time", "quests"),
        endTime: num(b, "end_time", "quests"),
        quests: list(b, "quests", "quests").map((q, i) => parsePlayerQuest(q, `quests[${i}]`)),
      };
    });
  }

  /** Every defined achievement with the player's progress. Points are for display. */
  async playerAchievements(playerId: string | bigint): Promise<IndexerAnswer<PlayerAchievements>> {
    const id = indexerPlayerId(playerId);
    return this.get(`/v1/players/${id}/achievements`, {}, (b) => ({
      playerId: answerPlayer(b, id, "achievements"),
      points: num(b, "points", "achievements"),
      achievements: list(b, "achievements", "achievements").map((a, i) => parsePlayerAchievement(a, `achievements[${i}]`)),
    }));
  }

  /** What a referrer earned through its link, games and packs; a player that referred nobody answers zeros. */
  async playerReferrals(playerId: string | bigint): Promise<IndexerAnswer<PlayerReferrals>> {
    const id = indexerPlayerId(playerId);
    return this.get(`/v1/players/${id}/referrals`, {}, (b) => {
      const part = (key: string): ReferralTotal => {
        const o = obj(b[key], `referrals.${key}`);
        return { count: num(o, "count", `referrals.${key}`), total: amount(o, "total", `referrals.${key}`) };
      };
      const games = part("games");
      const packs = part("packs");
      const total = amount(b, "total", "referrals");
      if (BigInt(total) !== BigInt(games.total) + BigInt(packs.total)) bad("referrals.total is not its games' and packs' sum");
      return { playerId: answerPlayer(b, id, "referrals"), total, games, packs };
    });
  }

  /**
   * A player's attacks that ended, newest first: those on its village (`defender`, the defence log, #647) or those it made
   * (`attacker`). An indexer of a deployment without `Arena` answers none.
   */
  async playerAttacks(playerId: string | bigint, side: "attacker" | "defender", params: { limit?: number } = {}): Promise<IndexerAnswer<IndexedAttack[]>> {
    const id = indexerPlayerId(playerId);
    return this.get(`/v1/players/${id}/${side === "defender" ? "defences" : "attacks"}`, params, (b) => {
      answerPlayer(b, id, "attacks");
      return list(b, "attacks", "attacks").map((v, i) => parseAttack(v, `attacks[${i}]`));
    });
  }

  /** Attack `id` of `attacker` once it ended, however old (a replay's metadata); not-found while it is open or unknown. */
  async playerAttack(attacker: string | bigint, id: number): Promise<IndexerAnswer<IndexedAttack>> {
    if (!Number.isSafeInteger(id) || id < 0) throw new IndexerError("rejected", `Not an attack id: ${id}`);
    return this.get(`/v1/players/${indexerPlayerId(attacker)}/attacks/${id}`, {}, (b) => parseAttack(b.attack, "attack"));
  }

  /**
   * A holder's claims of the Vault's USDC (D-31), newest first, with its totals over every one; `before` is a previous page's
   * `next`. A holder that never claimed answers zeros and no claim.
   */
  async playerVaultClaims(playerId: string | bigint, params: { limit?: number; before?: string } = {}): Promise<IndexerAnswer<PlayerVaultClaims>> {
    const id = indexerPlayerId(playerId);
    return this.get(`/v1/players/${id}/vault/claims`, params, (b) => {
      const claims = list(b, "claims", "vault claims").map((v, i) => parseVaultClaim(v, `claims[${i}]`));
      const answer: PlayerVaultClaims = {
        playerId: answerPlayer(b, id, "vault claims"),
        claimed: amount(b, "claimed", "vault claims"),
        count: num(b, "count", "vault claims"),
        collected: amount(b, "collected", "vault claims"),
        collectedCount: num(b, "collected_count", "vault claims"),
        claims,
        next: orNull(b, "next", str, "vault claims"),
      };
      // The whole history in one page: its rows are the totals.
      if (params.before === undefined && answer.next === null) {
        const sum = (kind: VaultClaim["kind"]) => claims.filter((c) => c.kind === kind).reduce((total, c) => total + BigInt(c.amount), 0n);
        const of = (kind: VaultClaim["kind"]) => claims.filter((c) => c.kind === kind).length;
        if (BigInt(answer.claimed) !== sum("claim") || answer.count !== of("claim")) bad("vault claims.claimed is not its claims' sum");
        if (BigInt(answer.collected) !== sum("collect") || answer.collectedCount !== of("collect")) bad("vault claims.collected is not its collects' sum");
      }
      return answer;
    });
  }

  /** Who holds `name`, whatever its case (PLAYER-RENAME); a text `Avatar` would not take is rejected before any request. */
  async nameHolder(name: string): Promise<IndexerAnswer<NameHolder>> {
    if (nameKey(name) === null) throw new IndexerError("rejected", `Not a player name: ${JSON.stringify(name)}`);
    return this.get(`/v1/names/${encodeURIComponent(name)}`, {}, (b) => {
      const playerId = orNull(b, "player_id", str, "name holder");
      const source = orNull(b, "source", str, "name holder");
      if (source !== null && source !== "chain" && source !== "cartridge") bad(`name holder.source is ${JSON.stringify(source)}`);
      if ((playerId === null) !== (source === null)) bad("name holder: a holder without its source, or a source without one");
      if (str(b, "name", "name holder") !== name) bad("name holder.name is not the name asked");
      return { name, playerId, source: source as NameHolder["source"] };
    });
  }

  private async fetchText(url: string): Promise<{ response: Response; text: string }> {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      const response = await this.doFetch(url, { headers: { accept: "application/json" }, signal: controller.signal });
      return { response, text: await response.text() };
    } catch (error) {
      throw new IndexerError("unreachable", `Indexer unreachable: ${error instanceof Error ? error.message : String(error)}`);
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * A route of the Rust indexer (#1216) read with its answer's wire type (`wire.ts`, generated from the protocol crate with ts-rs
   * and checked against the indexer by its conformance tests): the envelope is checked here as every route's (version, status,
   * head), the body is the type's. `event-indexer.ts` reads the Puzzle's and the weekly events' routes through it; a new route of
   * the Rust indexer is read the same way (`docs/architecture/chain-conventions.md`).
   */
  async wire<T extends object>(path: string, params: Record<string, string | number | undefined> = {}): Promise<IndexerAnswer<T>> {
    if (!path.startsWith("/v1/")) throw new IndexerError("rejected", `Not a route of the API: ${path}`);
    return this.get(path, params, (body) => body as unknown as T);
  }

  private async get<T>(path: string, params: Record<string, string | number | undefined>, parse: (body: Obj) => T): Promise<IndexerAnswer<T>> {
    const query = Object.entries(params)
      .filter(([, v]) => v !== undefined)
      .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(String(v))}`)
      .join("&");
    const url = `${this.base}${path}${query ? `?${query}` : ""}`;

    let { response, text } = await this.fetchText(url);
    if (response.status === 429) {
      // The indexer's per-address rate limit: busy, not broken. Wait what it asks (capped) and ask once more; a second 429, or
      // no usable Retry-After, is a failure like any other (the caller falls back), never a loop.
      const seconds = retryAfterSeconds(response);
      if (seconds === null) throw busy(response.status, "no Retry-After");
      await new Promise((resolve) => setTimeout(resolve, Math.min(seconds, MAX_RETRY_AFTER_SECONDS) * 1000));
      ({ response, text } = await this.fetchText(url));
      if (response.status === 429) throw busy(response.status, "still busy after one retry");
    }

    let body: unknown;
    try {
      body = JSON.parse(text);
    } catch {
      // A gateway's HTML error page is the indexer being out of reach; an ok status with no JSON is a bad answer.
      if (response.ok) bad("not JSON");
      throw failedByStatus(response.status);
    }
    // A failure that is not an envelope (a gateway's JSON error) is judged by its HTTP status, not by a version it never had.
    if (!response.ok && !(isObj(body) && "version" in body)) throw failedByStatus(response.status);
    const envelope = obj(body, "envelope");
    if (envelope.version !== INDEXER_API_VERSION) {
      throw new IndexerError("wrong-version", `Indexer speaks API version ${String(envelope.version)}, this client reads ${INDEXER_API_VERSION}`, { version: envelope.version });
    }

    const status = envelope.status;
    const httpStatus = response.status;
    if (status === "loading" || status === "rewinding" || status === "halted") {
      const reason = typeof envelope.reason === "string" ? envelope.reason : undefined;
      throw new IndexerError("unavailable", `Indexer is ${status}${reason ? `: ${reason}` : ""}`, { status, reason, httpStatus });
    }
    if (status === "error" || !response.ok) {
      const what = typeof envelope.error === "string" ? envelope.error : `HTTP ${httpStatus}`;
      if (httpStatus === 404) throw new IndexerError("not-found", what, { httpStatus });
      throw new IndexerError(httpStatus >= 500 ? "unreachable" : "rejected", what, { httpStatus });
    }
    if (status !== "ok") bad(`unknown status ${String(status)}`);

    const headObj = obj(envelope.head, "head");
    const head: IndexerHead = { number: num(headObj, "number", "head"), hash: str(headObj, "hash", "head"), timestamp: num(headObj, "timestamp", "head") };
    const behind = num(envelope, "behind", "envelope");
    return { data: parse(envelope), head, behind, freshness: { kind: behind > this.maxLag ? "behind" : "ok", blocks: behind } };
  }
}

/** `VITE_INDEXER_URL` read into a client; null when it is unset or blank: the screens say "unavailable". */
export function createIndexerClient(url: string | undefined, options: Omit<IndexerOptions, "url"> = {}): IndexerClient | null {
  const trimmed = url?.trim();
  return trimmed ? new IndexerClient({ ...options, url: trimmed }) : null;
}
