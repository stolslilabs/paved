-- 11 (S4, #1234 part 1): the key directory (`messaging-encryption.md` 3). Each version of an account's messaging key
-- binding is kept (a reader opens old messages with it): its `KeyBinding` as signed, and when the service took it.
CREATE TABLE keys (
  account TEXT NOT NULL,
  version INTEGER NOT NULL,
  binding TEXT NOT NULL,
  accepted_at INTEGER NOT NULL,
  PRIMARY KEY (account, version)
) WITHOUT ROWID;
