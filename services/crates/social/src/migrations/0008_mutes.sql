-- 8 (S2, #1232): when a player last saw their followers (`seeFollowers`), and the mutes (private, not signed).
ALTER TABLE players ADD COLUMN followers_seen_at INTEGER NOT NULL DEFAULT 0;
CREATE TABLE mutes (muter TEXT NOT NULL, muted TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (muter, muted))
  WITHOUT ROWID;
