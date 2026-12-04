-- 3 (S2, #1232): the players the service knows (an account that signed in once); the follows, each with its follower's
-- signature over the SNIP-12 `Follow`; the follows asked in the last minute (the rate, kept across a restart); the
-- blocks, private and not signed.
CREATE TABLE players (account TEXT PRIMARY KEY, since INTEGER NOT NULL) WITHOUT ROWID;
CREATE TABLE follows (
  follower TEXT NOT NULL,
  followed TEXT NOT NULL,
  at INTEGER NOT NULL,
  signature_r TEXT NOT NULL,
  signature_s TEXT NOT NULL,
  PRIMARY KEY (follower, followed)
) WITHOUT ROWID;
CREATE TABLE follow_requests (follower TEXT NOT NULL, at INTEGER NOT NULL);
CREATE INDEX follow_requests_by_follower ON follow_requests (follower, at);
CREATE TABLE blocks (blocker TEXT NOT NULL, blocked TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (blocker, blocked))
  WITHOUT ROWID;
