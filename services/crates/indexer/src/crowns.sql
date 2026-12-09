-- The villages' crowns (#1230; `social.md` 5.1), from the Matchmaker's events: this indexer's own tables, read by a
-- guild's requirements. One row per change of a village's (a settlement and a draw change both villages'): its count
-- after it (`crowns_of`: a hold is out of it until its release), its hold, and the time of the last call that rolled
-- it into the season then (0: none), so a village's last row at or before a block gives `league(village).crowns` at any
-- time after it (`seasons.rs`). `time`: its block's, which places it in a season (a player's Hall of Fame, `records.rs`).
-- A rewind deletes by block.
CREATE TABLE IF NOT EXISTS crowns (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  player_id TEXT NOT NULL, crowns INTEGER NOT NULL, held INTEGER NOT NULL, rolled_time INTEGER NOT NULL,
  time INTEGER NOT NULL, PRIMARY KEY (player_id, block, tx, idx)
);
-- SeasonClockSet: season 1's first second (0: unset); the last row at or before a block is the clock then.
CREATE TABLE IF NOT EXISTS season_clocks (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, start INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
