-- 8 (S2, #1232): when a player last saw their followers (`seeFollowers`), by the service's clock, as each follow's
-- `stored_at` (a follow's `at` is its signer's, up to `FOLLOW_SKEW_S` ahead); and the mutes (private, not signed).
ALTER TABLE players ADD COLUMN followers_seen_at INTEGER NOT NULL DEFAULT 0;
ALTER TABLE follows ADD COLUMN stored_at INTEGER NOT NULL DEFAULT 0;
UPDATE follows SET stored_at = at;
CREATE TABLE mutes (muter TEXT NOT NULL, muted TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (muter, muted))
  WITHOUT ROWID;
