-- A player's records (#1228, part 5b; `records.rs`): one row per structure a Challenge game closes (`Scored`), for the
-- game's player, in the season the Matchmaker's clock gave its block's time (0: before season 1, or no clock). One row per
-- structure closed: a game closes some tens, so a player's rows per day are some tens per game played. A rewind deletes
-- by block.
CREATE TABLE IF NOT EXISTS scores (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, game_id INTEGER NOT NULL, player_id TEXT NOT NULL,
  season INTEGER NOT NULL, category INTEGER NOT NULL, size INTEGER NOT NULL, points INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS scores_player ON scores (player_id, block);
