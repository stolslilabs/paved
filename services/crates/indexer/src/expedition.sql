-- The Expedition (#1229, part 4; `expedition.rs`), Voyage's week-long boards, each row written by one event and deleted
-- by a rewind above its block. Per week: one `expedition_bags` row (the week's first draw). Per player and week: one
-- `expedition_boards` row (their first draw), at most seven `expedition_draws` rows (a day each), at most 42
-- `expedition_moves` rows (a card each: the bag holds 42) and at most one `expedition_claims` row. A week whose next
-- week's bag is drawn at or below the history's floor is over and no rewind reaches it: it is compacted
-- (`expedition::prune`) to its final result, each board's last move (its total and objectives, `n` its moves counted);
-- its bag, boards and claims stay. Kept depth: every past week, at most three rows per player.
CREATE TABLE IF NOT EXISTS expedition_bags (
  block INTEGER NOT NULL, kind INTEGER NOT NULL, week INTEGER NOT NULL, bag TEXT NOT NULL, PRIMARY KEY (kind, week)
);
CREATE TABLE IF NOT EXISTS expedition_boards (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL,
  game_id INTEGER NOT NULL, PRIMARY KEY (week, player)
);
-- `hand`: the cards held after the draw (bit `c` for card `c` of the bag); `moves`: the board's moves before it.
CREATE TABLE IF NOT EXISTS expedition_draws (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, day INTEGER NOT NULL, hand INTEGER NOT NULL,
  drawn INTEGER NOT NULL, lost INTEGER NOT NULL, moves INTEGER NOT NULL, PRIMARY KEY (week, player, day)
);
-- `n`: the board's move, from 1; `orientation` 0 a discard; `total`, `done`: the week's total and objectives after it.
CREATE TABLE IF NOT EXISTS expedition_moves (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL,
  n INTEGER NOT NULL, card INTEGER NOT NULL, plan INTEGER NOT NULL, orientation INTEGER NOT NULL, x INTEGER NOT NULL,
  y INTEGER NOT NULL, total INTEGER NOT NULL, done INTEGER NOT NULL, PRIMARY KEY (week, player, n)
);
CREATE TABLE IF NOT EXISTS expedition_claims (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, tier INTEGER NOT NULL,
  cobbles INTEGER NOT NULL, PRIMARY KEY (week, player)
);
