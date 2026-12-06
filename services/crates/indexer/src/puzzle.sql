-- Trial and the Puzzle (#1229, part 1; `puzzle.rs`), as `estate.sql`'s tables: each row is written by one event and
-- deleted by a rewind below its block. Rows written: per game, one `trial_games` and (once over) one `trial_ends`; per
-- Puzzle game that ranks, one `puzzle_records`; per Puzzle day won and claimed, one `puzzle_claims`. A day's ranking is
-- each player's last `best` record of the day, so a past day keeps its final ranking without a rewrite.

-- A seeded game's start (`TrialStarted`): its player, its context (kind, period, round) and the context's deck seed.
CREATE TABLE IF NOT EXISTS trial_games (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, game_id INTEGER NOT NULL, player TEXT NOT NULL,
  context INTEGER NOT NULL, deck_seed TEXT NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE UNIQUE INDEX IF NOT EXISTS trial_games_id ON trial_games (game_id);
CREATE INDEX IF NOT EXISTS trial_games_context ON trial_games (context, block);

-- Its end (`TrialOver`): its score, and whether its organiser recorded it (it ended before its context's end).
CREATE TABLE IF NOT EXISTS trial_ends (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, game_id INTEGER NOT NULL, score INTEGER NOT NULL,
  recorded INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE UNIQUE INDEX IF NOT EXISTS trial_ends_id ON trial_ends (game_id);

-- A Puzzle game ranked (`PuzzleRecorded`): its score, time (its last move's block) and completion order (`ord`, the
-- contract's counter), whether it is the player's best of the day and the day's first place then.
CREATE TABLE IF NOT EXISTS puzzle_records (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, day INTEGER NOT NULL, player TEXT NOT NULL,
  game_id INTEGER NOT NULL, score INTEGER NOT NULL, time INTEGER NOT NULL, ord INTEGER NOT NULL, best INTEGER NOT NULL,
  leader INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE UNIQUE INDEX IF NOT EXISTS puzzle_records_game ON puzzle_records (game_id);
CREATE INDEX IF NOT EXISTS puzzle_records_day ON puzzle_records (day, best, player, ord);
CREATE INDEX IF NOT EXISTS puzzle_records_leader ON puzzle_records (player, leader, day);

-- A day's prize claimed (`PuzzlePrizeClaimed`): one per day.
CREATE TABLE IF NOT EXISTS puzzle_claims (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, player TEXT NOT NULL, day INTEGER NOT NULL,
  cobbles INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE UNIQUE INDEX IF NOT EXISTS puzzle_claims_day ON puzzle_claims (day);
