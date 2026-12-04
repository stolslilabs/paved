-- 2 (S1 part 2, #1231): the login's challenges, each given once and taken once (`social.md` 5.3). A challenge is bound to
-- the origin it names and its expiry; the expired ones are dropped when a new one is given.
CREATE TABLE challenges (
  nonce TEXT PRIMARY KEY,
  origin TEXT NOT NULL,
  expires_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX challenges_by_expiry ON challenges (expires_at);
