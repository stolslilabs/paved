-- The estate and the inventory (#1228, part 1; `estate.rs`): this indexer's own tables, beside `schema.sql` (the
-- TypeScript store's). Each row is written by one event and deleted by a rewind below its block.
CREATE TABLE IF NOT EXISTS estates (
  player_id TEXT PRIMARY KEY,
  starter INTEGER NOT NULL,
  founded_block INTEGER NOT NULL,
  founded_tx INTEGER NOT NULL,
  founded_idx INTEGER NOT NULL,
  founded_time INTEGER NOT NULL
);

-- `kind` 'town_hall' (`value` the level reached) or 'layout_slot' (`value` the slot), `cobbles` its price.
CREATE TABLE IF NOT EXISTS estate_upgrades (
  block INTEGER NOT NULL,
  tx INTEGER NOT NULL,
  idx INTEGER NOT NULL,
  player_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  value INTEGER NOT NULL,
  cobbles INTEGER NOT NULL,
  time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS estate_upgrades_player ON estate_upgrades (player_id, block);

-- The inventory's history: the copies of a plan an event added, and why (`origin` 'founded'; the chests' and the
-- shop's in part 2).
CREATE TABLE IF NOT EXISTS inventory_adds (
  block INTEGER NOT NULL,
  tx INTEGER NOT NULL,
  idx INTEGER NOT NULL,
  plan INTEGER NOT NULL,
  player_id TEXT NOT NULL,
  copies INTEGER NOT NULL,
  origin TEXT NOT NULL,
  time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx, plan)
);
CREATE INDEX IF NOT EXISTS inventory_adds_player ON inventory_adds (player_id, plan);
