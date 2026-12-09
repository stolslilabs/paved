-- The indexer's tables (#1225), table for table and column for column those of `@paved/indexer` (`store.ts`'s SCHEMA,
-- schema 22), so that the two indexers' databases can be compared (tests/differential.rs). The schema version is the
-- store's `SCHEMA_VERSION` (a new series, `r1`, `r2` and `r3` since #1228, `r4` since #1230, `r5` since #1228's shop,
-- `r6` since #1230's crowns, `r7` since #1228's village, `r8` since #1228's attack, `r9` since #1230's search, `r10` since
-- its lists' activity, `r11` since #1230's keys, `r12` since #1229's Trial, `r13` since its Puzzle, `r14` since #1228's
-- ranking, `r15` since its records,
-- `r16` since #1229's Tournament, `r17` since its Joust, `r18` since its Expedition, `r19` since its
-- Masterpiece, `r20` since its Colossus): each indexer refuses the other's database.
--
-- Bounded integers (game id, score, mode, day id, every time: all below 2^53) are INTEGER; felts (player id, price,
-- referrer) are fixed-width lowercase hex text, 66 characters; Economy's amounts (u256, u128) are decimal text.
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
