-- The players' ranking by crowns (#1228, part 5; `ranking.rs`), kept at write time beside `crowns.sql`: one row per
-- player village (no NPC) that has a `crowns` row, its count now (its last row's, `crowns_of`) and the position of the
-- event that brought it to that count (an event that leaves the count as it was, a draw, keeps it). The order: the
-- count descending, then that position ascending, the chain order (who reached the count first). A rewind rebuilds the
-- rows it reaches from `crowns` (`ranking::rewind`). One row per player, rewritten at each change of their count.
CREATE TABLE IF NOT EXISTS ranking (
  player_id TEXT PRIMARY KEY, crowns INTEGER NOT NULL, block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS ranking_order ON ranking (crowns DESC, block, tx, idx);
-- The rows written above a block (the served one, a rewind's): a few at most.
CREATE INDEX IF NOT EXISTS ranking_block ON ranking (block);
