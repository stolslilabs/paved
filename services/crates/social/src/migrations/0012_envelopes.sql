-- 12 (S4, #1234 part 2): the private messages (`messaging-encryption.md` 5): the `SealedEnvelope` as signed, never a
-- text; `at` the service's time, `counter` the sender's.
CREATE TABLE envelopes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  conversation TEXT NOT NULL,
  author TEXT NOT NULL,
  at INTEGER NOT NULL,
  counter INTEGER NOT NULL,
  envelope TEXT NOT NULL
);
CREATE INDEX envelopes_by_conversation ON envelopes (conversation, author, id);
