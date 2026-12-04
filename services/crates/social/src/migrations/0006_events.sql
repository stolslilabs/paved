-- 6 (S3, #1233 part 5): the socket's events, numbered per conversation (`seq`, from 1, one higher each), so that a client
-- that reconnects is sent what it missed. The latest `socket::EVENTS_KEPT` of each conversation are kept; an older resume
-- is told to read the page again. `message` is the message the event is about; `deleted` whether it is its deletion.
CREATE TABLE events (
  conversation TEXT NOT NULL,
  seq INTEGER NOT NULL,
  message INTEGER NOT NULL,
  deleted INTEGER NOT NULL,
  PRIMARY KEY (conversation, seq)
) WITHOUT ROWID;
