-- 10 (S3, #1233 part 10): each player's read mark of each conversation (`markRead`): the last message id it had then,
-- so a message is unread when it comes after it (ids only rise); when they first saw the private messages' notice
-- (`seeNotice`) and first opened the Chat tab (`visitChat`), by the service's clock.
CREATE TABLE reads (
  player TEXT NOT NULL,
  conversation TEXT NOT NULL,
  message INTEGER NOT NULL,
  PRIMARY KEY (player, conversation)
) WITHOUT ROWID;
ALTER TABLE players ADD COLUMN notice_seen_at INTEGER;
ALTER TABLE players ADD COLUMN chat_visited_at INTEGER;
