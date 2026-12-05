-- The village (#1228, part 3; `village.rs`), as `estate.sql`'s tables. One row per save of a layout and one per
-- activation; the contract bounds neither, each is a transaction of the player's (a layout is at most 3 felts).
CREATE TABLE IF NOT EXISTS layouts (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, player_id TEXT NOT NULL, slot INTEGER NOT NULL,
  tiles INTEGER NOT NULL, slots INTEGER NOT NULL, score INTEGER NOT NULL, active INTEGER NOT NULL,
  packed TEXT NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS layouts_player ON layouts (player_id, slot, block);

CREATE TABLE IF NOT EXISTS layout_activations (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, player_id TEXT NOT NULL, slot INTEGER NOT NULL,
  time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS layout_activations_player ON layout_activations (player_id, block);
