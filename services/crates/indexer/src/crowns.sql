-- The villages' crowns (#1230; `social.md` 5.1), from the Matchmaker's Crowns events: this indexer's own table, read by
-- a guild's requirements. One row per count an event leaves (a settlement writes both villages'), so a village's last
-- row at or before a block is its count then (`crowns_of`: a hold is out of it until its release); a rewind deletes by
-- block.
CREATE TABLE IF NOT EXISTS crowns (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  player_id TEXT NOT NULL, crowns INTEGER NOT NULL,
  PRIMARY KEY (player_id, block, tx, idx)
);
