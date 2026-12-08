-- The weekly Joust (#1229, part 3; `joust.rs`), each row written by one event and deleted by a rewind above its block (a
-- game's result by one above `recorded_block`). Per guild and week: one `joust_teams` row at the registration, one
-- `joust_pairs` row at the pairing, one `joust_settlements` row at the settlement. Per player and week: at most three
-- `joust_games` rows (one per game entered, its result on the same row) and at most one `joust_claims` row. Per week: one
-- `joust_pairings` row. A guild's week settled at or below the history's floor is compacted (`joust::prune`) to its
-- final standing: each player's best game (the first that reached it) and their last game when it was never recorded;
-- its registration, pair, settlement and claims stay. Kept depth: every past week, at most those rows.
-- `rating`: the guild's at its registration, the one its band is drawn from.
CREATE TABLE IF NOT EXISTS joust_teams (
  block INTEGER NOT NULL, week INTEGER NOT NULL, guild_id INTEGER NOT NULL, band INTEGER NOT NULL, idx INTEGER NOT NULL,
  rating INTEGER NOT NULL, PRIMARY KEY (week, guild_id), UNIQUE (week, band, idx)
);
CREATE TABLE IF NOT EXISTS joust_pairings (block INTEGER NOT NULL, week INTEGER PRIMARY KEY, word TEXT NOT NULL);
-- `opponent`: 0 a bye.
CREATE TABLE IF NOT EXISTS joust_pairs (
  block INTEGER NOT NULL, week INTEGER NOT NULL, guild_id INTEGER NOT NULL, opponent INTEGER NOT NULL,
  PRIMARY KEY (week, guild_id)
);
-- `game`: the player's 1 to 3 of the week; `member`: their number in their guild's week (from 1, as the contract's top
-- ten names them). From `JoustRecorded`, null until then: the score, the player's best and the guild's total before it,
-- and the event's position (the earlier of two equal bests ranks first). `entered`: set by the compaction, the
-- player's games of the week (the rows it deleted counted).
CREATE TABLE IF NOT EXISTS joust_games (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, game INTEGER NOT NULL, guild_id INTEGER NOT NULL,
  member INTEGER NOT NULL, game_id INTEGER NOT NULL, score INTEGER, best_before INTEGER, total_before INTEGER,
  total INTEGER, recorded_block INTEGER, recorded_tx INTEGER, recorded_idx INTEGER, entered INTEGER,
  PRIMARY KEY (week, player, game), UNIQUE (game_id)
);
CREATE INDEX IF NOT EXISTS joust_games_guild ON joust_games (week, guild_id);
-- `outcome`: 1 a win, 2 a loss, 3 a draw, 4 a bye; the rating before and after it.
CREATE TABLE IF NOT EXISTS joust_settlements (
  block INTEGER NOT NULL, week INTEGER NOT NULL, guild_id INTEGER NOT NULL, opponent INTEGER NOT NULL,
  total INTEGER NOT NULL, outcome INTEGER NOT NULL, before INTEGER NOT NULL, after INTEGER NOT NULL,
  PRIMARY KEY (week, guild_id)
);
CREATE INDEX IF NOT EXISTS joust_settlements_guild ON joust_settlements (guild_id, week);
CREATE TABLE IF NOT EXISTS joust_claims (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, guild_id INTEGER NOT NULL,
  cobbles INTEGER NOT NULL, PRIMARY KEY (week, player)
);
