-- The guilds (#1230; `social.md` 5.1), from Guild's events: this indexer's own tables. Every row is kept at its event's
-- position (only a disband changes one), so a read is made as of the served block and a rewind deletes by block.
-- GuildCreated: one row per guild, its name and its lowercased key, unique among the live guilds (the contract's index).
CREATE TABLE IF NOT EXISTS guilds (
  guild_id INTEGER PRIMARY KEY, name TEXT NOT NULL, name_key TEXT NOT NULL, created_block INTEGER NOT NULL,
  created_time INTEGER NOT NULL, disbanded_block INTEGER, disbanded_time INTEGER
);
CREATE INDEX IF NOT EXISTS guilds_name ON guilds (name_key);
-- GuildCreated and GuildSettingsChanged, one row each: a guild's last row at or before a block is its settings then.
CREATE TABLE IF NOT EXISTS guild_settings (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  guild_id INTEGER NOT NULL, emblem INTEGER NOT NULL, join_type INTEGER NOT NULL, min_level INTEGER NOT NULL,
  min_crowns INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS guild_settings_guild ON guild_settings (guild_id, block, tx, idx);
-- The memberships, one row per change of a player's: their guild after it (0: none), their rank (0 Recruit to 4 Leader)
-- and when they joined. A player's last row at or before a block is their membership then.
CREATE TABLE IF NOT EXISTS guild_members (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  player_id TEXT NOT NULL, guild_id INTEGER NOT NULL, rank INTEGER NOT NULL, joined_time INTEGER NOT NULL,
  PRIMARY KEY (player_id, block, tx, idx)
);
CREATE INDEX IF NOT EXISTS guild_members_guild ON guild_members (guild_id, block);
-- The search's index (#1230, part 2), kept at GuildCreated: one row per word start of the name (`guild_lists::words`),
-- the lowercased name from there to its end, `first` 1 at the name's own start. A query by name is a prefix range on it.
CREATE TABLE IF NOT EXISTS guild_words (
  word TEXT NOT NULL, guild_id INTEGER NOT NULL, first INTEGER NOT NULL, block INTEGER NOT NULL,
  PRIMARY KEY (word, guild_id)
);
-- The lists' activity (#1230, part 2b): one row per Guild event, its guild and its block's time. A guild's activity is
-- its rows of the last week, read by time: the block headers that `events` would need are pruned.
CREATE TABLE IF NOT EXISTS guild_activity (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, guild_id INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS guild_activity_time ON guild_activity (time, guild_id);
