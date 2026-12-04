-- 3 (S3, #1233): the World's messages. `text` is the filtered text every reader is served, `original` the text as its
-- author signed it, kept with the signed fields and the signature for the moderators only (`social.md` 5.2 and 5.4).
-- A deletion empties `text`, and `original` and the signature unless a report holds the message. The ids never come
-- back (AUTOINCREMENT): a reply names its target by id. `repeat_key` (the rules' `repeat_key`) stays after a deletion,
-- so deleting one's last message does not lift the repeat refusal.
CREATE TABLE messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  conversation TEXT NOT NULL,
  author TEXT NOT NULL,
  author_level INTEGER NOT NULL,
  at INTEGER NOT NULL,
  text TEXT,
  original TEXT,
  reply_to INTEGER,
  signed_at INTEGER NOT NULL,
  counter TEXT NOT NULL,
  signature_r TEXT,
  signature_s TEXT,
  deleted_at INTEGER,
  repeat_key BLOB NOT NULL
);
CREATE INDEX messages_by_conversation ON messages (conversation, id);
CREATE INDEX messages_by_author ON messages (author, conversation, id);
-- Each player's last signed counter: a signed message is taken once, its counter above the last.
CREATE TABLE counters (
  account TEXT PRIMARY KEY,
  counter TEXT NOT NULL
) WITHOUT ROWID;
-- The reports' intake: once per player and message; the moderators' side is S6 (#1236).
CREATE TABLE reports (
  message INTEGER NOT NULL,
  reporter TEXT NOT NULL,
  reason TEXT NOT NULL,
  at INTEGER NOT NULL,
  PRIMARY KEY (message, reporter)
) WITHOUT ROWID;
