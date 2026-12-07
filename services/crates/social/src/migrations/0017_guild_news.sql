-- 17 (S5, #1235 part 2): a guild's description and announcements (`social.md` 6.3), and its members' read marks. Each
-- write names `head`, the indexer's block its author's rank was checked at (#1235's proposal 2). The announcements keep
-- the 20 latest of each guild (`GUILD_ANNOUNCEMENTS_KEPT`); `author_name` is the author's name when posted. Each text is
-- kept with its author's signed `WorldMessage` (`message`, JSON) and `signature` (JSON); `guild_text_counters` holds each
-- author's last counter in a guild, which must rise.
CREATE TABLE guild_descriptions (
  guild INTEGER PRIMARY KEY, text TEXT NOT NULL, author TEXT NOT NULL, edited_at INTEGER NOT NULL, head INTEGER NOT NULL,
  message TEXT NOT NULL, signature TEXT NOT NULL
);
CREATE TABLE guild_announcements (
  id INTEGER PRIMARY KEY AUTOINCREMENT, guild INTEGER NOT NULL, author TEXT NOT NULL, author_name TEXT,
  text TEXT NOT NULL, at INTEGER NOT NULL, edited_at INTEGER, head INTEGER NOT NULL, message TEXT NOT NULL,
  signature TEXT NOT NULL
);
CREATE INDEX guild_announcements_guild ON guild_announcements (guild, at, id);
CREATE TABLE guild_reads (
  guild INTEGER NOT NULL, player TEXT NOT NULL, read_at INTEGER NOT NULL, PRIMARY KEY (guild, player)
);
CREATE TABLE guild_text_counters (
  guild INTEGER NOT NULL, author TEXT NOT NULL, counter TEXT NOT NULL, PRIMARY KEY (guild, author)
);
