-- 1 (S1, #1231): the sessions. A token is stored as its SHA-256 only; `public_key` is the key the login checked, kept so
-- that a later signed message is checked without an RPC call (`social.md` 5.3).
CREATE TABLE sessions (
  token_hash BLOB PRIMARY KEY,
  account TEXT NOT NULL,
  public_key TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX sessions_by_account ON sessions (account);
CREATE INDEX sessions_by_expiry ON sessions (expires_at);
