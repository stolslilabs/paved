-- 3 (S2, #1232): the follows, each kept with its follower's signature over the SNIP-12 `Follow` (`social.md` 2), and the
-- blocks, private and not signed. A block removes both follows between its two players; neither is shown to the blocked.
CREATE TABLE follows (
  follower TEXT NOT NULL,
  followed TEXT NOT NULL,
  at INTEGER NOT NULL,
  signature_r TEXT NOT NULL,
  signature_s TEXT NOT NULL,
  PRIMARY KEY (follower, followed)
) WITHOUT ROWID;
CREATE INDEX follows_by_followed ON follows (followed, follower);
CREATE TABLE blocks (
  blocker TEXT NOT NULL,
  blocked TEXT NOT NULL,
  at INTEGER NOT NULL,
  PRIMARY KEY (blocker, blocked)
) WITHOUT ROWID;
CREATE INDEX blocks_by_blocked ON blocks (blocked, blocker);
