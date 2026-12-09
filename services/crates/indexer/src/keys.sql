-- The accounts' key history (#1230, part 3; `keys.rs`), from OpenZeppelin's `OwnerAdded` (added 1) and `OwnerRemoved`
-- (added 0) of every account: one row per event at its chain position, the ranges derived at the read as of the served
-- block. Nothing is checked (an account's events are its own code's), and a rewind deletes by block.
CREATE TABLE IF NOT EXISTS account_keys (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, account TEXT NOT NULL, key TEXT NOT NULL,
  added INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE INDEX IF NOT EXISTS account_keys_account ON account_keys (account, block, tx, idx);
