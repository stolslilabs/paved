-- 18 (S6, #1236 part 1): moderation (`social.md` 5.2). The reports gain their conversation (a sealed conversation's
-- message ids are the envelopes', another sequence than the World's), an id the moderators name them by, and their
-- handling; the World's reports kept so far are copied in order. From this version a deletion keeps a reported World
-- message's filtered `text` too (with its original and signature, migration 3's rule), which only a report shows.
ALTER TABLE reports RENAME TO reports_world;
CREATE TABLE reports (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  conversation TEXT NOT NULL,
  message INTEGER NOT NULL,
  reporter TEXT NOT NULL,
  reason TEXT NOT NULL,
  at INTEGER NOT NULL,
  handled_at INTEGER,
  handled_by TEXT,
  UNIQUE (conversation, message, reporter)
);
INSERT INTO reports (conversation, message, reporter, reason, at)
  SELECT 'world', message, reporter, reason, at FROM reports_world ORDER BY at, message, reporter;
DROP TABLE reports_world;
CREATE INDEX reports_by_handling ON reports (handled_at, id);
-- What a sealed report revealed: each message's text, proved by its franking key against the commitment its sender
-- signed (`messaging-encryption.md` 8). The keys are not kept: the proof was checked once, at intake.
CREATE TABLE revealed (
  report INTEGER NOT NULL REFERENCES reports (id),
  message INTEGER NOT NULL,
  author TEXT NOT NULL,
  at INTEGER NOT NULL,
  text TEXT NOT NULL,
  PRIMARY KEY (report, message)
) WITHOUT ROWID;
-- A ban (no session, no login) or a World mute (no World message) of an account, until `until` (NULL: no end).
CREATE TABLE sanctions (
  account TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('ban', 'mute')),
  until INTEGER,
  at INTEGER NOT NULL,
  PRIMARY KEY (account, kind)
) WITHOUT ROWID;
-- Every moderator's action, appended and never edited.
CREATE TABLE moderation_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at INTEGER NOT NULL,
  moderator TEXT NOT NULL,
  action TEXT NOT NULL,
  target TEXT NOT NULL,
  detail TEXT NOT NULL
);
CREATE TRIGGER moderation_log_kept_on_update BEFORE UPDATE ON moderation_log
  BEGIN SELECT RAISE(ABORT, 'the moderation log is never edited'); END;
CREATE TRIGGER moderation_log_kept_on_delete BEFORE DELETE ON moderation_log
  BEGIN SELECT RAISE(ABORT, 'the moderation log is never edited'); END;
-- The World's word list, in its order (the rowid's), managed by the moderators; `--social-words` seeds it once.
CREATE TABLE words (word TEXT PRIMARY KEY);
-- A sealed message a moderator deleted: its envelope emptied, served as "Message deleted".
ALTER TABLE envelopes ADD COLUMN deleted_at INTEGER;
