// Copied from Grim World, indexer/src/store.ts (https://github.com/bal7hazar/grimworld, commit e405340684e4202440a97a4073fcd2bc43ca49d7),
// Apache-2.0. Adapted for Paved: the skeleton (meta table, schema-version refusal, `blocks`, raw `events`, WAL, rewind and
// prune) is kept; the market tables are replaced by `players` and `games`, and the block-versioned rows (`_from`/`_to`)
// by block columns (docs/architecture/indexer.md, Storage: a game row changes at most twice, spawn then over, and never
// back). This copy is maintained by the Paved repository.
//
// The indexer's tables, in SQLite (node:sqlite). Bounded integers (game id, score, mode, day id, every time: all
// below 2^53) are INTEGER; only felts (player id, price, referrer) are fixed-width lowercase hex text, 66 characters.
// Economy's amounts (u256 and u128: USDC and PAVED base units) can exceed 2^63 and are decimal text.
//
// Rewinding to a block F is one transaction: the rows created after F are deleted, and the games finished after F go back
// to unfinished. Pruning forgets the headers below the kept history; the rows stay (they are the state, not a history).
//
// Idempotence: an event whose (block, tx, idx) is already in `events` is skipped, so applying one block twice changes
// nothing. A duplicate game is never merged: a GameOver for a game with no GameSpawned, a second GameOver for one game, a
// GameSpawned for an existing id, a mode that does not match its contract, or an event of a
// contract that does not emit it, halts the indexer (what it holds is not the chain's). The same for Economy: a second
// Purchased for one game, a Recorded or a Settled for a game not purchased, a second Recorded or Settled for one game, a
// Settled before its Recorded or that names another player, day or score than the purchase and the record, or a second
// DayClosed for one day.
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import {
  DatabaseSync,
  type SQLInputValue,
  type StatementSync,
} from "node:sqlite";
import type { Header, RawEvent } from "./chain.ts";
import { canonical, MODE, padded, type Decoded, type Source } from "./events.ts";
import { nameKey } from "./player-name.ts";

/** An invariant failed: the indexer stops following and answers `halted`, with this reason. */
export class Halt extends Error {}

/** A database of another schema version: `rebuild` it. */
export class SchemaMismatch extends Error {}

/** What a database was built for; a database is never reused for another configuration. */
export type Config = {
  challenge: string;
  account: string;
  missions: string;
  economy: string;
  /** Undefined for a deployment before E5b: no mint is read and no game has a token id. */
  collection: string | undefined;
  /** Undefined for a deployment without `Arena` (#643): no attack is read. Optional for the configurations written before it. */
  arena?: string | undefined;
  /** Undefined for a deployment without `Vault` (D-31): no claim of its USDC is read. Optional as `arena`. */
  vault?: string | undefined;
  /** Undefined for a deployment without `Avatar` (PLAYER-RENAME): no name set on chain is read. Optional as `arena`. */
  avatar?: string | undefined;
  /** The first block indexed (the contracts' deployment block). */
  from: number;
  /** The chain id of the deployment file, as a canonical felt. */
  chainId: string;
};

export type Applied = { raw: RawEvent; event: Decoded };

/** The layout of the tables. A database of another version is refused when it is opened: the indexer is rebuilt from the chain, never migrated. */
export const SCHEMA_VERSION = "22";

/**
 * The sha256 of the addresses (canonical, in a fixed order: Challenge, Account, Missions, Economy, then Collection, Arena,
 * Vault and Avatar, each when there is one): the identity of a deployment. Account left it in schema 9 (D-25 (E)); Daily is
 * named Challenge since schema 11 (D-23b); the Vault joined it in schema 20 (D-31), Avatar in schema 21 (PLAYER-RENAME);
 * Setup became Account and Missions in schema 22 (#1182).
 */
export function deploymentHash(
  config: Pick<Config, "challenge" | "account" | "missions" | "economy" | "collection" | "arena" | "vault" | "avatar">,
): string {
  return createHash("sha256")
    .update(
      [config.challenge, config.account, config.missions, config.economy, config.collection, config.arena, config.vault, config.avatar]
        .filter((address): address is string => address !== undefined)
        .map((address) => canonical(address))
        .join(","),
    )
    .digest("hex");
}

const DAY_SECONDS = 86400;
/** `'SKIN'`, the reason of a skin's `CobblesSpent` (`skin.cairo`, `SKIN_REASON`), as stored. */
const SKIN_REASON = padded(0x534b494en);
/**
 * What a `CobblesClaimed` of each kind pays for: 1 a quest, 2 an achievement, 3 a star of a Story level, 4 a league's
 * bonus, 5 a season's reward (#644), 6 a village reward taken as Cobbles (#642).
 */
const CLAIM_SUBJECTS: Record<number, string> = {
  1: "quest",
  2: "achievement",
  3: "story star",
  4: "league",
  5: "season",
  6: "village reward",
};

const SCHEMA = `
  CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
  CREATE TABLE IF NOT EXISTS blocks (
    number INTEGER PRIMARY KEY, hash TEXT NOT NULL, parent TEXT NOT NULL, commitments TEXT NOT NULL,
    timestamp INTEGER NOT NULL
  );
  -- The raw log of the indexed events, in block order, for audit and for a rebuild by SQL.
  CREATE TABLE IF NOT EXISTS events (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    source TEXT NOT NULL, name TEXT NOT NULL, keys TEXT NOT NULL, data TEXT NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  -- A player is a wallet address (D-25 (E): no registry, no name on chain), seen from the first event that names it:
  -- GameSpawned, Purchased, QuestProgressed or AchievementProgressed. Its block and time are the player's creation.
  CREATE TABLE IF NOT EXISTS players (
    player_id TEXT PRIMARY KEY, created_block INTEGER NOT NULL, created_time INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS players_created ON players (created_block);
  -- Display names looked up off-chain (names.ts), schema 10: a cache, not chain data. name NULL: looked up, no username.
  -- checked_at is wall-clock milliseconds. Not rewound; a rebuild drops it with the rest.
  CREATE TABLE IF NOT EXISTS names (
    address TEXT PRIMARY KEY, name TEXT, checked_at INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS games (
    contract TEXT NOT NULL,
    game_id INTEGER NOT NULL, player_id TEXT NOT NULL, mode INTEGER NOT NULL,
    spawn_day INTEGER NOT NULL,
    start_time INTEGER NOT NULL, price TEXT NOT NULL, spawned_block INTEGER NOT NULL,
    over INTEGER NOT NULL DEFAULT 0,
    score INTEGER, day_id INTEGER,
    end_time INTEGER, over_block INTEGER, over_tx INTEGER, over_idx INTEGER,
    -- The id of the game's token (the mint of Collection, in the block of the spawn); NULL until minted.
    token_id INTEGER,
    PRIMARY KEY (contract, game_id)
  );
  CREATE INDEX IF NOT EXISTS games_player ON games (player_id, start_time DESC, contract DESC, game_id DESC);
  CREATE INDEX IF NOT EXISTS games_board ON games (day_id, score DESC, over_block, over_tx, over_idx)
    WHERE over = 1 AND day_id > 0;
  CREATE INDEX IF NOT EXISTS games_spawn ON games (spawn_day, player_id) WHERE contract = 'challenge';
  CREATE INDEX IF NOT EXISTS games_spawned ON games (spawned_block);
  CREATE INDEX IF NOT EXISTS games_over ON games (over_block) WHERE over = 1;
  -- Definitions (QuestDefined, AchievementDefined) and their retirement (a position in chain order: block, tx, idx).
  CREATE TABLE IF NOT EXISTS quests (
    quest_id INTEGER PRIMARY KEY, start_time INTEGER NOT NULL, end_time INTEGER NOT NULL,
    duration INTEGER NOT NULL, period INTEGER NOT NULL, tasks TEXT NOT NULL, conditions TEXT NOT NULL,
    def_block INTEGER NOT NULL, def_tx INTEGER NOT NULL, def_idx INTEGER NOT NULL, def_time INTEGER NOT NULL,
    retired_block INTEGER, retired_tx INTEGER, retired_idx INTEGER, retired_time INTEGER
  );
  CREATE TABLE IF NOT EXISTS achievements (
    achievement_id INTEGER PRIMARY KEY, start_time INTEGER NOT NULL, end_time INTEGER NOT NULL,
    tasks TEXT NOT NULL, points INTEGER NOT NULL,
    def_block INTEGER NOT NULL, def_tx INTEGER NOT NULL, def_idx INTEGER NOT NULL, def_time INTEGER NOT NULL,
    retired_block INTEGER, retired_tx INTEGER, retired_idx INTEGER, retired_time INTEGER
  );
  -- QuestProgressed and AchievementProgressed as the chain emitted them: the increments, with the time of their block.
  CREATE TABLE IF NOT EXISTS progress (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    kind TEXT NOT NULL, source TEXT NOT NULL, player_id TEXT NOT NULL, task_id INTEGER NOT NULL, count INTEGER NOT NULL,
    time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS progress_player ON progress (kind, player_id, task_id, block, tx, idx);
  CREATE INDEX IF NOT EXISTS progress_time ON progress (kind, time);
  -- The top 3 of a closed day, from the indexer's own daily leaderboard (D-20), taken at the block that closed the day.
  CREATE TABLE IF NOT EXISTS podium (
    day_id INTEGER NOT NULL, player_id TEXT NOT NULL, rank INTEGER NOT NULL,
    day_end INTEGER NOT NULL, close_block INTEGER NOT NULL,
    PRIMARY KEY (day_id, player_id)
  );
  CREATE INDEX IF NOT EXISTS podium_close ON podium (close_block);
  -- The block that closed each UTC day, recorded when it is applied: the first block whose time is at or past the day's end,
  -- after a block (prev_time) before it, and the block where the podium of that day is taken. Rewound by block number,
  -- never pruned.
  CREATE TABLE IF NOT EXISTS day_closes (
    block INTEGER PRIMARY KEY, prev_time INTEGER NOT NULL, time INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS day_closes_time ON day_closes (prev_time, time);
  CREATE INDEX IF NOT EXISTS podium_player ON podium (player_id);
  -- Economy: one row per paid Challenge game (Purchased), recorded (Recorded) then settled (Settled), each at a block. The
  -- amounts are decimal text (u256, u128); the game id is Challenge's own.
  CREATE TABLE IF NOT EXISTS purchases (
    game_id INTEGER PRIMARY KEY, player_id TEXT NOT NULL, day INTEGER NOT NULL, stake INTEGER NOT NULL,
    price TEXT NOT NULL, referrer TEXT NOT NULL, referral TEXT NOT NULL, burned_quote TEXT NOT NULL, burned TEXT NOT NULL,
    margin TEXT NOT NULL, supply TEXT NOT NULL, factor INTEGER NOT NULL, reference TEXT NOT NULL, vault_paved TEXT NOT NULL,
    purchased_block INTEGER NOT NULL, purchased_time INTEGER NOT NULL,
    score INTEGER, expired INTEGER, recorded_block INTEGER,
    threshold INTEGER, reward TEXT, settled_block INTEGER
  );
  CREATE INDEX IF NOT EXISTS purchases_player ON purchases (player_id, game_id);
  CREATE INDEX IF NOT EXISTS purchases_day ON purchases (day, game_id);
  CREATE INDEX IF NOT EXISTS purchases_purchased ON purchases (purchased_block);
  -- Cobbles v1 (cobbles-v1.md, 6.2), one row per event as the chain emitted it (a position: block, tx, idx), so that a rewind is a
  -- delete by block. A player's cobbles and credits are the running values of the last row, never a stored sum.
  -- The owner's cobbles of a quest or an achievement (QuestCobblesSet, AchievementCobblesSet); the last row of an id is its amount (0: none).
  CREATE TABLE IF NOT EXISTS cobble_amounts (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    subject TEXT NOT NULL, id INTEGER NOT NULL, cobbles INTEGER NOT NULL, kind INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS cobble_amounts_id ON cobble_amounts (subject, id, block, tx, idx);
  -- CobblesClaimed: a claim of a quest (kind 1: period is its day or week) or an achievement (kind 2, period 0), a Story star
  -- (kind 3), a league's bonus or a season's reward (kinds 4 and 5, #644: id the league, period the season), a village reward
  -- taken as Cobbles (kind 6, #642: id 0, period the reward's index), once per
  -- (player, kind, id, period); balance is the player's cobbles after it.
  CREATE TABLE IF NOT EXISTS cobble_claims (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, kind INTEGER NOT NULL, id INTEGER NOT NULL, period INTEGER NOT NULL,
    cobbles INTEGER NOT NULL, balance INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx),
    UNIQUE (player_id, kind, id, period)
  );
  CREATE INDEX IF NOT EXISTS cobble_claims_player ON cobble_claims (player_id, block, tx, idx);
  -- CreditClaimed: a free-game credit of a day (kind 1) or a week (kind 2), once per (player, kind, period); credits is the
  -- player's credits after it.
  CREATE TABLE IF NOT EXISTS credit_claims (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, kind INTEGER NOT NULL, period INTEGER NOT NULL, credits INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx),
    UNIQUE (player_id, kind, period)
  );
  CREATE INDEX IF NOT EXISTS credit_claims_player ON credit_claims (player_id, block, tx, idx);
  -- CreditSpent: one credit spent on a free game, once per game; credits is the player's credits after it.
  CREATE TABLE IF NOT EXISTS credit_spends (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, game_id INTEGER NOT NULL UNIQUE, credits INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS credit_spends_player ON credit_spends (player_id, block, tx, idx);
  -- Cobbles v1 part 2 (cobbles-v1.md, 2). PackSet: the owner's packs, one row per event; the last row of a pack_id is the pack.
  CREATE TABLE IF NOT EXISTS packs (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    pack_id INTEGER NOT NULL, cobbles INTEGER NOT NULL, price TEXT NOT NULL, active INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS packs_id ON packs (pack_id, block, tx, idx);
  -- Sold: Economy's split of a pack's USDC (amounts are decimal text), emitted before the PackBought of the same transaction.
  CREATE TABLE IF NOT EXISTS sales (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, price TEXT NOT NULL, referrer TEXT NOT NULL, referral TEXT NOT NULL, burned_quote TEXT NOT NULL,
    burned TEXT NOT NULL, margin TEXT NOT NULL, supply TEXT NOT NULL, vault_paved TEXT NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS sales_referrer ON sales (referrer, block);
  -- PackBought (position: block, tx, idx), joined to its Sold (sale_idx: the Sold's idx in the same block and transaction, once
  -- per Sold); balance is the player's cobbles after it, in the same running ledger as cobble_claims.
  CREATE TABLE IF NOT EXISTS pack_purchases (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, pack_id INTEGER NOT NULL, cobbles INTEGER NOT NULL, price TEXT NOT NULL, referrer TEXT NOT NULL,
    balance INTEGER NOT NULL, sale_idx INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx),
    UNIQUE (block, tx, sale_idx)
  );
  CREATE INDEX IF NOT EXISTS pack_purchases_player ON pack_purchases (player_id, block, tx, idx);
  -- Cobbles v1 part 3 (cobbles-v1.md, 5). SkinPriced: the owner's price of the skin of a plan in a theme, one row per event; the
  -- last row of (theme, plan) is the price in force (0: not for sale).
  CREATE TABLE IF NOT EXISTS skin_prices (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    theme INTEGER NOT NULL, plan INTEGER NOT NULL, cobbles INTEGER NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS skin_prices_skin ON skin_prices (theme, plan, block, tx, idx);
  -- SkinBought: a skin owned, once per (player, theme, plan) and never lost; cobbles is the price paid, balance the player's cobbles
  -- after it, in the same running ledger as cobble_claims and pack_purchases.
  CREATE TABLE IF NOT EXISTS skin_purchases (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, theme INTEGER NOT NULL, plan INTEGER NOT NULL, cobbles INTEGER NOT NULL, balance INTEGER NOT NULL,
    time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx),
    UNIQUE (player_id, theme, plan)
  );
  CREATE INDEX IF NOT EXISTS skin_purchases_player ON skin_purchases (player_id, block, tx, idx);
  -- CobblesSpent (#639, schema 17): cobbles a system Account allows spent for a player (the matchmaker's "Next"); balance the
  -- player's cobbles after it, in the same running ledger as cobble_claims, pack_purchases and skin_purchases.
  CREATE TABLE IF NOT EXISTS cobble_spends (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, spender TEXT NOT NULL, reason TEXT NOT NULL, cobbles INTEGER NOT NULL, balance INTEGER NOT NULL,
    time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS cobble_spends_player ON cobble_spends (player_id, block, tx, idx);
  -- SkinsActivated: the player's whole active word after a set_skins (a 0x felt, 66 characters); the last row of a player is its
  -- active set (19 themes, plan 1 first, 0 the default).
  CREATE TABLE IF NOT EXISTS skin_actives (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, active TEXT NOT NULL, time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS skin_actives_player ON skin_actives (player_id, block, tx, idx);
  -- XP-LEVEL (#641, schema 18). XpGained: XP credited to a player (source 1 a Challenge game over, 2 Story stars, 3 a PvP attack,
  -- 4 a PvP defence); total and level are the player's after it, so the last row of a player is its XP and level.
  CREATE TABLE IF NOT EXISTS xp_gains (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, source INTEGER NOT NULL, xp INTEGER NOT NULL, total INTEGER NOT NULL, level INTEGER NOT NULL,
    time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS xp_gains_player ON xp_gains (player_id, block, tx, idx);
  -- PvP attacks (#643, #647, schema 19): one row per attack, keyed (attacker, id), from Arena's AttackOpened; its end
  -- (AttackFinished: the score, the stars, the crowns; AttackSkipped: a drawn opponent that could not be attacked) sets
  -- status (1 open, 2 finished, 3 surrendered, 4 skipped) and the finish columns. The defender is indexed: the defence log.
  CREATE TABLE IF NOT EXISTS pvp_attacks (
    attacker TEXT NOT NULL, id INTEGER NOT NULL, defender TEXT NOT NULL, npc INTEGER NOT NULL, offer INTEGER NOT NULL,
    target INTEGER NOT NULL, tiles INTEGER NOT NULL, opened_block INTEGER NOT NULL, opened_time INTEGER NOT NULL,
    status INTEGER NOT NULL, score INTEGER, stars INTEGER, gained INTEGER, lost INTEGER,
    finished_block INTEGER, finished_time INTEGER,
    PRIMARY KEY (attacker, id)
  );
  CREATE INDEX IF NOT EXISTS pvp_attacks_defender ON pvp_attacks (defender, opened_block);
  -- The Vault's USDC claims (D-31, schema 20), one row per event at its chain position (a rewind is a delete by block): a
  -- holder's own (Claimed, kind 'claim', paid to the account) and the owner's collect of a contract holder's (Collected, kind
  -- 'collect', paid to recipient, the owner; recipient is NULL for a claim). account is the holder either way; amount is
  -- decimal text (u256, USDC base units); tx_hash is the transaction's hash (66 characters).
  CREATE TABLE IF NOT EXISTS vault_claims (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    tx_hash TEXT NOT NULL, account TEXT NOT NULL, kind TEXT NOT NULL, recipient TEXT, amount TEXT NOT NULL,
    time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS vault_claims_account ON vault_claims (account, block, tx, idx);
  -- The names set on Avatar (PLAYER-RENAME, schema 21), one row per Renamed at its chain position (a rewind is a delete by
  -- block): the player's name from that event on (as sent), its key (its case folded, player-name.ts: one player per key on chain), the Cobbles
  -- it cost and the player's count of changes. A player's latest row wins over its Cartridge username (the names cache) wherever
  -- a name is served. A rename creates no player: it may never play.
  CREATE TABLE IF NOT EXISTS renames (
    block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
    player_id TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL, cobbles INTEGER NOT NULL, count INTEGER NOT NULL,
    time INTEGER NOT NULL,
    PRIMARY KEY (block, tx, idx)
  );
  CREATE INDEX IF NOT EXISTS renames_player ON renames (player_id, block, tx, idx);
  CREATE INDEX IF NOT EXISTS renames_key ON renames (name_key, block, tx, idx);
  -- DayClosed: a day's mean, fixed at its first settlement.
  CREATE TABLE IF NOT EXISTS economy_days (
    day INTEGER PRIMARY KEY, mean INTEGER NOT NULL, weight INTEGER NOT NULL, prior INTEGER NOT NULL,
    ema_after INTEGER NOT NULL, closed_block INTEGER NOT NULL, closed_time INTEGER NOT NULL
  );
`;

type Row = Record<string, SQLInputValue>;

/** The schema version a database holds; undefined for a database without one (new). */
function schemaOf(db: DatabaseSync): string | undefined {
  const table = db
    .prepare(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'",
    )
    .get();
  if (!table) return undefined;
  const row = db
    .prepare("SELECT value FROM meta WHERE key = 'schema'")
    .get() as { value: string } | undefined;
  return row?.value;
}

function normalize(config: Config): Config {
  return {
    challenge: canonical(config.challenge),
    account: canonical(config.account),
    missions: canonical(config.missions),
    economy: canonical(config.economy),
    collection: config.collection === undefined ? undefined : canonical(config.collection),
    arena: config.arena === undefined ? undefined : canonical(config.arena),
    vault: config.vault === undefined ? undefined : canonical(config.vault),
    avatar: config.avatar === undefined ? undefined : canonical(config.avatar),
    from: config.from,
    chainId: canonical(config.chainId),
  };
}

/** The meta rows of a configuration (the addresses are kept as their hash, and as text for the API). */
function metaOf(config: Config): Record<string, string> {
  return {
    chain_id: config.chainId,
    deployment: deploymentHash(config),
    from_block: String(config.from),
    addresses: JSON.stringify({
      challenge: config.challenge,
      account: config.account,
      missions: config.missions,
      economy: config.economy,
      collection: config.collection ?? null,
      ...(config.arena === undefined ? {} : { arena: config.arena }),
      ...(config.vault === undefined ? {} : { vault: config.vault }),
      ...(config.avatar === undefined ? {} : { avatar: config.avatar }),
    }),
  };
}

export class Store {
  private readonly db: DatabaseSync;
  private readonly sql: ReturnType<typeof statements>;
  private readonly prepared = new Map<string, StatementSync>();

  /**
   * `readOnly`: another process's database, read beside it. `rebuild`: every table is dropped first, whatever its
   * schema (the `rebuild` command). Otherwise a database of another schema version is refused (SchemaMismatch), before
   * anything is created or prepared.
   */
  constructor(
    path: string,
    options: { readOnly?: boolean; rebuild?: boolean } = {},
  ) {
    this.db = new DatabaseSync(path, { readOnly: options.readOnly ?? false });
    const found = schemaOf(this.db);
    if (options.rebuild && !options.readOnly) {
      const tables = this.db
        .prepare(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
        )
        .all() as { name: string }[];
      this.db.exec("BEGIN");
      for (const { name } of tables) this.db.exec(`DROP TABLE "${name}"`);
      this.db.exec("COMMIT");
    } else if (found !== undefined && found !== SCHEMA_VERSION) {
      this.db.close();
      throw new SchemaMismatch(
        `the database has schema ${found}, this indexer ${SCHEMA_VERSION}: rebuild it from the chain (indexer rebuild --deployment <file> ...)`,
      );
    }
    if (options.readOnly) {
      this.sql = statements(this.db);
      return;
    }
    this.db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
    this.db.exec(SCHEMA);
    this.sql = statements(this.db);
  }

  close() {
    this.db.close();
  }

  // --- display names (names.ts) --------------------------------------------------------------------

  /** The cached names of `addresses` (those never looked up are absent). */
  names(addresses: readonly string[]): Map<string, { name: string | null; checked_at: number }> {
    const out = new Map<string, { name: string | null; checked_at: number }>();
    const get = this.statement("SELECT name, checked_at FROM names WHERE address = ?");
    for (const address of addresses) {
      const row = get.get(address) as { name: string | null; checked_at: number } | undefined;
      if (row) out.set(address, { name: row.name, checked_at: Number(row.checked_at) });
    }
    return out;
  }

  /** Keeps lookups (a null name: none found) in one transaction. */
  putNames(rows: readonly { address: string; name: string | null; checked_at: number }[]) {
    const put = this.statement(
      "INSERT INTO names (address, name, checked_at) VALUES (?, ?, ?) ON CONFLICT (address) DO UPDATE SET name = excluded.name, checked_at = excluded.checked_at",
    );
    this.transaction(() => {
      for (const row of rows) put.run(row.address, row.name, row.checked_at);
    });
  }

  /**
   * What a database file holds, read without changing it: its schema version, the deployment hash and the start block it
   * was built for (`rebuild` checks them before dropping anything). Empty for a file that does not exist or holds no
   * schema.
   */
  static peek(path: string): {
    schema?: string;
    deployment?: string;
    from?: number;
  } {
    if (!existsSync(path)) return {};
    const db = new DatabaseSync(path, { readOnly: true });
    try {
      const schema = schemaOf(db);
      if (schema === undefined) return {};
      const read = (key: string) =>
        (
          db.prepare("SELECT value FROM meta WHERE key = ?").get(key) as
            | { value: string }
            | undefined
        )?.value;
      const from = read("from_block");
      return {
        schema,
        ...(read("deployment") ? { deployment: read("deployment")! } : {}),
        ...(from === undefined ? {} : { from: Number(from) }),
      };
    } finally {
      db.close();
    }
  }

  /** A read statement of the queries (queries.ts), prepared once. */
  statement(sql: string): StatementSync {
    let statement = this.prepared.get(sql);
    if (!statement) {
      statement = this.db.prepare(sql);
      this.prepared.set(sql, statement);
    }
    return statement;
  }

  /** Runs `work` in one transaction: all of it, or nothing. */
  transaction<T>(work: () => T): T {
    this.db.exec("BEGIN");
    try {
      const result = work();
      this.db.exec("COMMIT");
      return result;
    } catch (error) {
      this.db.exec("ROLLBACK");
      throw error;
    }
  }

  // --- configuration -------------------------------------------------------------------------------

  /** A meta value. */
  meta(key: string): string | undefined {
    return (this.sql.meta.get(key) as { value: string } | undefined)?.value;
  }

  /**
   * Opens the database for `config`: a new database takes it; a database built for another deployment or another start
   * is refused (an Error: `rebuild` starts it again).
   */
  open(config: Config) {
    const normal = normalize(config);
    const expected = metaOf(normal);
    const stored = this.meta("deployment");
    if (stored === undefined) {
      if (this.tip())
        throw new Error("the database holds blocks but no configuration");
      this.transaction(() => {
        this.sql.setMeta.run("schema", SCHEMA_VERSION);
        for (const [key, value] of Object.entries(expected))
          this.sql.setMeta.run(key, value);
        this.sql.setMeta.run("started_at", new Date().toISOString());
      });
      return;
    }
    if (this.meta("schema") !== SCHEMA_VERSION) {
      throw new Error(
        `the database has schema ${this.meta("schema")}, this indexer ${SCHEMA_VERSION}: rebuild it`,
      );
    }
    if (stored !== expected.deployment!) {
      throw new Error(
        "the database was built for another deployment (the addresses of the deployment file differ): rebuild it",
      );
    }
    if (this.meta("from_block") !== expected.from_block) {
      throw new Error(
        `the database was built from block ${this.meta("from_block")}, not ${expected.from_block}: rebuild it`,
      );
    }
    if (this.meta("chain_id") !== expected.chain_id) {
      throw new Error(
        `the database was built for chain ${this.meta("chain_id")}, not ${expected.chain_id}: rebuild it`,
      );
    }
  }

  /** The configuration the database was opened with (the addresses as stored). */
  contracts():
    | { challenge: string; account: string; missions: string; economy: string; collection: string | null; arena?: string; vault?: string; avatar?: string }
    | undefined {
    const text = this.meta("addresses");
    return text === undefined ? undefined : JSON.parse(text);
  }

  // --- blocks --------------------------------------------------------------------------------------

  tip(): Header | undefined {
    return this.sql.tip.get() as Header | undefined;
  }

  /** The lowest block of the kept history. */
  lowest(): Header | undefined {
    return this.sql.lowest.get() as Header | undefined;
  }

  block(number: number): Header | undefined {
    return this.sql.block.get(number) as Header | undefined;
  }

  /**
   * The highest block checked against the node after it was applied (indexer.ts): the blocks above it are checked before
   * any of them is served. -1 when none is.
   */
  checked(): number {
    return Number(this.meta("checked") ?? -1);
  }

  setChecked(number: number) {
    this.sql.setMeta.run("checked", String(number));
  }

  /**
   * Applies a block and its events, in block order, in one transaction. A Halt leaves the tables as they were.
   */
  apply(block: Header, events: readonly Applied[]) {
    this.transaction(() => {
      const at = block.number;
      for (const { raw, event } of events) {
        if (this.sql.hasEvent.get(at, raw.transactionIndex, raw.eventIndex)) {
          continue; // idempotence: this event is already in
        }
        this.sql.insertEvent.run(
          at,
          raw.transactionIndex,
          raw.eventIndex,
          raw.source,
          event.name,
          JSON.stringify(raw.keys.map((key) => canonical(key))),
          JSON.stringify(raw.data.map((datum) => canonical(datum))),
        );
        const where = `in block ${at} (transaction ${raw.transactionIndex}, event ${raw.eventIndex})`;
        switch (event.name) {
          case "GameSpawned": {
            const contract = gameContract(raw.source, event.name, where);
            if (event.mode !== MODE[contract]) {
              throw new Halt(
                `GameSpawned of mode ${event.mode} from ${contract} ${where}: expected mode ${MODE[contract]}`,
              );
            }
            if (this.sql.game.get(contract, event.gameId)) {
              throw new Halt(
                `GameSpawned of ${contract} game ${event.gameId} ${where}: the game already exists`,
              );
            }
            this.sql.insertPlayer.run(padded(event.playerId), at, block.timestamp);
            this.sql.insertGame.run({
              contract,
              game_id: event.gameId,
              player_id: padded(event.playerId),
              mode: event.mode,
              spawn_day: Number(event.dayId),
              start_time: Number(event.startTime),
              price: padded(event.price),
              spawned_block: at,
            });
            break;
          }
          case "GameOver": {
            const contract = gameContract(raw.source, event.name, where);
            if (event.mode !== MODE[contract]) {
              throw new Halt(
                `GameOver of mode ${event.mode} from ${contract} ${where}: expected mode ${MODE[contract]}`,
              );
            }
            const game = this.sql.game.get(contract, event.gameId) as
              | Row
              | undefined;
            if (!game) {
              throw new Halt(
                `GameOver of ${contract} game ${event.gameId} ${where}: no GameSpawned for it`,
              );
            }
            if (game.over === 1) {
              throw new Halt(
                `GameOver of ${contract} game ${event.gameId} ${where}: the game is already over`,
              );
            }
            if (game.player_id !== padded(event.playerId)) {
              throw new Halt(
                `GameOver of ${contract} game ${event.gameId} ${where}: another player than the one that spawned it`,
              );
            }
            this.sql.finishGame.run({
              contract,
              game_id: event.gameId,
              score: event.score,
              day_id: Number(event.dayId),
              end_time: Number(event.endTime),
              over_block: at,
              over_tx: raw.transactionIndex,
              over_idx: raw.eventIndex,
            });
            break;
          }
          case "Transfer": {
            // The mint of a game's token: it follows the game's own spawn in the same transaction (Lobby.spawn), mints
            // to its player, and happens once. Anything else is not the chain this indexer was built for.
            const what = `Transfer of token ${event.tokenId} ${where}`;
            const game = this.sql.game.get(event.contract, event.gameId) as Row | undefined;
            if (!game) throw new Halt(`${what}: no ${event.contract} game ${event.gameId}`);
            if (game.token_id !== null) throw new Halt(`${what}: the game already has a token`);
            if (game.spawned_block !== at) throw new Halt(`${what}: minted outside the block of the spawn`);
            if (game.player_id !== padded(event.to)) {
              throw new Halt(`${what}: another player than the one that spawned the game`);
            }
            this.sql.mintGame.run({ contract: event.contract, game_id: event.gameId, token_id: event.tokenId });
            break;
          }
          case "QuestDefined": {
            if (this.sql.quest.get(event.questId)) {
              throw new Halt(`QuestDefined of quest ${event.questId} ${where}: the quest is already defined`);
            }
            this.sql.insertQuest.run({
              quest_id: event.questId,
              start_time: Number(event.start),
              end_time: Number(event.end),
              duration: event.duration,
              period: event.interval,
              tasks: JSON.stringify(event.tasks),
              conditions: JSON.stringify(event.conditions),
              def_block: at,
              def_tx: raw.transactionIndex,
              def_idx: raw.eventIndex,
              def_time: block.timestamp,
            });
            break;
          }
          case "AchievementDefined": {
            if (this.sql.achievement.get(event.achievementId)) {
              throw new Halt(
                `AchievementDefined of achievement ${event.achievementId} ${where}: the achievement is already defined`,
              );
            }
            this.sql.insertAchievement.run({
              achievement_id: event.achievementId,
              start_time: Number(event.start),
              end_time: Number(event.end),
              tasks: JSON.stringify(event.tasks),
              points: event.points,
              def_block: at,
              def_tx: raw.transactionIndex,
              def_idx: raw.eventIndex,
              def_time: block.timestamp,
            });
            break;
          }
          case "QuestRetired":
          case "AchievementRetired": {
            const quest = event.name === "QuestRetired";
            const id = event.name === "QuestRetired" ? event.questId : event.achievementId;
            const found = (quest ? this.sql.quest : this.sql.achievement).get(id) as Row | undefined;
            if (!found) {
              throw new Halt(`${event.name} of ${id} ${where}: it was never defined`);
            }
            if (found.retired_block !== null) {
              throw new Halt(`${event.name} of ${id} ${where}: it is already retired`);
            }
            (quest ? this.sql.retireQuest : this.sql.retireAchievement).run({
              id,
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              time: block.timestamp,
            });
            break;
          }
          case "QuestProgressed":
          case "AchievementProgressed": {
            this.sql.insertPlayer.run(padded(event.playerId), at, block.timestamp);
            this.sql.insertProgress.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              kind: event.name === "QuestProgressed" ? "quest" : "achievement",
              source: raw.source,
              player_id: padded(event.playerId),
              task_id: event.taskId,
              count: event.count,
              time: block.timestamp,
            });
            break;
          }
          case "QuestCobblesSet":
          case "AchievementCobblesSet": {
            // Owner configuration: the amount a claim gives. Set again, the last row wins; 0 removes it.
            const quest = event.name === "QuestCobblesSet";
            this.sql.insertCobbleAmount.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              subject: quest ? "quest" : "achievement",
              id: quest ? event.questId : event.achievementId,
              cobbles: event.cobbles,
              kind: quest ? event.kind : 0,
              time: block.timestamp,
            });
            break;
          }
          case "CobblesClaimed": {
            const what = `CobblesClaimed of ${padded(event.playerId)} (${CLAIM_SUBJECTS[event.kind]} ${event.id}, period ${event.period}) ${where}`;
            const player = padded(event.playerId);
            if (this.sql.cobbleClaim.get(player, event.kind, event.id, Number(event.period))) {
              throw new Halt(`${what}: already claimed`);
            }
            // The running balance is the chain's own: a sum that differs is a claim the indexer did not see.
            const expected = this.sql.cobbleBalance(player) + BigInt(event.cobbles);
            if (expected !== event.balance) {
              throw new Halt(`${what}: balance ${event.balance}, the claims before it sum to ${expected}`);
            }
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertCobbleClaim.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              kind: event.kind,
              id: event.id,
              period: Number(event.period),
              cobbles: event.cobbles,
              balance: Number(event.balance),
              time: block.timestamp,
            });
            break;
          }
          case "CreditClaimed": {
            const player = padded(event.playerId);
            const what = `CreditClaimed of ${player} (${event.kind === 1 ? "day" : "week"} ${event.period}) ${where}`;
            if (this.sql.creditClaim.get(player, event.kind, Number(event.period))) {
              throw new Halt(`${what}: already claimed`);
            }
            const expected = this.sql.creditBalance(player) + 1;
            if (expected !== event.credits) {
              throw new Halt(`${what}: credits ${event.credits}, the ledger before it gives ${expected}`);
            }
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertCreditClaim.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              kind: event.kind,
              period: Number(event.period),
              credits: event.credits,
              time: block.timestamp,
            });
            break;
          }
          case "CreditSpent": {
            const player = padded(event.playerId);
            const what = `CreditSpent of ${player} on game ${event.gameId} ${where}`;
            // Challenge emits GameSpawned (price 0) before it calls Missions.spend_credit, in the same transaction.
            const game = this.sql.freeGame.get(event.gameId) as Row | undefined;
            if (!game) throw new Halt(`${what}: no free game spawned for it`);
            if (game.player_id !== player) throw new Halt(`${what}: another player than the one that spawned the game`);
            if (this.sql.creditSpend.get(event.gameId)) throw new Halt(`${what}: the game already has its credit spent`);
            const expected = this.sql.creditBalance(player) - 1;
            if (expected !== event.credits) {
              throw new Halt(`${what}: credits ${event.credits}, the ledger before it gives ${expected}`);
            }
            this.sql.insertCreditSpend.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              game_id: event.gameId,
              credits: event.credits,
              time: block.timestamp,
            });
            break;
          }
          case "PackSet": {
            // Owner configuration: the last row of a pack id is the pack (a pack is never deleted, `active` stops its sales).
            this.sql.insertPack.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              pack_id: event.packId,
              cobbles: event.cobbles,
              price: String(event.price),
              active: event.active ? 1 : 0,
              time: block.timestamp,
            });
            break;
          }
          case "Sold": {
            const player = padded(event.playerId);
            const what = `Sold of ${player} ${where}`;
            // Every Sold is followed by its PackBought in the same transaction (Account.buy_pack): one still waiting is a pack the indexer did not see.
            if (this.sql.pendingSale.get()) throw new Halt(`${what}: an earlier Sold has no PackBought`);
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertSale.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              price: String(event.price),
              referrer: padded(event.referrer),
              referral: String(event.referral),
              burned_quote: String(event.burnedQuote),
              burned: String(event.burned),
              margin: String(event.margin),
              supply: String(event.supply),
              vault_paved: String(event.vaultPaved),
              time: block.timestamp,
            });
            break;
          }
          case "PackBought": {
            const player = padded(event.playerId);
            const what = `PackBought of ${player} (pack ${event.packId}) ${where}`;
            const pack = this.sql.pack.get(event.packId, at) as Row | undefined;
            if (!pack) throw new Halt(`${what}: the pack was never set`);
            if (!pack.active) throw new Halt(`${what}: the pack is not on sale`);
            if (Number(pack.cobbles) !== event.cobbles || pack.price !== String(event.price)) {
              throw new Halt(`${what}: cobbles ${event.cobbles} for ${event.price}, the pack is ${pack.cobbles} for ${pack.price}`);
            }
            // Its Sold: emitted just before, in the same transaction, for the same player and price.
            const sale = this.sql.pendingSale.get() as Row | undefined;
            if (!sale) throw new Halt(`${what}: no Sold before it`);
            if (sale.block !== at || sale.tx !== raw.transactionIndex || Number(sale.idx) > raw.eventIndex) {
              throw new Halt(`${what}: its Sold is not in the same transaction`);
            }
            if (sale.player_id !== player) throw new Halt(`${what}: its Sold is another player's`);
            if (sale.price !== String(event.price)) throw new Halt(`${what}: its Sold is for ${sale.price}`);
            if (sale.referrer !== padded(event.referrer)) {
              throw new Halt(`${what}: referrer ${padded(event.referrer)}, its Sold has ${sale.referrer}`);
            }
            // The running balance is the chain's own: claims and purchases both move it.
            const expected = this.sql.cobbleBalance(player) + BigInt(event.cobbles);
            if (expected !== event.balance) {
              throw new Halt(`${what}: balance ${event.balance}, the ledger before it gives ${expected}`);
            }
            this.sql.insertPackPurchase.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              pack_id: event.packId,
              cobbles: event.cobbles,
              price: String(event.price),
              referrer: padded(event.referrer),
              balance: Number(event.balance),
              sale_idx: Number(sale.idx),
              time: block.timestamp,
            });
            break;
          }
          case "SkinPriced": {
            // Owner configuration: the last row of (theme, plan) is the price in force.
            this.sql.insertSkinPrice.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              theme: event.theme,
              plan: event.plan,
              cobbles: event.cobbles,
              time: block.timestamp,
            });
            break;
          }
          case "SkinBought": {
            const player = padded(event.playerId);
            const what = `SkinBought of ${player} (theme ${event.theme}, plan ${event.plan}) ${where}`;
            if (this.sql.skinOwned.get(player, event.theme, event.plan)) throw new Halt(`${what}: already owned`);
            // The contract sells a skin at the price in force, and only one on sale (an id never priced is 0).
            const price = this.sql.skinPrice.get(event.theme, event.plan, at) as Row | undefined;
            if (!price || Number(price.cobbles) === 0) throw new Halt(`${what}: the skin is not on sale`);
            if (Number(price.cobbles) !== event.cobbles) {
              throw new Halt(`${what}: price ${event.cobbles}, the price in force is ${price.cobbles}`);
            }
            // The running balance is the chain's own: claims, packs and skins all move it. Since #1182 Avatar spends through
            // Account, whose `CobblesSpent` (reason 'SKIN') comes before it in its transaction and has moved the balance already;
            // the past Setup spent without one.
            const viaAccount = raw.source !== "setup";
            if (viaAccount && !this.sql.skinSpend.get(player, at, raw.transactionIndex, raw.eventIndex, SKIN_REASON, event.cobbles)) {
              throw new Halt(`${what}: no CobblesSpent 'SKIN' of its price before it in its transaction`);
            }
            const expected = this.sql.cobbleBalance(player) - (viaAccount ? 0n : BigInt(event.cobbles));
            if (expected !== event.balance) {
              throw new Halt(`${what}: balance ${event.balance}, the ledger before it gives ${expected}`);
            }
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertSkinPurchase.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              theme: event.theme,
              plan: event.plan,
              cobbles: event.cobbles,
              balance: Number(event.balance),
              time: block.timestamp,
            });
            break;
          }
          case "CobblesSpent": {
            const player = padded(event.playerId);
            const what = `CobblesSpent of ${player} (${event.cobbles} by ${padded(event.spender)}) ${where}`;
            // The running balance is the chain's own: claims, packs, skins and spends all move it.
            const expected = this.sql.cobbleBalance(player) - BigInt(event.cobbles);
            if (expected !== event.balance) {
              throw new Halt(`${what}: balance ${event.balance}, the ledger before it gives ${expected}`);
            }
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertCobbleSpend.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              spender: padded(event.spender),
              reason: padded(event.reason),
              cobbles: event.cobbles,
              balance: Number(event.balance),
              time: block.timestamp,
            });
            break;
          }
          case "SkinsActivated": {
            const player = padded(event.playerId);
            const what = `SkinsActivated of ${player} ${where}`;
            // The word holds every plan, the ones the batch did not name too: each theme but the default is a skin the player owns
            // (a skin owned is never lost), whichever batch set it.
            event.themes.forEach((theme, i) => {
              if (theme !== 0 && !this.sql.skinOwned.get(player, theme, i + 1)) {
                throw new Halt(`${what}: theme ${theme} for plan ${i + 1}, which the player does not own`);
              }
            });
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertSkinActive.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              active: padded(event.active),
              time: block.timestamp,
            });
            break;
          }
          case "AttackOpened": {
            const attacker = padded(event.attacker);
            const what = `AttackOpened of ${attacker} (attack ${event.id}) ${where}`;
            if (this.sql.pvpAttack.get(attacker, event.id)) throw new Halt(`${what}: the attack is already open`);
            this.sql.insertPlayer.run(attacker, at, block.timestamp);
            this.sql.insertPvpAttack.run({
              attacker,
              id: event.id,
              defender: padded(event.defender),
              npc: event.npc ? 1 : 0,
              offer: event.offer,
              target: event.target,
              tiles: event.tiles,
              block: at,
              time: block.timestamp,
              status: 1,
            });
            break;
          }
          case "AttackFinished":
          case "AttackSkipped": {
            const attacker = padded(event.attacker);
            const what = `${event.name} of ${attacker} (attack ${event.id}) ${where}`;
            const row = this.sql.pvpAttack.get(attacker, event.id) as Row | undefined;
            // A skipped opponent opens no attack: its row is written here, at its end.
            if (event.name === "AttackSkipped") {
              if (row) throw new Halt(`${what}: the attack exists`);
              this.sql.insertPlayer.run(attacker, at, block.timestamp);
              this.sql.insertPvpAttack.run({
                attacker,
                id: event.id,
                defender: padded(event.defender),
                npc: 0,
                offer: 0,
                target: 0,
                tiles: 0,
                block: at,
                time: block.timestamp,
                status: 4,
              });
              break;
            }
            if (!row) throw new Halt(`${what}: no AttackOpened for it`);
            if (Number(row.status) !== 1) throw new Halt(`${what}: the attack is not open`);
            if (row.defender !== padded(event.defender)) throw new Halt(`${what}: defender ${padded(event.defender)}, opened on ${row.defender}`);
            this.sql.finishPvpAttack.run({
              attacker,
              id: event.id,
              status: event.surrendered ? 3 : 2,
              score: event.score,
              stars: event.stars,
              gained: event.gained,
              lost: event.lost,
              block: at,
              time: block.timestamp,
            });
            break;
          }
          case "XpGained": {
            const player = padded(event.playerId);
            // The running total is the chain's own: each credit adds its XP to the last total (0 before the first).
            const expected = this.sql.xpTotal(player) + event.xp;
            if (expected !== event.total) {
              throw new Halt(`XpGained of ${player} ${where}: total ${event.total}, the gains before it give ${expected}`);
            }
            this.sql.insertPlayer.run(player, at, block.timestamp);
            this.sql.insertXpGain.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: player,
              source: event.source,
              xp: event.xp,
              total: event.total,
              level: event.level,
              time: block.timestamp,
            });
            break;
          }
          case "Purchased": {
            if (this.sql.purchase.get(event.gameId)) {
              throw new Halt(`Purchased of game ${event.gameId} ${where}: the game is already purchased`);
            }
            // The buyer is a player from here (the referrer is not: it may never play).
            this.sql.insertPlayer.run(padded(event.playerId), at, block.timestamp);
            this.sql.insertPurchase.run({
              game_id: event.gameId,
              player_id: padded(event.playerId),
              day: Number(event.day),
              stake: event.stake,
              price: String(event.price),
              referrer: padded(event.referrer),
              referral: String(event.referral),
              burned_quote: String(event.burnedQuote),
              burned: String(event.burned),
              margin: String(event.margin),
              supply: String(event.supply),
              factor: event.factor,
              reference: String(event.reference),
              vault_paved: String(event.vaultPaved),
              block: at,
              time: block.timestamp,
            });
            break;
          }
          case "Recorded": {
            const found = this.sql.purchase.get(event.gameId) as Row | undefined;
            if (!found) throw new Halt(`Recorded of game ${event.gameId} ${where}: no Purchased for it`);
            if (found.recorded_block !== null) {
              throw new Halt(`Recorded of game ${event.gameId} ${where}: the game is already recorded`);
            }
            this.sql.recordPurchase.run({
              game_id: event.gameId,
              score: event.score,
              expired: event.expired ? 1 : 0,
              block: at,
            });
            break;
          }
          case "Settled": {
            const found = this.sql.purchase.get(event.gameId) as Row | undefined;
            const what = `Settled of game ${event.gameId} ${where}`;
            if (!found) throw new Halt(`${what}: no Purchased for it`);
            if (found.recorded_block === null) throw new Halt(`${what}: the game is not recorded`);
            if (found.settled_block !== null) throw new Halt(`${what}: the game is already settled`);
            if (found.player_id !== padded(event.playerId)) throw new Halt(`${what}: another player than the purchase's`);
            if (Number(found.day) !== Number(event.day)) throw new Halt(`${what}: another day than the purchase's`);
            if (Number(found.score) !== event.score) throw new Halt(`${what}: another score than the record's`);
            this.sql.settlePurchase.run({
              game_id: event.gameId,
              threshold: Number(event.threshold),
              reward: String(event.reward),
              block: at,
            });
            break;
          }
          case "DayClosed": {
            if (this.sql.economyDay.get(Number(event.day))) {
              throw new Halt(`DayClosed of day ${event.day} ${where}: the day is already closed`);
            }
            this.sql.insertEconomyDay.run({
              day: Number(event.day),
              mean: Number(event.mean),
              weight: event.weight,
              prior: Number(event.prior),
              ema_after: Number(event.emaAfter),
              block: at,
              time: block.timestamp,
            });
            break;
          }
          case "Claimed":
          case "Collected": {
            // The Vault's USDC claims (D-31): a history, nothing to check against (the Vault's index is not indexed). The holder
            // is not a player: it may never play.
            const claim = event.name === "Claimed";
            this.sql.insertVaultClaim.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              tx_hash: padded(raw.transaction),
              account: padded(event.name === "Claimed" ? event.account : event.holder),
              kind: claim ? "claim" : "collect",
              recipient: event.name === "Collected" ? padded(event.recipient) : null,
              amount: String(event.amount),
              time: block.timestamp,
            });
            break;
          }
          case "Renamed": {
            // PLAYER-RENAME: the player's name from here on (Avatar checked its shape and that no other player holds its key).
            this.sql.insertRename.run({
              block: at,
              tx: raw.transactionIndex,
              idx: raw.eventIndex,
              player_id: padded(event.playerId),
              name: event.text,
              name_key: nameKey(event.text)!,
              cobbles: event.cobbles,
              count: event.count,
              time: block.timestamp,
            });
            break;
          }
          case "EconomySet":
          case "CollectionSet": {
            // The wiring (#1182: Challenge's and Account's) against the deployment file: the file alone names the contracts that are read.
            const [what, set, filed] =
              event.name === "EconomySet"
                ? (["Economy", event.economy, this.contracts()?.economy] as const)
                : (["Collection", event.collection, this.contracts()?.collection] as const);
            if (filed === undefined || filed === null) {
              throw new Halt(
                `${event.name} ${where}: ${raw.source} registers the ${what} ${padded(set)}, the deployment file has none`,
              );
            }
            if (BigInt(filed) !== set) {
              throw new Halt(
                `${event.name} ${where}: ${raw.source} registers the ${what} ${padded(set)}, the deployment file has ${padded(filed)}`,
              );
            }
            break;
          }
        }
      }
      // Sold and PackBought share a transaction (Account.buy_pack), so a Sold of this block without its PackBought is a sale the
      // contract does not make: Economy.sell is the seller's alone, and the seller is Account.
      const unpaired = this.sql.unpairedSaleIn.get(at) as { tx: number; idx: number } | undefined;
      if (unpaired) {
        throw new Halt(`Sold in block ${at} (transaction ${unpaired.tx}, event ${unpaired.idx}) has no PackBought in its transaction`);
      }
      const stored = this.block(block.number);
      if (stored) {
        // Applied before: the same block again changes nothing; another block at that height is not the chain's.
        if (stored.hash !== block.hash || stored.commitments !== block.commitments) {
          throw new Halt(`block ${block.number} is already stored with another hash`);
        }
        return;
      }
      const previous = this.tip();
      if (
        previous &&
        previous.number < at &&
        Math.floor(previous.timestamp / DAY_SECONDS) < Math.floor(block.timestamp / DAY_SECONDS)
      ) {
        this.sql.insertClose.run(at, previous.timestamp, block.timestamp);
        // On the Podium (quests.md, D-20): the days this block closes take their top 3 now, from the games over before it
        // (a game over in this block or after counts for a later day). The credit is ordered at this block, before its
        // events; a rewind below it forgets it, and applying the block again takes it again.
        this.sql.insertPodium.run({ prev: previous.timestamp, time: block.timestamp, block: at });
      }
      this.sql.insertBlock.run(
        block.number,
        block.hash,
        block.parent,
        block.commitments,
        block.timestamp,
      );
    });
  }

  /** Every table back to block `to` (its state after `to`), in one transaction. */
  rewind(to: number) {
    this.transaction(() => {
      this.sql.rewindGames.run(to);
      this.sql.unfinishGames.run(to);
      this.sql.rewindPlayers.run(to);
      this.sql.rewindQuests.run(to);
      this.sql.rewindAchievements.run(to);
      this.sql.unretireQuests.run(to);
      this.sql.unretireAchievements.run(to);
      this.sql.rewindProgress.run(to);
      this.sql.rewindPurchases.run(to);
      this.sql.unrecordPurchases.run(to);
      this.sql.unsettlePurchases.run(to);
      this.sql.rewindEconomyDays.run(to);
      this.sql.rewindCobbleAmounts.run(to);
      this.sql.rewindCobbleClaims.run(to);
      this.sql.rewindCreditClaims.run(to);
      this.sql.rewindCreditSpends.run(to);
      this.sql.rewindSkinActives.run(to);
      this.sql.rewindXpGains.run(to);
      this.sql.rewindPvpAttacks.run(to);
      this.sql.unfinishPvpAttacks.run(to);
      this.sql.rewindVaultClaims.run(to);
      this.sql.rewindRenames.run(to);
      this.sql.rewindSkinPurchases.run(to);
      this.sql.rewindCobbleSpends.run(to);
      this.sql.rewindSkinPrices.run(to);
      this.sql.rewindPackPurchases.run(to);
      this.sql.rewindSales.run(to);
      this.sql.rewindPacks.run(to);
      this.sql.rewindPodium.run(to);
      this.sql.rewindCloses.run(to);
      this.sql.rewindEvents.run(to);
      this.sql.rewindBlocks.run(to);
      if (this.checked() > to) this.setChecked(to);
    });
  }

  /** Forgets the block headers below `floor`: the rows are the state and stay. */
  prune(floor: number) {
    this.transaction(() => {
      this.sql.pruneBlocks.run(floor);
    });
  }

  // --- reading -------------------------------------------------------------------------------------

  /**
   * Every row of every table in a fixed order: two databases hold the same tables when their dumps are equal (a rewound
   * one and a rebuilt one).
   */
  dump(): Record<
    | "players"
    | "games"
    | "quests"
    | "achievements"
    | "progress"
    | "podium"
    | "day_closes"
    | "purchases"
    | "economy_days"
    | "cobble_amounts"
    | "cobble_claims"
    | "credit_claims"
    | "credit_spends"
    | "packs"
    | "sales"
    | "pack_purchases"
    | "skin_prices"
    | "skin_purchases"
    | "skin_actives"
    | "cobble_spends"
    | "xp_gains"
    | "pvp_attacks"
    | "vault_claims"
    | "renames"
    | "events"
    | "blocks",
    Row[]
  > {
    const all = (sql: string) => this.db.prepare(sql).all() as Row[];
    return {
      players: all("SELECT * FROM players ORDER BY player_id"),
      games: all("SELECT * FROM games ORDER BY contract, game_id"),
      quests: all("SELECT * FROM quests ORDER BY quest_id"),
      achievements: all("SELECT * FROM achievements ORDER BY achievement_id"),
      progress: all("SELECT * FROM progress ORDER BY block, tx, idx"),
      podium: all("SELECT * FROM podium ORDER BY day_id, player_id"),
      day_closes: all("SELECT * FROM day_closes ORDER BY block"),
      purchases: all("SELECT * FROM purchases ORDER BY game_id"),
      economy_days: all("SELECT * FROM economy_days ORDER BY day"),
      cobble_amounts: all("SELECT * FROM cobble_amounts ORDER BY block, tx, idx"),
      cobble_claims: all("SELECT * FROM cobble_claims ORDER BY block, tx, idx"),
      credit_claims: all("SELECT * FROM credit_claims ORDER BY block, tx, idx"),
      credit_spends: all("SELECT * FROM credit_spends ORDER BY block, tx, idx"),
      packs: all("SELECT * FROM packs ORDER BY block, tx, idx"),
      sales: all("SELECT * FROM sales ORDER BY block, tx, idx"),
      pack_purchases: all("SELECT * FROM pack_purchases ORDER BY block, tx, idx"),
      skin_prices: all("SELECT * FROM skin_prices ORDER BY block, tx, idx"),
      skin_purchases: all("SELECT * FROM skin_purchases ORDER BY block, tx, idx"),
      skin_actives: all("SELECT * FROM skin_actives ORDER BY block, tx, idx"),
      cobble_spends: all("SELECT * FROM cobble_spends ORDER BY block, tx, idx"),
      xp_gains: all("SELECT * FROM xp_gains ORDER BY block, tx, idx"),
      pvp_attacks: all("SELECT * FROM pvp_attacks ORDER BY attacker, id"),
      vault_claims: all("SELECT * FROM vault_claims ORDER BY block, tx, idx"),
      renames: all("SELECT * FROM renames ORDER BY block, tx, idx"),
      events: all("SELECT * FROM events ORDER BY block, tx, idx"),
      blocks: all("SELECT * FROM blocks ORDER BY number"),
    };
  }
}

/** The game contract an event of a game came from; a Halt for any other source. */
function gameContract(
  source: Source,
  name: string,
  where: string,
): "challenge" {
  if (source !== "challenge") {
    throw new Halt(`${name} from ${source} ${where}`);
  }
  return source;
}

/** The latest sale if no PackBought has taken it (see `pendingSale`); exported for the test of its plan. */
export const PENDING_SALE = `SELECT s.* FROM (SELECT * FROM sales ORDER BY block DESC, tx DESC, idx DESC LIMIT 1) s
       WHERE NOT EXISTS (SELECT 1 FROM pack_purchases p WHERE p.block = s.block AND p.tx = s.tx AND p.sale_idx = s.idx)`;

function statements(db: DatabaseSync) {
  return {
    meta: db.prepare("SELECT value FROM meta WHERE key = ?"),
    setMeta: db.prepare(
      "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
    ),
    tip: db.prepare(
      "SELECT number, hash, parent, commitments, timestamp FROM blocks ORDER BY number DESC LIMIT 1",
    ),
    lowest: db.prepare(
      "SELECT number, hash, parent, commitments, timestamp FROM blocks ORDER BY number LIMIT 1",
    ),
    block: db.prepare(
      "SELECT number, hash, parent, commitments, timestamp FROM blocks WHERE number = ?",
    ),
    insertBlock: db.prepare(
      "INSERT INTO blocks (number, hash, parent, commitments, timestamp) VALUES (?, ?, ?, ?, ?)",
    ),
    hasEvent: db.prepare(
      "SELECT 1 FROM events WHERE block = ? AND tx = ? AND idx = ?",
    ),
    insertEvent: db.prepare(
      "INSERT INTO events (block, tx, idx, source, name, keys, data) VALUES (?, ?, ?, ?, ?, ?, ?)",
    ),
    game: db.prepare(
      "SELECT player_id, over, spawned_block, token_id FROM games WHERE contract = ? AND game_id = ?",
    ),
    insertGame: db.prepare(
      `INSERT INTO games (contract, game_id, player_id, mode, spawn_day, start_time, price, spawned_block)
       VALUES (:contract, :game_id, :player_id, :mode, :spawn_day, :start_time, :price, :spawned_block)`,
    ),
    mintGame: db.prepare(
      "UPDATE games SET token_id = :token_id WHERE contract = :contract AND game_id = :game_id",
    ),
    finishGame: db.prepare(
      `UPDATE games SET over = 1, score = :score, day_id = :day_id, end_time = :end_time,
         over_block = :over_block, over_tx = :over_tx, over_idx = :over_idx
       WHERE contract = :contract AND game_id = :game_id`,
    ),
    // Insert if absent: the first event that names the address creates the player; a later one changes nothing.
    insertPlayer: db.prepare(
      "INSERT OR IGNORE INTO players (player_id, created_block, created_time) VALUES (?, ?, ?)",
    ),
    rewindGames: db.prepare("DELETE FROM games WHERE spawned_block > ?"),
    unfinishGames: db.prepare(
      `UPDATE games SET over = 0, score = NULL, day_id = NULL, end_time = NULL,
         over_block = NULL, over_tx = NULL, over_idx = NULL
       WHERE over_block > ?`,
    ),
    rewindPlayers: db.prepare("DELETE FROM players WHERE created_block > ?"),
    quest: db.prepare("SELECT retired_block FROM quests WHERE quest_id = ?"),
    achievement: db.prepare("SELECT retired_block FROM achievements WHERE achievement_id = ?"),
    insertQuest: db.prepare(
      `INSERT INTO quests (quest_id, start_time, end_time, duration, period, tasks, conditions,
         def_block, def_tx, def_idx, def_time)
       VALUES (:quest_id, :start_time, :end_time, :duration, :period, :tasks, :conditions,
         :def_block, :def_tx, :def_idx, :def_time)`,
    ),
    insertAchievement: db.prepare(
      `INSERT INTO achievements (achievement_id, start_time, end_time, tasks, points,
         def_block, def_tx, def_idx, def_time)
       VALUES (:achievement_id, :start_time, :end_time, :tasks, :points,
         :def_block, :def_tx, :def_idx, :def_time)`,
    ),
    retireQuest: db.prepare(
      `UPDATE quests SET retired_block = :block, retired_tx = :tx, retired_idx = :idx, retired_time = :time
       WHERE quest_id = :id`,
    ),
    retireAchievement: db.prepare(
      `UPDATE achievements SET retired_block = :block, retired_tx = :tx, retired_idx = :idx, retired_time = :time
       WHERE achievement_id = :id`,
    ),
    insertProgress: db.prepare(
      `INSERT INTO progress (block, tx, idx, kind, source, player_id, task_id, count, time)
       VALUES (:block, :tx, :idx, :kind, :source, :player_id, :task_id, :count, :time)`,
    ),
    // The top 3 of each day that ends in (prev_time, time], by the leaderboard's rule (D-P6-1, queries.ts `BOARD`): one
    // row per player, best score descending, ties by the chain order of the `GameOver`, earliest first.
    insertPodium: db.prepare(
      `WITH best AS (
         SELECT day_id, player_id, score, over_block, over_tx, over_idx,
           ROW_NUMBER() OVER (PARTITION BY day_id, player_id ORDER BY score DESC, over_block, over_tx, over_idx) AS pr
         FROM games
         WHERE over = 1 AND over_block < :block AND day_id > 0 AND (day_id + 1) * ${DAY_SECONDS} > :prev AND (day_id + 1) * ${DAY_SECONDS} <= :time
       ),
       ranked AS (
         SELECT day_id, player_id,
           ROW_NUMBER() OVER (PARTITION BY day_id ORDER BY score DESC, over_block, over_tx, over_idx) AS rank
         FROM best WHERE pr = 1
       )
       INSERT OR IGNORE INTO podium (day_id, player_id, rank, day_end, close_block)
       SELECT day_id, player_id, rank, (day_id + 1) * ${DAY_SECONDS}, :block FROM ranked WHERE rank <= 3`,
    ),
    insertClose: db.prepare("INSERT OR IGNORE INTO day_closes (block, prev_time, time) VALUES (?, ?, ?)"),
    rewindCloses: db.prepare("DELETE FROM day_closes WHERE block > ?"),
    rewindQuests: db.prepare("DELETE FROM quests WHERE def_block > ?"),
    rewindAchievements: db.prepare("DELETE FROM achievements WHERE def_block > ?"),
    unretireQuests: db.prepare(
      `UPDATE quests SET retired_block = NULL, retired_tx = NULL, retired_idx = NULL, retired_time = NULL
       WHERE retired_block > ?`,
    ),
    unretireAchievements: db.prepare(
      `UPDATE achievements SET retired_block = NULL, retired_tx = NULL, retired_idx = NULL, retired_time = NULL
       WHERE retired_block > ?`,
    ),
    rewindProgress: db.prepare("DELETE FROM progress WHERE block > ?"),
    purchase: db.prepare("SELECT player_id, day, score, recorded_block, settled_block FROM purchases WHERE game_id = ?"),
    insertPurchase: db.prepare(
      `INSERT INTO purchases (game_id, player_id, day, stake, price, referrer, referral, burned_quote, burned, margin, supply,
         factor, reference, vault_paved, purchased_block, purchased_time)
       VALUES (:game_id, :player_id, :day, :stake, :price, :referrer, :referral, :burned_quote, :burned, :margin, :supply,
         :factor, :reference, :vault_paved, :block, :time)`,
    ),
    recordPurchase: db.prepare(
      "UPDATE purchases SET score = :score, expired = :expired, recorded_block = :block WHERE game_id = :game_id",
    ),
    settlePurchase: db.prepare(
      "UPDATE purchases SET threshold = :threshold, reward = :reward, settled_block = :block WHERE game_id = :game_id",
    ),
    insertCobbleAmount: db.prepare(
      `INSERT INTO cobble_amounts (block, tx, idx, subject, id, cobbles, kind, time)
       VALUES (:block, :tx, :idx, :subject, :id, :cobbles, :kind, :time)`,
    ),
    insertCobbleClaim: db.prepare(
      `INSERT INTO cobble_claims (block, tx, idx, player_id, kind, id, period, cobbles, balance, time)
       VALUES (:block, :tx, :idx, :player_id, :kind, :id, :period, :cobbles, :balance, :time)`,
    ),
    insertCreditClaim: db.prepare(
      `INSERT INTO credit_claims (block, tx, idx, player_id, kind, period, credits, time)
       VALUES (:block, :tx, :idx, :player_id, :kind, :period, :credits, :time)`,
    ),
    insertCreditSpend: db.prepare(
      `INSERT INTO credit_spends (block, tx, idx, player_id, game_id, credits, time)
       VALUES (:block, :tx, :idx, :player_id, :game_id, :credits, :time)`,
    ),
    insertPack: db.prepare(
      `INSERT INTO packs (block, tx, idx, pack_id, cobbles, price, active, time)
       VALUES (:block, :tx, :idx, :pack_id, :cobbles, :price, :active, :time)`,
    ),
    insertSale: db.prepare(
      `INSERT INTO sales (block, tx, idx, player_id, price, referrer, referral, burned_quote, burned, margin, supply, vault_paved, time)
       VALUES (:block, :tx, :idx, :player_id, :price, :referrer, :referral, :burned_quote, :burned, :margin, :supply, :vault_paved, :time)`,
    ),
    insertPackPurchase: db.prepare(
      `INSERT INTO pack_purchases (block, tx, idx, player_id, pack_id, cobbles, price, referrer, balance, sale_idx, time)
       VALUES (:block, :tx, :idx, :player_id, :pack_id, :cobbles, :price, :referrer, :balance, :sale_idx, :time)`,
    ),
    // The pack as set at block `?` (the last PackSet of the id), and the oldest Sold that no PackBought has taken.
    pack: db.prepare(
      "SELECT cobbles, price, active FROM packs WHERE pack_id = ? AND block <= ? ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
    ),
    // The Sold that no PackBought has taken yet. Only the latest sale can be one (a Sold is paired in its own transaction, and a
    // second Sold while one waits halts), so the lookup reads that one row by the primary key, however many sales there are.
    pendingSale: db.prepare(PENDING_SALE),
    // A Sold of block ? that its transaction left without a PackBought (the end-of-block check).
    unpairedSaleIn: db.prepare(
      `SELECT s.tx, s.idx FROM sales s
       WHERE s.block = ? AND NOT EXISTS (SELECT 1 FROM pack_purchases p WHERE p.block = s.block AND p.tx = s.tx AND p.sale_idx = s.idx)
       ORDER BY s.tx, s.idx LIMIT 1`,
    ),
    insertSkinPrice: db.prepare(
      `INSERT INTO skin_prices (block, tx, idx, theme, plan, cobbles, time)
       VALUES (:block, :tx, :idx, :theme, :plan, :cobbles, :time)`,
    ),
    insertSkinPurchase: db.prepare(
      `INSERT INTO skin_purchases (block, tx, idx, player_id, theme, plan, cobbles, balance, time)
       VALUES (:block, :tx, :idx, :player_id, :theme, :plan, :cobbles, :balance, :time)`,
    ),
    insertCobbleSpend: db.prepare(
      `INSERT INTO cobble_spends (block, tx, idx, player_id, spender, reason, cobbles, balance, time)
       VALUES (:block, :tx, :idx, :player_id, :spender, :reason, :cobbles, :balance, :time)`,
    ),
    insertXpGain: db.prepare(
      `INSERT INTO xp_gains (block, tx, idx, player_id, source, xp, total, level, time)
       VALUES (:block, :tx, :idx, :player_id, :source, :xp, :total, :level, :time)`,
    ),
    // A player's XP: the total of its last XpGained, 0 before the first.
    xpTotal: (player: string): number => {
      const row = db
        .prepare("SELECT total FROM xp_gains WHERE player_id = ? ORDER BY block DESC, tx DESC, idx DESC LIMIT 1")
        .get(player) as { total: number } | undefined;
      return Number(row?.total ?? 0);
    },
    insertSkinActive: db.prepare(
      `INSERT INTO skin_actives (block, tx, idx, player_id, active, time)
       VALUES (:block, :tx, :idx, :player_id, :active, :time)`,
    ),
    // The price of a skin in force at block `?` (the last SkinPriced of (theme, plan)), and whether a player owns it.
    skinPrice: db.prepare(
      "SELECT cobbles FROM skin_prices WHERE theme = ? AND plan = ? AND block <= ? ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
    ),
    skinOwned: db.prepare("SELECT 1 FROM skin_purchases WHERE player_id = ? AND theme = ? AND plan = ?"),
    // Account's `CobblesSpent` of a skin (#1182): the player's, in block ? and transaction ?, before event ?, its reason and cobbles.
    skinSpend: db.prepare(
      "SELECT 1 FROM cobble_spends WHERE player_id = ? AND block = ? AND tx = ? AND idx < ? AND reason = ? AND cobbles = ?",
    ),
    cobbleClaim: db.prepare("SELECT 1 FROM cobble_claims WHERE player_id = ? AND kind = ? AND id = ? AND period = ?"),
    creditClaim: db.prepare("SELECT 1 FROM credit_claims WHERE player_id = ? AND kind = ? AND period = ?"),
    creditSpend: db.prepare("SELECT 1 FROM credit_spends WHERE game_id = ?"),
    freeGame: db.prepare(
      `SELECT player_id FROM games WHERE contract = 'challenge' AND game_id = ? AND price = '${padded(0n)}'`,
    ),
    // The player's last running balance (cobbles) and credits: the last row of the ledger (claims, pack purchases, skin purchases
    // and spends), 0 / 0 before any.
    cobbleBalance: (player: string): bigint => {
      const row = db
        .prepare(
          `SELECT balance FROM (
             SELECT block, tx, idx, balance FROM cobble_claims WHERE player_id = :p
             UNION ALL
             SELECT block, tx, idx, balance FROM pack_purchases WHERE player_id = :p
             UNION ALL
             SELECT block, tx, idx, balance FROM skin_purchases WHERE player_id = :p
             UNION ALL
             SELECT block, tx, idx, balance FROM cobble_spends WHERE player_id = :p
           ) ORDER BY block DESC, tx DESC, idx DESC LIMIT 1`,
        )
        .get({ p: player }) as { balance: number } | undefined;
      return BigInt(row?.balance ?? 0);
    },
    creditBalance: (player: string): number => {
      const row = db
        .prepare(
          `SELECT credits FROM (
             SELECT block, tx, idx, credits FROM credit_claims WHERE player_id = :p
             UNION ALL
             SELECT block, tx, idx, credits FROM credit_spends WHERE player_id = :p
           ) ORDER BY block DESC, tx DESC, idx DESC LIMIT 1`,
        )
        .get({ p: player }) as { credits: number } | undefined;
      return row?.credits ?? 0;
    },
    rewindCobbleAmounts: db.prepare("DELETE FROM cobble_amounts WHERE block > ?"),
    rewindCobbleClaims: db.prepare("DELETE FROM cobble_claims WHERE block > ?"),
    rewindCreditClaims: db.prepare("DELETE FROM credit_claims WHERE block > ?"),
    rewindCreditSpends: db.prepare("DELETE FROM credit_spends WHERE block > ?"),
    rewindPackPurchases: db.prepare("DELETE FROM pack_purchases WHERE block > ?"),
    rewindSkinPrices: db.prepare("DELETE FROM skin_prices WHERE block > ?"),
    rewindSkinPurchases: db.prepare("DELETE FROM skin_purchases WHERE block > ?"),
    rewindSkinActives: db.prepare("DELETE FROM skin_actives WHERE block > ?"),
    rewindCobbleSpends: db.prepare("DELETE FROM cobble_spends WHERE block > ?"),
    rewindXpGains: db.prepare("DELETE FROM xp_gains WHERE block > ?"),
    pvpAttack: db.prepare("SELECT status, defender FROM pvp_attacks WHERE attacker = ? AND id = ?"),
    insertPvpAttack: db.prepare(
      `INSERT INTO pvp_attacks (attacker, id, defender, npc, offer, target, tiles, opened_block, opened_time, status)
       VALUES (:attacker, :id, :defender, :npc, :offer, :target, :tiles, :block, :time, :status)`,
    ),
    finishPvpAttack: db.prepare(
      `UPDATE pvp_attacks SET status = :status, score = :score, stars = :stars, gained = :gained, lost = :lost,
         finished_block = :block, finished_time = :time
       WHERE attacker = :attacker AND id = :id`,
    ),
    rewindPvpAttacks: db.prepare("DELETE FROM pvp_attacks WHERE opened_block > ?"),
    unfinishPvpAttacks: db.prepare(
      `UPDATE pvp_attacks SET status = 1, score = NULL, stars = NULL, gained = NULL, lost = NULL, finished_block = NULL,
         finished_time = NULL
       WHERE finished_block > ?`,
    ),
    insertVaultClaim: db.prepare(
      `INSERT INTO vault_claims (block, tx, idx, tx_hash, account, kind, recipient, amount, time)
       VALUES (:block, :tx, :idx, :tx_hash, :account, :kind, :recipient, :amount, :time)`,
    ),
    rewindVaultClaims: db.prepare("DELETE FROM vault_claims WHERE block > ?"),
    insertRename: db.prepare(
      `INSERT INTO renames (block, tx, idx, player_id, name, name_key, cobbles, count, time)
       VALUES (:block, :tx, :idx, :player_id, :name, :name_key, :cobbles, :count, :time)`,
    ),
    rewindRenames: db.prepare("DELETE FROM renames WHERE block > ?"),
    rewindSales: db.prepare("DELETE FROM sales WHERE block > ?"),
    rewindPacks: db.prepare("DELETE FROM packs WHERE block > ?"),
    economyDay: db.prepare("SELECT 1 FROM economy_days WHERE day = ?"),
    insertEconomyDay: db.prepare(
      `INSERT INTO economy_days (day, mean, weight, prior, ema_after, closed_block, closed_time)
       VALUES (:day, :mean, :weight, :prior, :ema_after, :block, :time)`,
    ),
    rewindPurchases: db.prepare("DELETE FROM purchases WHERE purchased_block > ?"),
    unrecordPurchases: db.prepare(
      "UPDATE purchases SET score = NULL, expired = NULL, recorded_block = NULL WHERE recorded_block > ?",
    ),
    unsettlePurchases: db.prepare(
      "UPDATE purchases SET threshold = NULL, reward = NULL, settled_block = NULL WHERE settled_block > ?",
    ),
    rewindEconomyDays: db.prepare("DELETE FROM economy_days WHERE closed_block > ?"),
    rewindPodium: db.prepare("DELETE FROM podium WHERE close_block > ?"),
    rewindEvents: db.prepare("DELETE FROM events WHERE block > ?"),
    rewindBlocks: db.prepare("DELETE FROM blocks WHERE number > ?"),
    pruneBlocks: db.prepare("DELETE FROM blocks WHERE number < ?"),
  };
}
