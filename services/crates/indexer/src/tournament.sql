-- The weekly Tournament (#1229, part 2; `tournament.rs`), each row written by one event and deleted by a rewind above its
-- block (a game's result by one above `recorded_block`). Per player and week: one `tournament_entrants` row at the
-- registration, one `tournament_seats` row at the draw, at most six `tournament_games` rows (one per round entered, its
-- result on the same row), at most one `tournament_claims` row. Per week: one `tournament_draws` row. A past week keeps
-- every row: its bracket is its final result, bounded by those eight rows per player.
CREATE TABLE IF NOT EXISTS tournament_entrants (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, grp INTEGER NOT NULL, idx INTEGER NOT NULL,
  PRIMARY KEY (week, player), UNIQUE (week, grp, idx)
);
CREATE TABLE IF NOT EXISTS tournament_draws (block INTEGER NOT NULL, week INTEGER PRIMARY KEY, word TEXT NOT NULL);
-- `into`: the lowest group of the block played in; `size`: the bracket's players; `players`: the block's.
CREATE TABLE IF NOT EXISTS tournament_seats (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, into_grp INTEGER NOT NULL,
  bracket INTEGER NOT NULL, seat INTEGER NOT NULL, size INTEGER NOT NULL, players INTEGER NOT NULL,
  PRIMARY KEY (week, player), UNIQUE (week, into_grp, bracket, seat)
);
-- `side`: the seat's bits above the round's. `score`, `time`: `TournamentRecorded`'s, null until then.
CREATE TABLE IF NOT EXISTS tournament_games (
  block INTEGER NOT NULL, week INTEGER NOT NULL, into_grp INTEGER NOT NULL, bracket INTEGER NOT NULL,
  round INTEGER NOT NULL, side INTEGER NOT NULL, player TEXT NOT NULL, game_id INTEGER NOT NULL, score INTEGER,
  time INTEGER, recorded_block INTEGER, PRIMARY KEY (week, into_grp, bracket, round, side), UNIQUE (week, player, round)
);
CREATE TABLE IF NOT EXISTS tournament_claims (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, reached INTEGER NOT NULL,
  champion INTEGER NOT NULL, cobbles INTEGER NOT NULL, PRIMARY KEY (week, player)
);
