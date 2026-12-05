-- The guilds (#1230, part 1; `social.md` 5.1), from Guild's events: this indexer's own tables (`@paved/indexer` has
-- none). Every row is written at its event's chain position and never changed but a guild's disband, so each read is made
-- as of the served block, and a rewind deletes by block (and clears a disband after it).
--
-- GuildCreated: one row per guild, its name as sent (its normal form) and its key, lowercased: unique among the live
-- guilds, as the contract's name index. GuildDisbanded sets disbanded_block: the name is free from there.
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
-- The memberships: one row per change of a player's (a creation, a join, a leave, a kick, a rank or leader change, a
-- disband), with their guild after it (0: none), their rank (0 Recruit to 4 Leader) and when they joined. A player's last
-- row at or before a block is their membership then. A leader change writes two rows at the same position.
CREATE TABLE IF NOT EXISTS guild_members (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  player_id TEXT NOT NULL, guild_id INTEGER NOT NULL, rank INTEGER NOT NULL, joined_time INTEGER NOT NULL,
  PRIMARY KEY (player_id, block, tx, idx)
);
CREATE INDEX IF NOT EXISTS guild_members_guild ON guild_members (guild_id, block);
-- The guild's log: one row per event of a guild. kind: created, settings, disbanded, joined, left, kicked, promoted,
-- demoted, leader, rotation_claimed, rotation_cancelled; player the member the line is about (the new leader, the heir),
-- actor who did it (the leader for the settings and the disband, the old leader for a leader change); rank a rank
-- change's new rank; detail a join's way (1 open, 2 request, 3 invitation) or a leader change's cause (1 transfer, 2
-- rotation).
CREATE TABLE IF NOT EXISTS guild_log (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL,
  guild_id INTEGER NOT NULL, kind TEXT NOT NULL, player TEXT, actor TEXT, rank INTEGER, detail INTEGER,
  time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS guild_log_guild ON guild_log (guild_id, block, tx, idx);
