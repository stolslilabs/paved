-- The chests (#1228, part 2; `chests.rs`): this indexer's own tables, as `estate.sql`'s. A rewind
-- deletes the rows written above its block and empties the steps (opened, claimed) taken above it.

-- One row per chest granted; its opening, then its claim, fill the rest. Rows per player and day: at most 3 PvP chests
-- (`PVP_CHESTS_PER_DAY`) and the Story chests of the levels first won with 3 stars that day.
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
