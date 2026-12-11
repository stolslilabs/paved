-- The Colossus (#1229, part 6; `colossus.rs`), the weekly site of `Colossus`, each row written by one event (or by the
-- compaction) and deleted by a rewind above its block. Per week: one `colossus_sites` row (its open), one
-- `colossus_boards` row a board raised (13 for one ring, 1,761 at most for twenty), at most four `colossus_tiers` rows and
-- one `colossus_completions` row; one `colossus_tiles` row a hole filled and one `colossus_seals` row a hole sealed (the
-- site's holes at most: 36 a district, 144 the heart). Per builder and week: at most 21 tiles (three a day) and at most
-- five `colossus_claims` rows (the four tiers and the top ten's place, each claimed once). A week whose next site is opened
-- at or below the history's floor is over and no rewind reaches it: it is compacted (`colossus::prune`) to one
-- `colossus_builders` row a builder (their tiles, stones, time and cards used) and each board's counters (`added`,
-- `tiles`, `sealed` on its row, `compacted` set); its tiles and seals are deleted, its site, boards, tiers, completion and
-- claims stay. Kept depth: every past week, its boards and at most six rows per builder.
CREATE TABLE IF NOT EXISTS colossus_sites (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, week INTEGER NOT NULL, rings INTEGER NOT NULL,
  seed TEXT NOT NULL, PRIMARY KEY (week)
);
-- `raised`: the stones the start set; `added`, `tiles`, `sealed`: the stones, tiles and seals of a compacted week's
-- tiles (0 until then: the tiles' rows hold them).
CREATE TABLE IF NOT EXISTS colossus_boards (
  block INTEGER NOT NULL, week INTEGER NOT NULL, board INTEGER NOT NULL, raised INTEGER NOT NULL,
  added INTEGER NOT NULL DEFAULT 0, tiles INTEGER NOT NULL DEFAULT 0, sealed INTEGER NOT NULL DEFAULT 0,
  compacted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (week, board)
);
-- `time`: the block's; `stones`: the builder's; `sealed`: the holes sealed after it; `gauge`: the site's stones after it.
CREATE TABLE IF NOT EXISTS colossus_tiles (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, time INTEGER NOT NULL, week INTEGER NOT NULL,
  player TEXT NOT NULL, board INTEGER NOT NULL, card INTEGER NOT NULL, plan INTEGER NOT NULL,
  orientation INTEGER NOT NULL, x INTEGER NOT NULL, y INTEGER NOT NULL, stones INTEGER NOT NULL, sealed INTEGER NOT NULL,
  gauge INTEGER NOT NULL, PRIMARY KEY (week, board, x, y)
);
CREATE INDEX IF NOT EXISTS colossus_tiles_player ON colossus_tiles (week, player);
CREATE INDEX IF NOT EXISTS colossus_tiles_order ON colossus_tiles (week, block, tx, idx);
-- `cell`: `y x size + x` of the board.
CREATE TABLE IF NOT EXISTS colossus_seals (
  block INTEGER NOT NULL, week INTEGER NOT NULL, board INTEGER NOT NULL, cell INTEGER NOT NULL,
  PRIMARY KEY (week, board, cell)
);
CREATE TABLE IF NOT EXISTS colossus_tiers (
  block INTEGER NOT NULL, week INTEGER NOT NULL, tier INTEGER NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (week, tier)
);
CREATE TABLE IF NOT EXISTS colossus_completions (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, week INTEGER NOT NULL, capstone TEXT NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (week)
);
-- A compacted week's builder: written by `colossus::prune` (`block` the floor), from their tiles.
CREATE TABLE IF NOT EXISTS colossus_builders (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, tiles INTEGER NOT NULL, stones INTEGER NOT NULL,
  at INTEGER NOT NULL, used INTEGER NOT NULL, PRIMARY KEY (week, player)
);
-- `tiers`: the tiers claimed by it (bit `t`); `place`: the top ten's place claimed (0 none).
CREATE TABLE IF NOT EXISTS colossus_claims (
  block INTEGER NOT NULL, idx INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, tiers INTEGER NOT NULL,
  place INTEGER NOT NULL, cobbles INTEGER NOT NULL, PRIMARY KEY (week, player, block, idx)
);
