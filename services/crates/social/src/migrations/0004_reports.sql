-- 4 (S3, #1233 part 4): the reports' intake: once per player and message; the moderators' side is S6 (#1236).
CREATE TABLE reports (
  message INTEGER NOT NULL,
  reporter TEXT NOT NULL,
  reason TEXT NOT NULL,
  at INTEGER NOT NULL,
  PRIMARY KEY (message, reporter)
) WITHOUT ROWID;
