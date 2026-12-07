-- The Puzzle (#1229, part 1b; `puzzle.rs`), beside Trial's tables (`trial.sql`, whose games, ends and prizes it reads),
-- each row written by one event and deleted by a rewind above its block. Per Puzzle game that ranks: one `puzzle_records`
-- row (the contract allows any number of tries a day). A day ended below the final block keeps its final ranking only
-- (`puzzle::prune`): each player's best record and its game, the context's first game (its deck seed), the open games.
-- `ord`: the contract's completion order. `best`: the player's best of the day then; `leader`: the day's first then.
CREATE TABLE IF NOT EXISTS puzzle_records (
  block INTEGER NOT NULL, ord INTEGER PRIMARY KEY, day INTEGER NOT NULL, player TEXT NOT NULL, game_id INTEGER NOT NULL,
  score INTEGER NOT NULL, time INTEGER NOT NULL, best INTEGER NOT NULL, leader INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS puzzle_records_day ON puzzle_records (day, best, player);
CREATE INDEX IF NOT EXISTS puzzle_records_game ON puzzle_records (game_id);
CREATE INDEX IF NOT EXISTS trial_games_context ON trial_games (context, game_id);
