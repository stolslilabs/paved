-- 14 (S4, #1234 part 4a1): the guilds' epochs (`messaging-encryption.md` 6): each `EpochRecord` as signed, and when the
-- service took it.
CREATE TABLE epochs (
  guild INTEGER NOT NULL,
  number INTEGER NOT NULL,
  record TEXT NOT NULL,
  accepted_at INTEGER NOT NULL,
  PRIMARY KEY (guild, number)
) WITHOUT ROWID;
