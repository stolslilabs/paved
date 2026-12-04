-- 6 (S2, #1232): presence (`services.md` 8.1: the last authenticated activity, written at most once a minute, and the
-- setting that hides it), when a player last saw their followers (`seeFollowers`), and the mutes (private, not signed).
ALTER TABLE players ADD COLUMN last_seen INTEGER;
ALTER TABLE players ADD COLUMN presence_hidden INTEGER NOT NULL DEFAULT 0;
ALTER TABLE players ADD COLUMN followers_seen_at INTEGER NOT NULL DEFAULT 0;
CREATE TABLE mutes (muter TEXT NOT NULL, muted TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (muter, muted))
  WITHOUT ROWID;
