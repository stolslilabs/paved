import { shortString } from "starknet";
import type { Codecs, ContractName } from "./abis";
import { AbiMismatchError, type Encodable } from "./codec";
import {
  NO_ACCOUNT,
  NO_PROGRESS,
  achievementCobbles,
  cobbleAccount,
  periodProgress,
  questCobbles,
  type AchievementCobbles,
  type CobbleAccount,
  type CobbleViews,
  type FakeCobblePlayer,
  type PeriodProgress,
  type QuestCobbles,
  type Struct,
} from "./cobbles";
import type { Deployment } from "./deployment";
import { playerLevel, playerLevelOf, type LevelViews, type PlayerLevel } from "./level";
import { avatarItem, nameKey, unlistedItem, type AvatarItem, type AvatarViews, type FakeAvatarState, type FakeNameState, type NameViews } from "./avatar";
import { SKIN_PLANS, type FakeSkinPlayer, type SkinViews } from "./skins";
import { rewardGrants, rewardOffer, type RewardGrants, type RewardOffer } from "./rewards";
import { attack as attackOf, attackDeck, attackMove, type Attack, type AttackDeck, type AttackMove } from "./arena";
import { NO_MATCH, leagueStatus, matchmakerVillage, npcLevel, pvpMatch, pvpShield, type FakePvpState, type LeagueStatus, type MatchmakerVillage, type NpcLevel, type PvpMatch, type PvpShield, type PvpViews } from "./matchmaker";
import { storyStarsOf, type StoryCampaignProgress, type StoryViews } from "./story";
import { NO_VILLAGE, villageCell, villageInfo, villageTile, type FakeVillagePlayer, type VillageCell, type VillageInfo, type VillageTile, type VillageViews } from "./village";

/**
 * The game contract the client plays: Challenge (D-23, Daily before). The on-chain Tutorial left the contracts (D-21): the
 * tutorial is off chain (`/tutorial`). A game is still keyed (mode, id).
 */
export type GameMode = "challenge";

export interface GameKey {
  mode: GameMode;
  gameId: number;
}

/** `mode` codes of the contracts (`public-interface.md`); 2 was Weekly and 3 the Tutorial, never given again. */
export const MODE_CODE: Record<GameMode, number> = { challenge: 1 };

export function modeFromCode(code: number): GameMode | null {
  return code === 1 ? "challenge" : null;
}

export function gameContract(_mode: GameMode): ContractName {
  return "Challenge";
}

/** Field types and meanings: `docs/architecture/public-interface.md`. Felts are 0x-hex strings. */
export interface GameView {
  id: number;
  playerId: string;
  mode: number;
  seed: string;
  score: number;
  over: boolean;
  tileCount: number;
  placedCount: number;
  discardedCount: number;
  tileId: number;
  plan: number;
  remainingCount: number;
  deckSize: number;
  startTime: number;
  endTime: number;
  dayId: number;
  /** Start + 24 h (S1, `GAME_VALIDITY`): from this second on, `build` and `discard` revert; `surrender` still closes the game. */
  expiresAt: number;
}

/** `TileView.status` codes. */
export const TILE_STATUS = { placed: 1, discarded: 2, held: 3 } as const;

export interface TileView {
  id: number;
  status: number;
  plan: number;
  orientation: number;
  x: number;
  y: number;
}

export interface BuilderView {
  gameId: number;
  playerId: string;
  tileId: number;
  plan: number;
}

/**
 * `Challenge.draw(game_id)` (#645, D-30, `docs/architecture/challenge-vrf.md`): the two tiles after the hand (`next`,
 * `after`: plan codes, 0 for none), the deck bitmap (`tiles`: a set bit is out of the deck), whether the game draws from
 * the VRF, and whether the next build or discard of its player draws (`draws`) with which salt (0x0 if not): that write
 * then requests the draw first (`withVrfRequest`).
 */
export interface DrawView {
  gameId: number;
  next: number;
  after: number;
  tiles: bigint;
  vrf: boolean;
  draws: boolean;
  salt: string;
}

/**
 * The VRF reads of `Challenge` (#645). `RpcGameViews` reads them and `FakeGameViews` answers them in memory; `GameViews`
 * does not require them, as the packs' view: a deployment from before #645 has neither.
 */
export interface DrawViews {
  draw(key: GameKey): Promise<DrawView>;
  /** `Challenge.spawn_salt(player)`: the salt the player's next spawn (paid or free) draws with. */
  spawnSalt(playerId: string): Promise<string>;
}

/** Whether `views` reads the VRF draws (#645). */
export const hasDrawViews = <T extends object>(views: T): views is T & DrawViews =>
  typeof (views as Partial<DrawViews>).draw === "function" && typeof (views as Partial<DrawViews>).spawnSalt === "function";

/** What a Challenge `spawn` pulls from the player: the ERC20 and the amount (`Challenge.entry_price`). */
export interface PriceView {
  token: string;
  amount: bigint;
}

/** Field lists in ABI order; a test checks them against `contracts/abis/`. */
export const VIEW_FIELDS = {
  "paved::views::GameView": [
    "id", "playerId", "mode", "seed", "score", "over", "tileCount", "placedCount", "discardedCount",
    "tileId", "plan", "remainingCount", "deckSize", "startTime", "endTime", "dayId", "expiresAt",
  ] satisfies (keyof GameView)[],
  "paved::views::TileView": ["id", "status", "plan", "orientation", "x", "y"] satisfies (keyof TileView)[],
  "paved::views::BuilderView": ["gameId", "playerId", "tileId", "plan"] satisfies (keyof BuilderView)[],
  "paved::views::DrawView": ["gameId", "next", "after", "tiles", "vrf", "draws", "salt"] satisfies (keyof DrawView)[],
  "paved::views::PriceView": ["token", "amount"] satisfies (keyof PriceView)[],
};

/**
 * `abi-mismatch`: the contract answered with another layout than the ABI (an upgrade the client does not follow).
 * `not-available`: the deployed class has no such entrypoint (the client is ahead of the network's deployment; #549).
 */
export type ViewErrorKind = "game-not-found" | "not-player" | "not-configured" | "abi-mismatch" | "not-available" | "rpc";

/** What the user reads when a view is not deployed on the network yet; the raw RPC text stays in `cause`. */
export const NOT_AVAILABLE_MESSAGE = "Not available on this network yet.";

// The node's text for a call to a selector the class does not have (Starknet: ENTRYPOINT_NOT_FOUND).
const NO_ENTRYPOINT = /entry ?point does not exist|entry ?point .*not found|ENTRYPOINT_NOT_FOUND/i;

/** A view that failed, with the reason the UI shows. */
export class ViewError extends Error {
  constructor(
    readonly kind: ViewErrorKind,
    message: string,
    readonly cause?: unknown,
  ) {
    super(message);
    this.name = "ViewError";
  }
}

const REVERTS: Array<[string, ViewErrorKind]> = [
  ["Game: does not exist", "game-not-found"],
  ["View: not the game player", "not-player"],
];

/** Maps a failed call to a `ViewError`: the two reverts of the views by their message, the rest as `rpc`. */
export function toViewError(error: unknown): ViewError {
  if (error instanceof ViewError) return error;
  if (error instanceof AbiMismatchError) return new ViewError("abi-mismatch", error.message, error);
  const text = error instanceof Error ? error.message : String(error);
  const lower = text.toLowerCase();
  if (NO_ENTRYPOINT.test(text)) return new ViewError("not-available", NOT_AVAILABLE_MESSAGE, error);
  for (const [message, kind] of REVERTS) {
    // A node may give the revert reason as text or as the hex of its short string.
    const hex = shortString.encodeShortString(message).slice(2).toLowerCase();
    if (text.includes(message) || lower.includes(hex)) return new ViewError(kind, message, error);
  }
  return new ViewError("rpc", text, error);
}

/** The game-state reads. `RpcGameViews` calls the contracts; `FakeGameViews` is for tests. */
export interface GameViews {
  game(key: GameKey): Promise<GameView>;
  /** Every tile of the game, in id order (pages of `MAX_PAGE` until a short page). */
  tiles(key: GameKey): Promise<TileView[]>;
  builder(key: GameKey, playerId: string): Promise<BuilderView>;
  /** `Challenge.initial_seed(game_id)` (S1): the seed the game started with, before any draw; `game().seed` is the current one. */
  initialSeed(key: GameKey): Promise<string>;
  /** `Challenge.draw(game_id)` (#645): the game's queue; a `not-available` ViewError on a class before #645. */
  draw(key: GameKey): Promise<DrawView>;
  currentDay(): Promise<number>;
  /** The Challenge entry: token and amount, from the same source `spawn` uses. */
  entryPrice(): Promise<PriceView>;
  /** `Challenge.spawn_paused()` (G4): the guardian or the owner paused new games; games already bought play on. */
  spawnPaused(): Promise<boolean>;
  /** `Challenge.guardian()` (G4): the address that may pause spawn, "0x0" for none. */
  guardian(): Promise<string>;
  /** `Missions.tutorial_claimed(player_id)`: the player's tutorial claim is made (D-21). A `not-configured` ViewError without Missions. */
  tutorialClaimed(playerId: string): Promise<boolean>;
}

/** The highest pack id `Account.set_pack` takes (`MAX_PACK_ID`, cobbles v1, part 2): packs are ids 1 to 8. */
export const MAX_PACK_ID = 8;

/**
 * `Account.pack(pack_id)` (cobbles v1, part 2, CORE #453): its Cobbles, its price in USDC base units (6 decimals) and whether
 * it is on sale. `cobbles` 0 is an id never set.
 */
export interface PackView {
  packId: number;
  cobbles: number;
  price: bigint;
  active: boolean;
}

/** The struct fields of `pack`, in ABI order (camelCased); a test checks them against `contracts/abis/Account.json`. */
export const PACK_VIEW_FIELDS = ["cobbles", "price", "active"];

export const packView = (packId: number, s: Struct): PackView => ({
  packId,
  cobbles: Number(s.cobbles ?? 0),
  price: BigInt((s.price as number | bigint | string | undefined) ?? 0),
  active: s.active === true,
});

/**
 * The packs' view on `Account`. `RpcGameViews` reads it (a `not-configured` `ViewError` without an Account address) and
 * `FakeGameViews` answers it in memory; `GameViews` does not require it, as the Cobbles views.
 */
export interface PackViews {
  pack(packId: number): Promise<PackView>;
}

/** What the views need from starknet.js's `RpcProvider`. */
export interface CallProvider {
  callContract(call: { contractAddress: string; entrypoint: string; calldata: string[] }): Promise<string[]>;
}

export const MAX_PAGE = 64;

/** The game views, and the Cobbles views of `Account` and `Missions` (`cobbles.ts`), the packs, `Avatar`'s (`avatar.ts`: the look, the name and the skins, `skins.ts`), and the village's (`village.ts`). */
export class RpcGameViews implements GameViews, DrawViews, CobbleViews, PackViews, SkinViews, LevelViews, AvatarViews, NameViews, VillageViews, PvpViews, StoryViews {
  constructor(
    private readonly provider: CallProvider,
    private readonly deployment: Deployment,
    private readonly codecs: Codecs,
  ) {}

  async game(key: GameKey): Promise<GameView> {
    return (await this.call(gameContract(key.mode), "game", [key.gameId])) as GameView;
  }

  async tiles(key: GameKey): Promise<TileView[]> {
    const all: TileView[] = [];
    for (;;) {
      const page = (await this.call(gameContract(key.mode), "tiles", [key.gameId, all.length, MAX_PAGE])) as TileView[];
      all.push(...page);
      if (page.length < MAX_PAGE) return all;
    }
  }

  async builder(key: GameKey, playerId: string): Promise<BuilderView> {
    return (await this.call(gameContract(key.mode), "builder", [key.gameId, playerId])) as BuilderView;
  }

  async initialSeed(key: GameKey): Promise<string> {
    return (await this.call("Challenge", "initial_seed", [key.gameId])) as string;
  }

  async draw(key: GameKey): Promise<DrawView> {
    // The ABI the client ships has no `draw` before #645's: the class is taken to have none either.
    if (!this.codecs.Challenge.hasFunction("draw")) throw new ViewError("not-available", NOT_AVAILABLE_MESSAGE);
    const view = (await this.call(gameContract(key.mode), "draw", [key.gameId])) as Record<string, unknown>;
    return {
      gameId: Number(view.gameId),
      next: Number(view.next),
      after: Number(view.after),
      tiles: BigInt(view.tiles as bigint),
      vrf: Boolean(view.vrf),
      draws: Boolean(view.draws),
      salt: String(view.salt),
    };
  }

  async spawnSalt(playerId: string): Promise<string> {
    return (await this.call("Challenge", "spawn_salt", [playerId])) as string;
  }

  async currentDay(): Promise<number> {
    return Number(await this.call("Challenge", "current_day", []));
  }

  async entryPrice(): Promise<PriceView> {
    return (await this.call("Challenge", "entry_price", [])) as PriceView;
  }

  async spawnPaused(): Promise<boolean> {
    return (await this.call("Challenge", "spawn_paused", [])) as boolean;
  }

  async guardian(): Promise<string> {
    return (await this.call("Challenge", "guardian", [])) as string;
  }

  async tutorialClaimed(playerId: string): Promise<boolean> {
    return (await this.call("Missions", "tutorial_claimed", [playerId])) as boolean;
  }

  async account(playerId: string): Promise<CobbleAccount> {
    // The account is read from both contracts (#1182): the Cobbles on `Account`, the rest (the XP included) on `Missions`.
    const [purse, record] = await Promise.all([this.call("Account", "purse", [playerId]), this.call("Missions", "record", [playerId])]);
    return cobbleAccount({ ...(record as Struct), ...(purse as Struct) });
  }

  async dayProgress(playerId: string, day: number): Promise<PeriodProgress> {
    return periodProgress((await this.call("Missions", "day_progress", [playerId, day])) as Struct);
  }

  async weekProgress(playerId: string, week: number): Promise<PeriodProgress> {
    return periodProgress((await this.call("Missions", "week_progress", [playerId, week])) as Struct);
  }

  async questCobbles(questId: number): Promise<QuestCobbles> {
    return questCobbles(questId, (await this.call("Missions", "quest_cobbles", [questId])) as Struct);
  }

  async achievementCobbles(achievementId: number): Promise<AchievementCobbles> {
    return achievementCobbles(achievementId, (await this.call("Missions", "achievement_cobbles", [achievementId])) as Struct);
  }

  async playerLevel(playerId: string): Promise<PlayerLevel> {
    return playerLevel((await this.call("Account", "player_level", [playerId])) as Struct);
  }

  async pack(packId: number): Promise<PackView> {
    return packView(packId, (await this.call("Account", "pack", [packId])) as Struct);
  }

  async storyProgress(playerId: string, campaignId: number, levels: number): Promise<StoryCampaignProgress> {
    const view = (await this.call("Story", "progress", [playerId, campaignId])) as Struct;
    return { stars: storyStarsOf(BigInt((view.stars as bigint | number | string | undefined) ?? 0), levels), total: Number(view.total ?? 0) };
  }

  async storyBestScore(playerId: string, campaignId: number, levelId: number): Promise<number> {
    return Number(await this.call("Story", "best_score", [playerId, campaignId, levelId]));
  }

  async skinPrice(theme: number, plan: number): Promise<number> {
    return Number(await this.call("Avatar", "skin_price", [theme, plan]));
  }

  async skinPrices(theme: number): Promise<number[]> {
    return Promise.all(Array.from({ length: SKIN_PLANS }, (_, i) => this.skinPrice(theme, i + 1)));
  }

  async ownedSkins(playerId: string, theme: number): Promise<number> {
    return Number(await this.call("Avatar", "skins", [playerId, theme]));
  }

  async activeSkins(playerId: string): Promise<number[]> {
    const themes = (await this.call("Avatar", "active_skins", [playerId])) as number[];
    if (themes.length !== SKIN_PLANS) throw new ViewError("abi-mismatch", `active_skins: ${themes.length} themes, not ${SKIN_PLANS}`);
    return themes.map(Number);
  }

  async avatarParts(): Promise<number> {
    return Number(await this.call("Avatar", "parts", []));
  }

  async avatarPriceBounds(): Promise<[number, number]> {
    const bounds = (await this.call("Avatar", "price_bounds", [])) as Struct;
    return [Number(bounds.min), Number(bounds.max)];
  }

  async avatarItem(part: number, id: number): Promise<AvatarItem> {
    return avatarItem(part, id, (await this.call("Avatar", "item", [part, id])) as Struct);
  }

  async avatarItems(part: number): Promise<AvatarItem[]> {
    const items = (await this.call("Avatar", "items", [part])) as Struct[];
    return items.map((raw, id) => avatarItem(part, id, raw));
  }

  async ownedAvatarItems(playerId: string, part: number): Promise<bigint> {
    return BigInt((await this.call("Avatar", "owned", [playerId, part])) as bigint | string | number);
  }

  async avatar(playerId: string): Promise<bigint> {
    return BigInt((await this.call("Avatar", "avatar", [playerId])) as bigint | string | number);
  }

  async playerName(playerId: string): Promise<string | null> {
    // A `ByteArray`, decoded as UTF-8 text by the codec; empty: none set.
    const name = String(await this.call("Avatar", "name", [playerId]));
    return name === "" ? null : name;
  }

  async renameCount(playerId: string): Promise<number> {
    return Number(await this.call("Avatar", "renames", [playerId]));
  }

  async renamePrice(): Promise<number> {
    return Number(await this.call("Avatar", "rename_price", []));
  }

  async nameOwner(name: string): Promise<string | null> {
    // Not a name: free, as the contract answers (and nothing to send)
    if (nameKey(name) === null) return null;
    const owner = BigInt((await this.call("Avatar", "name_owner", [name])) as bigint | string | number);
    return owner === 0n ? null : `0x${owner.toString(16)}`;
  }

  async village(playerId: string): Promise<VillageInfo> {
    return villageInfo((await this.call("Village", "village", [playerId])) as Struct);
  }

  async villageCells(playerId: string): Promise<VillageCell[]> {
    return ((await this.call("Village", "cells", [playerId])) as Struct[]).map(villageCell);
  }

  async villageTiles(playerId: string): Promise<VillageTile[]> {
    return ((await this.call("Village", "tiles", [playerId])) as Struct[]).map(villageTile);
  }

  async villageMaxCells(): Promise<number> {
    return Number(await this.call("Village", "max_cells", []));
  }

  async rewardGrants(playerId: string): Promise<RewardGrants> {
    return rewardGrants((await this.call("Rewards", "grants", [playerId])) as Struct);
  }

  async rewardOffer(playerId: string): Promise<RewardOffer> {
    return rewardOffer((await this.call("Rewards", "offer", [playerId])) as Struct);
  }

  async planCopies(playerId: string): Promise<number[]> {
    const copies = (await this.call("Rewards", "copies", [playerId])) as Array<number | bigint>;
    if (copies.length !== SKIN_PLANS) throw new ViewError("abi-mismatch", `copies: ${copies.length} plans, not ${SKIN_PLANS}`);
    return copies.map(Number);
  }

  async pvpMatch(attacker: string): Promise<PvpMatch> {
    return pvpMatch((await this.call("Matchmaker", "current_match", [attacker])) as Struct);
  }

  async pvpVillage(village: string): Promise<MatchmakerVillage> {
    return matchmakerVillage((await this.call("Matchmaker", "village", [village])) as Struct);
  }

  async pvpLeague(village: string): Promise<LeagueStatus> {
    return leagueStatus((await this.call("Matchmaker", "league", [village])) as Struct);
  }

  async pvpShield(village: string): Promise<PvpShield> {
    return pvpShield((await this.call("Matchmaker", "shield", [village])) as Struct);
  }

  async pvpSeasonStart(season: number): Promise<number> {
    return Number(await this.call("Matchmaker", "season_start", [season]));
  }

  async pvpAttack(attacker: string): Promise<Attack> {
    return attackOf((await this.call("Arena", "attack", [attacker])) as Struct);
  }

  async pvpDeck(attacker: string, id: number): Promise<AttackDeck> {
    return attackDeck((await this.call("Arena", "deck", [attacker, id])) as Struct);
  }

  async pvpMoves(attacker: string, id: number): Promise<AttackMove[]> {
    return ((await this.call("Arena", "moves", [attacker, id])) as Struct[]).map(attackMove);
  }

  async pvpNpcLevel(npcId: number): Promise<NpcLevel> {
    return npcLevel((await this.call("Arena", "npc_level", [npcId])) as Struct);
  }

  private async call(contract: ContractName, entrypoint: string, args: Encodable[]): Promise<unknown> {
    const contractAddress = this.deployment.addresses[contract];
    if (!contractAddress) throw new ViewError("not-configured", `${contract} address is not configured`);
    const codec = this.codecs[contract];
    try {
      const felts = await this.provider.callContract({
        contractAddress,
        entrypoint,
        calldata: codec.encodeCall(entrypoint, args),
      });
      return codec.decodeResult(entrypoint, felts);
    } catch (error) {
      throw toViewError(error);
    }
  }
}

/** The decoded `DrawView`, its numbers as numbers and its bitmap as a bigint. */
export const drawView = (s: Struct): DrawView => ({
  gameId: Number(s.gameId ?? 0),
  next: Number(s.next ?? 0),
  after: Number(s.after ?? 0),
  tiles: BigInt((s.tiles as number | bigint | string | undefined) ?? 0),
  vrf: s.vrf === true,
  draws: s.draws === true,
  salt: String(s.salt ?? "0x0"),
});

/** One game held by `FakeGameViews`. */
export interface FakeGame {
  game: GameView;
  tiles: TileView[];
  builder: BuilderView;
  /** `initial_seed`; defaults to the game's seed. */
  initialSeed?: string;
  /**
   * `draw(id)` (#645): the game's queue on the VRF. Absent: a game of a class before #645, `draw` answers `not-available`
   * (the fake of the chain view until its ABI lands; see `DrawView`).
   */
  draw?: DrawView;
}

function gameKeyId(key: GameKey): string {
  return `${key.mode}:${key.gameId}`;
}

/** In-memory views with the contracts' error rules, for unit tests of the app; the Cobbles views, the packs and the skins and the avatar too. */
export class FakeGameViews implements GameViews, DrawViews, CobbleViews, PackViews, SkinViews, LevelViews, AvatarViews, NameViews, VillageViews, PvpViews {
  readonly games = new Map<string, FakeGame>();
  today = 0;
  price: PriceView = { token: "0x4", amount: 10n ** 18n };
  /** `spawn_paused()`; set to an Error to make the read fail. */
  paused: boolean | Error = false;
  guardianAddress = "0x0";
  /** The players whose tutorial claim is made (`tutorial_claimed`), as BigInt. */
  readonly tutorialClaims = new Set<bigint>();
  calls: string[] = [];
  /** The Cobbles ledger by player (`BigInt` of the id as a string); a player not listed reads zeros. */
  readonly cobblePlayers = new Map<string, FakeCobblePlayer>();
  /** `quest_cobbles` and `achievement_cobbles` by id; an id not listed reads 0 Cobbles. */
  readonly questRates = new Map<number, QuestCobbles>();
  readonly achievementRates = new Map<number, AchievementCobbles>();
  /** Set to an Error to make every Cobbles read fail (the packs' too). */
  cobblesFail: Error | null = null;
  /** `pack(id)` by id; an id not listed reads a pack never set (0 Cobbles, inactive). */
  readonly packs = new Map<number, PackView>();
  /** `skin_price` by `theme:plan`; a skin not listed reads 0 (not for sale). */
  readonly skinPriceTable = new Map<string, number>();
  /** The skins by player (`BigInt` of the id as a string); a player not listed owns none, all on the default theme. */
  readonly skinPlayers = new Map<string, FakeSkinPlayer>();
  /** Set to an Error to make every skins read fail. */
  skinsFail: Error | null = null;
  /** The avatar: the parts in use, the bounds, the catalogue (`part:id`; an item not listed reads unlisted) and the players. */
  readonly avatars: FakeAvatarState = { parts: 0, bounds: [0, 0], items: new Map(), players: new Map() };
  /** Set to an Error to make every avatar read fail (the name's too). */
  avatarFail: Error | null = null;
  /** The name (PLAYER-RENAME): the rename price and each player's name and count of changes. */
  readonly names: FakeNameState = { price: 0, players: new Map() };
  /** The villages by player (`BigInt` of the id as a string); a player not listed has founded none and has no reward. */
  readonly villages = new Map<string, FakeVillagePlayer>();
  /** `max_cells()`: the owner's cap (38, the value proposed for the deployment). */
  villageCap = 38;
  /** Set to an Error to make every village read fail (the rewards' too). */
  villageFail: Error | null = null;
  /** The PvP views' answers by address key (`BigInt` of the address as a string) or `attacker:id`; a missing one is the chain's "none". */
  readonly pvp: FakePvpState = {
    matches: new Map(),
    villages: new Map(),
    leagues: new Map(),
    shields: new Map(),
    seasonStarts: new Map(),
    attacks: new Map(),
    decks: new Map(),
    moves: new Map(),
    npcLevels: new Map(),
  };
  /** Set to an Error to make every PvP read fail. */
  pvpFail: Error | null = null;

  /** The player's village, created unfounded on first use: a test edits it in place. */
  villagePlayer(playerId: string): FakeVillagePlayer {
    const key = BigInt(playerId).toString();
    let player = this.villages.get(key);
    if (!player) {
      player = {
        info: { ...NO_VILLAGE },
        cells: [],
        tiles: [],
        grants: { day: 0, today: 0, pending: 0, opened: 0 },
        offer: { index: 0, plans: [0, 0, 0] },
        copies: new Array<number>(SKIN_PLANS).fill(0),
      };
      this.villages.set(key, player);
    }
    return player;
  }

  /** Lists an item of the fake catalogue (state listed unless given). */
  listAvatarItem(item: Partial<AvatarItem> & { part: number; id: number }): void {
    this.avatars.items.set(`${item.part}:${item.id}`, { ...unlistedItem(item.part, item.id), state: 1, ...item });
  }

  /** The player's avatar state, created empty on first use: a test edits it in place. */
  avatarPlayer(playerId: string): { look: bigint; owned: Map<number, bigint> } {
    const key = BigInt(playerId).toString();
    let player = this.avatars.players.get(key);
    if (!player) {
      player = { look: 0n, owned: new Map() };
      this.avatars.players.set(key, player);
    }
    return player;
  }

  /** The player's name and count of changes, created with none on first use: a test edits it in place. */
  namePlayer(playerId: string): { name: string | null; count: number } {
    const key = BigInt(playerId).toString();
    let player = this.names.players.get(key);
    if (!player) {
      player = { name: null, count: 0 };
      this.names.players.set(key, player);
    }
    return player;
  }

  /** Prices every plan of `theme` from `prices` (plan 1 first); 0 withdraws one from sale. */
  priceSkins(theme: number, prices: readonly number[]): void {
    prices.forEach((price, i) => this.skinPriceTable.set(`${theme}:${i + 1}`, price));
  }

  /** The player's skins, created empty on first use: a test edits them in place. */
  skinPlayer(playerId: string): FakeSkinPlayer {
    const key = BigInt(playerId).toString();
    let player = this.skinPlayers.get(key);
    if (!player) {
      player = { owned: new Map(), active: new Array<number>(SKIN_PLANS).fill(0) };
      this.skinPlayers.set(key, player);
    }
    return player;
  }

  /** The player's ledger, created empty on first use: a test edits it in place. */
  cobblePlayer(playerId: string): FakeCobblePlayer {
    const key = BigInt(playerId).toString();
    let player = this.cobblePlayers.get(key);
    if (!player) {
      player = { account: { ...NO_ACCOUNT }, days: new Map(), weeks: new Map() };
      this.cobblePlayers.set(key, player);
    }
    return player;
  }

  setGame(key: GameKey, game: FakeGame): void {
    this.games.set(gameKeyId(key), game);
  }

  async game(key: GameKey): Promise<GameView> {
    this.calls.push(`game ${gameKeyId(key)}`);
    return { ...this.get(key).game };
  }

  async tiles(key: GameKey): Promise<TileView[]> {
    this.calls.push(`tiles ${gameKeyId(key)}`);
    return this.get(key).tiles.map((t) => ({ ...t }));
  }

  async builder(key: GameKey, playerId: string): Promise<BuilderView> {
    this.calls.push(`builder ${gameKeyId(key)}`);
    const { gameId, playerId: player, tileId, plan } = this.ownGame(key, playerId).builder;
    return { gameId, playerId: player, tileId, plan };
  }

  async initialSeed(key: GameKey): Promise<string> {
    this.calls.push(`initial_seed ${gameKeyId(key)}`);
    const game = this.get(key);
    return game.initialSeed ?? game.game.seed;
  }

  async draw(key: GameKey): Promise<DrawView> {
    this.calls.push(`draw ${gameKeyId(key)}`);
    const draw = this.get(key).draw;
    if (!draw) throw new ViewError("not-available", NOT_AVAILABLE_MESSAGE);
    return { ...draw };
  }

  /** `spawn_salt` by player (`BigInt` of the id as a string); a player not listed reads 0x0. */
  readonly spawnSalts = new Map<string, string>();

  async spawnSalt(playerId: string): Promise<string> {
    this.calls.push("spawn_salt");
    return this.spawnSalts.get(BigInt(playerId).toString()) ?? "0x0";
  }

  async currentDay(): Promise<number> {
    this.calls.push("current_day");
    return this.today;
  }

  async entryPrice(): Promise<PriceView> {
    this.calls.push("entry_price");
    return { ...this.price };
  }

  async spawnPaused(): Promise<boolean> {
    this.calls.push("spawn_paused");
    if (this.paused instanceof Error) throw this.paused;
    return this.paused;
  }

  async guardian(): Promise<string> {
    this.calls.push("guardian");
    return this.guardianAddress;
  }

  async tutorialClaimed(playerId: string): Promise<boolean> {
    this.calls.push("tutorial_claimed");
    return this.tutorialClaims.has(BigInt(playerId));
  }

  async account(playerId: string): Promise<CobbleAccount> {
    this.cobbleCall(`account ${BigInt(playerId)}`);
    return { ...(this.cobblePlayers.get(BigInt(playerId).toString())?.account ?? NO_ACCOUNT) };
  }

  async dayProgress(playerId: string, day: number): Promise<PeriodProgress> {
    this.cobbleCall(`day_progress ${BigInt(playerId)} ${day}`);
    return { ...(this.cobblePlayers.get(BigInt(playerId).toString())?.days.get(day) ?? NO_PROGRESS) };
  }

  async weekProgress(playerId: string, week: number): Promise<PeriodProgress> {
    this.cobbleCall(`week_progress ${BigInt(playerId)} ${week}`);
    return { ...(this.cobblePlayers.get(BigInt(playerId).toString())?.weeks.get(week) ?? NO_PROGRESS) };
  }

  async questCobbles(questId: number): Promise<QuestCobbles> {
    this.cobbleCall(`quest_cobbles ${questId}`);
    return { ...(this.questRates.get(questId) ?? { questId, cobbles: 0, kind: null, task: 0, total: 0, start: 0, interval: 0 }) };
  }

  async achievementCobbles(achievementId: number): Promise<AchievementCobbles> {
    this.cobbleCall(`achievement_cobbles ${achievementId}`);
    return { ...(this.achievementRates.get(achievementId) ?? { achievementId, cobbles: 0, task: 0, total: 0 }) };
  }

  async playerLevel(playerId: string): Promise<PlayerLevel> {
    this.cobbleCall(`player_level ${BigInt(playerId)}`);
    return playerLevelOf(this.cobblePlayers.get(BigInt(playerId).toString())?.account.xp ?? 0);
  }

  async pack(packId: number): Promise<PackView> {
    this.cobbleCall(`pack ${packId}`);
    return { ...(this.packs.get(packId) ?? { packId, cobbles: 0, price: 0n, active: false }) };
  }

  async skinPrice(theme: number, plan: number): Promise<number> {
    this.skinCall(`skin_price ${theme} ${plan}`);
    return this.skinPriceTable.get(`${theme}:${plan}`) ?? 0;
  }

  async skinPrices(theme: number): Promise<number[]> {
    return Promise.all(Array.from({ length: SKIN_PLANS }, (_, i) => this.skinPrice(theme, i + 1)));
  }

  async ownedSkins(playerId: string, theme: number): Promise<number> {
    this.skinCall(`skins ${BigInt(playerId)} ${theme}`);
    return this.skinPlayers.get(BigInt(playerId).toString())?.owned.get(theme) ?? 0;
  }

  async activeSkins(playerId: string): Promise<number[]> {
    this.skinCall(`active_skins ${BigInt(playerId)}`);
    return [...(this.skinPlayers.get(BigInt(playerId).toString())?.active ?? new Array<number>(SKIN_PLANS).fill(0))];
  }

  async avatarParts(): Promise<number> {
    this.avatarCall("parts");
    return this.avatars.parts;
  }

  async avatarPriceBounds(): Promise<[number, number]> {
    this.avatarCall("price_bounds");
    return [...this.avatars.bounds];
  }

  async avatarItem(part: number, id: number): Promise<AvatarItem> {
    this.avatarCall(`item ${part} ${id}`);
    return { ...(this.avatars.items.get(`${part}:${id}`) ?? unlistedItem(part, id)) };
  }

  async avatarItems(part: number): Promise<AvatarItem[]> {
    this.avatarCall(`items ${part}`);
    // Id 0 up to the highest ever listed, as the contract's `items`
    let end = 0;
    for (const item of this.avatars.items.values()) if (item.part === part) end = Math.max(end, item.id + 1);
    return Array.from({ length: end }, (_, id) => ({ ...(this.avatars.items.get(`${part}:${id}`) ?? unlistedItem(part, id)) }));
  }

  async ownedAvatarItems(playerId: string, part: number): Promise<bigint> {
    this.avatarCall(`owned ${BigInt(playerId)} ${part}`);
    return this.avatars.players.get(BigInt(playerId).toString())?.owned.get(part) ?? 0n;
  }

  async avatar(playerId: string): Promise<bigint> {
    this.avatarCall(`avatar ${BigInt(playerId)}`);
    return this.avatars.players.get(BigInt(playerId).toString())?.look ?? 0n;
  }

  async playerName(playerId: string): Promise<string | null> {
    this.avatarCall(`name ${BigInt(playerId)}`);
    return this.names.players.get(BigInt(playerId).toString())?.name ?? null;
  }

  async renameCount(playerId: string): Promise<number> {
    this.avatarCall(`renames ${BigInt(playerId)}`);
    return this.names.players.get(BigInt(playerId).toString())?.count ?? 0;
  }

  async renamePrice(): Promise<number> {
    this.avatarCall("rename_price");
    return this.names.price;
  }

  async nameOwner(name: string): Promise<string | null> {
    this.avatarCall(`name_owner ${name}`);
    const key = nameKey(name);
    if (key === null) return null;
    for (const [player, held] of this.names.players) if (held.name !== null && nameKey(held.name) === key) return `0x${BigInt(player).toString(16)}`;
    return null;
  }

  async village(playerId: string): Promise<VillageInfo> {
    this.villageCall(`village ${BigInt(playerId)}`);
    return { ...(this.villages.get(BigInt(playerId).toString())?.info ?? NO_VILLAGE) };
  }

  async villageCells(playerId: string): Promise<VillageCell[]> {
    this.villageCall(`cells ${BigInt(playerId)}`);
    return (this.villages.get(BigInt(playerId).toString())?.cells ?? []).map((c) => ({ ...c }));
  }

  async villageTiles(playerId: string): Promise<VillageTile[]> {
    this.villageCall(`tiles ${BigInt(playerId)}`);
    return (this.villages.get(BigInt(playerId).toString())?.tiles ?? []).map((t) => ({ ...t }));
  }

  async villageMaxCells(): Promise<number> {
    this.villageCall("max_cells");
    return this.villageCap;
  }

  async rewardGrants(playerId: string): Promise<RewardGrants> {
    this.villageCall(`grants ${BigInt(playerId)}`);
    return { ...(this.villages.get(BigInt(playerId).toString())?.grants ?? { day: 0, today: 0, pending: 0, opened: 0 }) };
  }

  async rewardOffer(playerId: string): Promise<RewardOffer> {
    this.villageCall(`offer ${BigInt(playerId)}`);
    const offer = this.villages.get(BigInt(playerId).toString())?.offer;
    return offer ? { index: offer.index, plans: [...offer.plans] } : { index: 0, plans: [0, 0, 0] };
  }

  async planCopies(playerId: string): Promise<number[]> {
    this.villageCall(`copies ${BigInt(playerId)}`);
    return [...(this.villages.get(BigInt(playerId).toString())?.copies ?? new Array<number>(SKIN_PLANS).fill(0))];
  }

  async pvpMatch(attacker: string): Promise<PvpMatch> {
    this.pvpCall(`current_match ${BigInt(attacker)}`);
    return { ...(this.pvp.matches.get(BigInt(attacker).toString()) ?? NO_MATCH) };
  }

  async pvpVillage(village: string): Promise<MatchmakerVillage> {
    this.pvpCall(`mm_village ${BigInt(village)}`);
    return { ...(this.pvp.villages.get(BigInt(village).toString()) ?? { status: 0, draws: 0 }) };
  }

  async pvpLeague(village: string): Promise<LeagueStatus> {
    this.pvpCall(`league ${BigInt(village)}`);
    return { ...(this.pvp.leagues.get(BigInt(village).toString()) ?? { season: 0, crowns: 0, league: 0, peak: 0, attacks: 0, pending: 0 }) };
  }

  async pvpShield(village: string): Promise<PvpShield> {
    this.pvpCall(`shield ${BigInt(village)}`);
    return { ...(this.pvp.shields.get(BigInt(village).toString()) ?? { queue: 0, up: false, seq: 0, until: 0 }) };
  }

  async pvpSeasonStart(season: number): Promise<number> {
    this.pvpCall(`season_start ${season}`);
    return this.pvp.seasonStarts.get(season) ?? 0;
  }

  async pvpAttack(attacker: string): Promise<Attack> {
    this.pvpCall(`attack ${BigInt(attacker)}`);
    const found = this.pvp.attacks.get(BigInt(attacker).toString());
    return found ? { ...found } : { id: 0, status: 0, defender: "0x0", npc: false, parcels: 0, target: 0, board: 0, placed: 0, startedAt: 0, score: 0, stars: 0 };
  }

  async pvpDeck(attacker: string, id: number): Promise<AttackDeck> {
    this.pvpCall(`deck ${BigInt(attacker)} ${id}`);
    return { ...(this.pvp.decks.get(`${BigInt(attacker)}:${id}`) ?? { size: 0, drawn: 0, hand: 0, bitmap: 0n }) };
  }

  async pvpMoves(attacker: string, id: number): Promise<AttackMove[]> {
    this.pvpCall(`moves ${BigInt(attacker)} ${id}`);
    return (this.pvp.moves.get(`${BigInt(attacker)}:${id}`) ?? []).map((m) => (m.discard ? { ...m } : { ...m, cell: { ...m.cell } }));
  }

  async pvpNpcLevel(npcId: number): Promise<NpcLevel> {
    this.pvpCall(`npc_level ${npcId}`);
    return { ...(this.pvp.npcLevels.get(npcId) ?? { campaign: 0, level: 0 }) };
  }

  private pvpCall(call: string): void {
    this.calls.push(call);
    if (this.pvpFail) throw this.pvpFail;
  }

  private villageCall(call: string): void {
    this.calls.push(call);
    if (this.villageFail) throw this.villageFail;
  }

  private avatarCall(call: string): void {
    this.calls.push(call);
    if (this.avatarFail) throw this.avatarFail;
  }

  private skinCall(call: string): void {
    this.calls.push(call);
    if (this.skinsFail) throw this.skinsFail;
  }

  private cobbleCall(call: string): void {
    this.calls.push(call);
    if (this.cobblesFail) throw this.cobblesFail;
  }

  private get(key: GameKey): FakeGame {
    const game = this.games.get(gameKeyId(key));
    if (!game) throw new ViewError("game-not-found", "Game: does not exist");
    return game;
  }

  private ownGame(key: GameKey, playerId: string): FakeGame {
    const game = this.get(key);
    if (BigInt(game.game.playerId) !== BigInt(playerId)) {
      throw new ViewError("not-player", "View: not the game player");
    }
    return game;
  }
}
