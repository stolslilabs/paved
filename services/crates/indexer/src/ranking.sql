-- The players' ranking by crowns (#1228, part 5; `ranking.rs`), kept at write time beside `crowns.sql`: one row per
-- player village (no NPC), its last `crowns` row's count, hold and roll time, the position of the event that brought it
-- to that count (an event that leaves the count keeps it) and the block of its last write. One row per player.
CREATE TABLE IF NOT EXISTS ranking (
  player_id TEXT PRIMARY KEY, crowns INTEGER NOT NULL, block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  held INTEGER NOT NULL, rolled INTEGER NOT NULL, wrote INTEGER NOT NULL
);
-- `wrote` last: the reads filter on it from the index alone.
CREATE INDEX IF NOT EXISTS ranking_order ON ranking (crowns DESC, block, tx, idx, player_id, wrote);
-- The rows written above a block (the served one, a rewind's), and those a season's reset can lower.
CREATE INDEX IF NOT EXISTS ranking_wrote ON ranking (wrote);
CREATE INDEX IF NOT EXISTS ranking_whole ON ranking (crowns + held);
