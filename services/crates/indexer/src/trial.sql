-- Trial (#1229, part 1a; `trial.rs`), each row written by one event and deleted by a rewind above its block. Per game:
-- one `trial_games` row at its start and one `trial_ends` row at its end. Per prize claimed (a Puzzle day): one
-- `trial_prizes` row. A Puzzle day pruned to its final ranking
-- (`puzzle.rs`, part 1b) keeps only some of its games and ends.
CREATE TABLE IF NOT EXISTS trial_games (
  block INTEGER NOT NULL, game_id INTEGER PRIMARY KEY, player TEXT NOT NULL, context INTEGER NOT NULL,
  deck_seed TEXT NOT NULL, time INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS trial_games_player ON trial_games (player, block);
-- `recorded`: the game ended before its context's end, and its organiser recorded it.
CREATE TABLE IF NOT EXISTS trial_ends (
  block INTEGER NOT NULL, game_id INTEGER PRIMARY KEY, score INTEGER NOT NULL, recorded INTEGER NOT NULL,
  time INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS trial_prizes (
  block INTEGER NOT NULL, kind INTEGER NOT NULL, period INTEGER NOT NULL, player TEXT NOT NULL, cobbles INTEGER NOT NULL,
  time INTEGER NOT NULL, PRIMARY KEY (kind, period)
);
CREATE INDEX IF NOT EXISTS trial_prizes_player ON trial_prizes (player, block);
