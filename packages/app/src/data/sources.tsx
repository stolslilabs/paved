import { createContext, useContext, type ReactNode } from "react";
import type { EconomyViews, EconomyWriter, EventReader, GameViews, IndexerClient, PackBuyer, PavedWriter, PoolQuoter, StoryViews } from "@paved/chain";
import { browserStore, type KeyValueStore } from "@paved/game-core";
import type { ExpeditionSource } from "./expedition-source";
import type { JoustSource } from "./joust-source";
import type { MasterpieceSource } from "./masterpiece-source";
import type { ColossusSource } from "./colossus-source";
import type { PuzzleSource } from "./puzzle-source";
import type { SocialSource } from "./social-source";
import type { TournamentSource } from "./tournament-source";

/**
 * Who plays: the writes of the connected account, a game's moves, the tutorial's claim, Play free (`spawnFree`) and the Cobbles' claims (P9:
 * quests, achievements, the free-game credits, and `claim`, their multicall). `PavedWriter` satisfies it; the wallet builds
 * one from its account (`PavedClient.writer`, `wallet/`). A test gives its own, or only part of it: the claims' pages read
 * them through `claimSigner`, which answers null ("Connect to claim") for a signer without `claim`. The purchases (P7b) are
 * built on it by the sources' `purchases`: `sendCalls` serialises the economy's writes with the game's, `buyPack` is a
 * pack's approve and `Account.buy_pack`. The skins (P11b) are `buySkin` and `setSkins`, read through `skinSigner`.
 */
export type GameSigner = Pick<
  PavedWriter,
  | "address"
  | "build"
  | "discard"
  | "surrender"
  | "claimTutorial"
  | "claim"
  | "claimQuest"
  | "claimAchievement"
  | "claimDailyCredit"
  | "claimWeeklyCredit"
  | "buyPack"
  | "sendCalls"
  | "spawnFree"
  | "buySkin"
  | "setSkins"
  | "mint"
>;

/**
 * The purchases of one signer (P7b): a Challenge game (`EconomyWriter.purchase`: the approve and `Challenge.spawn`) and a
 * pack of Cobbles (`PackBuyer.buy`: the approve and `Account.buy_pack`). Each reads its price and quote again before sending
 * and refuses, with a typed error, an amount the player did not confirm.
 */
export interface Purchases {
  purchase: EconomyWriter["purchase"];
  buyPack: PackBuyer["buy"];
  /**
   * The referrer a purchase of `kind` sends for the link's `referrer`, or null when it would send none: one the writers
   * refuse (the payer, the Challenge, the Economy) is dropped rather than refusing the purchase, and so is one
   * `Economy.pay` ignores (`Account`, the Vault, the router read now; `packReferrer`, the same rule for a game and a pack).
   */
  referrer(kind: "game" | "pack", referrer: string): Promise<string | null>;
  /**
   * The outcome of a sent transaction from its receipt: `unknown` while the node does not know the hash. A failed read
   * (not a missing hash) rejects, and the page keeps its hold.
   */
  receipt(transactionHash: string): Promise<"succeeded" | "reverted" | "unknown">;
}

/**
 * The settlement of one signer (P7a): `EconomyWriter.settle` on the signer's writer, which reads the game's terms and the
 * chain's clock before sending and refuses, with a typed error, a game it cannot settle. Anyone may settle a game.
 */
export interface Settlements {
  settle: EconomyWriter["settle"];
}

/**
 * The Vault's writes of one signer (P10): `EconomyWriter`'s deposit (the PAVED approve to the Vault and `deposit`, one
 * multicall and one wallet prompt), withdraw (`withdraw(assets)`) and withdraw all (`redeem` of every vPAVED). Each reads
 * the wallet or the position again before sending and refuses, with a typed error, an amount or a fee the player did not
 * confirm. None of them is a session policy (P-56): each prompts.
 */
export interface VaultWrites {
  deposit: EconomyWriter["deposit"];
  /** A deposit with its vPAVED fixed (VAULT-PAGE). */
  mint: EconomyWriter["mint"];
  withdraw: EconomyWriter["withdraw"];
  /** A withdraw with its vPAVED fixed (VAULT-PAGE). */
  redeem: EconomyWriter["redeem"];
  withdrawAll: EconomyWriter["withdrawAll"];
}

/**
 * What the data hooks read from: the chain's views and events, the economy's views, the indexer client and the device's
 * save. The app gives the real ones (`PavedClient.views`, `.events`, `EconomyClient`, `createIndexerClient`); a test gives
 * `@paved/chain`'s fakes (`FakeGameViews`, `FakeEconomy`, `FakePoolQuoter`, an `IndexerClient` on `FixtureIndexer`).
 */
export interface DataSources {
  views: GameViews;
  /** Only the player's games are read from the events. */
  events: Pick<EventReader, "playerGames">;
  /** Null without an economy deployment: the economy's hooks answer null. */
  economy: EconomyViews | null;
  /** The pool's quoter (`quote_swap`); null without one. */
  pool: PoolQuoter | null;
  indexer: IndexerClient;
  /** The connected account's writes (`WalletProvider` fills it); null or left out without one: Challenge boards are read only. */
  signer?: GameSigner | null;
  /** The purchases of a signer (the economy's client on the signer's writer); null or left out without an economy: nothing can be bought. */
  purchases?: ((signer: GameSigner) => Purchases) | null;
  /** The settlement of a signer (the economy's writer on the signer's); null or left out without an economy: nothing can be settled. */
  settlements?: ((signer: GameSigner) => Settlements) | null;
  /** The Vault's writes of a signer (the economy's writer on the signer's); null or left out without an economy: nothing can be deposited. */
  vault?: ((signer: GameSigner) => VaultWrites) | null;
  /**
   * The social features (#952): the players' public profiles and the player search. The mock's on `mock`; null or left out (the
   * chain, until a service serves them, #956): the social hooks answer no data and no error, `unavailable`.
   */
  social?: SocialSource | null;
  /**
   * The Puzzle (Play's Limited mode): the days' leaderboards, the player's games, the prizes. The mock's on `mock`; null or left out
   * (the chain, until the Puzzle's contract is deployed): its hooks answer `unavailable` and Play's card stays "Coming soon".
   */
  puzzle?: PuzzleSource | null;
  /**
   * The Joust (the weekly allegiance event): the week, the match, the ratings, the player's games. The mock's on `mock` (the whole
   * event runs on the client); null or left out (the chain): its hooks answer `unavailable` and Play shows no Joust.
   */
  joust?: JoustSource | null;
  /**
   * The Expedition (the weekly individual event): the week, the player's board, their tier. The mock's on `mock` (the whole event
   * runs on the client); null or left out (the chain): its hooks answer `unavailable` and Play shows no Expedition.
   */
  expedition?: ExpeditionSource | null;
  /**
   * The Masterpiece (the weekly individual event): the week, the player's board, the ranking. The mock's on `mock` (the whole event
   * runs on the client); null or left out (the chain): its hooks answer `unavailable` and Play shows no Masterpiece.
   */
  masterpiece?: MasterpieceSource | null;
  /** The Colossus (the weekly collective event): the mock's on `mock`; null or left out (the chain): `unavailable`, no card in Play. */
  colossus?: ColossusSource | null;
  /** The Tournament (the weekly individual event), as the Joust: the mock's on `mock`; null or left out (the chain): `unavailable`, no card in Play. */
  tournament?: TournamentSource | null;
  /**
   * `Story`'s views (#1192): the player's stars and best scores on chain. The chain's (its `views`, which refuse them `not-configured`
   * on a deployment without `Story`); null or left out (the mock): Story's progress stays on the device, and a run is reported, not
   * sent. Given apart from `views` because the mock's and the chain's lazy proxies answer every name: no probe can tell.
   */
  story?: StoryViews | null;
  /** Where the device's own data is saved (Story's progress): `localStorage` by default. */
  store?: () => KeyValueStore | null;
  /**
   * The Puzzle's and the weekly events' sources of a signer (#1329), the chain's: `WalletProvider` spreads them over the sources
   * above whenever the signer changes (null: no account, the reads only). Left out (the mock, a test): the sources above as they are.
   */
  play?: ((signer: GameSigner | null) => PlaySources) | null;
}

/** The sources of the Puzzle and the weekly events, which a signer's writes play (`DataSources.play`). */
export type PlaySources = Pick<DataSources, "puzzle" | "joust" | "expedition" | "masterpiece" | "colossus" | "tournament">;

/** The sources, or null outside a `DataProvider` (a view that reads only where they are: the profile sheet's league). */
export const DataContext = createContext<DataSources | null>(null);

/** Gives the data hooks their sources; inside the app's `QueryClientProvider`. */
export function DataProvider({ sources, children }: { sources: DataSources; children: ReactNode }) {
  return <DataContext.Provider value={sources}>{children}</DataContext.Provider>;
}

export function useDataSources(): DataSources {
  const sources = useContext(DataContext);
  if (!sources) throw new Error("useDataSources: no DataProvider above this component");
  return sources;
}

/** The device's store of the sources, or `localStorage`. */
export const deviceStore = (sources: DataSources): (() => KeyValueStore | null) => sources.store ?? browserStore;
