-- The chests and the shop (#1228, part 2; `chests.rs`, `shop.rs`), as `estate.sql`'s tables. One row per chest granted,
-- filled by its opening and its claim (a rewind empties the steps above its block); per player and day, 3 PvP chests and
-- that day's Story chests.
CREATE TABLE IF NOT EXISTS chests (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, player_id TEXT NOT NULL,
  rank INTEGER NOT NULL, league INTEGER NOT NULL, origin INTEGER NOT NULL, day INTEGER NOT NULL, time INTEGER NOT NULL,
  opened_block INTEGER, opened_tx INTEGER, opened_idx INTEGER, plans INTEGER, cobbles INTEGER, opened_time INTEGER,
  claimed_block INTEGER, claimed_tx INTEGER, claimed_idx INTEGER, plan INTEGER, claimed_time INTEGER,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS chests_player ON chests (player_id, block);

-- A chest not granted (`reason` 1 the day's PvP cap, 2 a full queue): at most one per game over.
CREATE TABLE IF NOT EXISTS chest_drops (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, player_id TEXT NOT NULL,
  rank INTEGER NOT NULL, origin INTEGER NOT NULL, reason INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS chest_drops_player ON chest_drops (player_id, block);

-- The daily shop's purchases: at most 3 per player and day (one per offer).
CREATE TABLE IF NOT EXISTS shop_purchases (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, player_id TEXT NOT NULL,
  day INTEGER NOT NULL, slot INTEGER NOT NULL, plan INTEGER NOT NULL, price INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx), UNIQUE (player_id, day, slot)
);
CREATE INDEX IF NOT EXISTS shop_purchases_day ON shop_purchases (day, slot);
