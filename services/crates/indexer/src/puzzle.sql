-- Trial and the Puzzle (#1229, part 1; `puzzle.rs`), each row written by one event and deleted by a rewind above its
-- block. Per context: its deck seed, once. Per Puzzle game ended: one `trial_ends` row, and one `puzzle_records` row when
-- it ranks (the contract allows any number a day). Per day claimed: one `puzzle_claims` row. A day ended below the final
-- block keeps its final ranking only (`puzzle::prune`): each player's best record, its seed and its claim.
CREATE TABLE IF NOT EXISTS trial_seeds (block INTEGER NOT NULL, context INTEGER PRIMARY KEY, deck_seed TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS trial_ends (
  block INTEGER NOT NULL, game_id INTEGER PRIMARY KEY, player TEXT NOT NULL, context INTEGER NOT NULL,
  score INTEGER NOT NULL, recorded INTEGER NOT NULL
);
-- `ord`: the contract's completion order. `best`: the player's best of the day then; `leader`: the day's first then.
CREATE TABLE IF NOT EXISTS puzzle_records (
  block INTEGER NOT NULL, ord INTEGER PRIMARY KEY, day INTEGER NOT NULL, player TEXT NOT NULL, game_id INTEGER NOT NULL,
  score INTEGER NOT NULL, time INTEGER NOT NULL, best INTEGER NOT NULL, leader INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS puzzle_records_day ON puzzle_records (day, best, player);
CREATE INDEX IF NOT EXISTS puzzle_records_game ON puzzle_records (game_id);
CREATE TABLE IF NOT EXISTS puzzle_claims (block INTEGER NOT NULL, day INTEGER PRIMARY KEY, player TEXT NOT NULL);
