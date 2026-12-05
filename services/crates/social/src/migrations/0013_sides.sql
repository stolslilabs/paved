-- 13 (S4, #1234 part 3): each player's side of a private conversation (game-core's `PrivateSide`): they wrote in it or
-- accepted the other's request; they declined it (cleared once they write or accept). The envelopes by time, for the
-- retention (a year).
CREATE TABLE sides (
  player TEXT NOT NULL,
  conversation TEXT NOT NULL,
  accepted INTEGER NOT NULL,
  declined INTEGER NOT NULL,
  PRIMARY KEY (player, conversation)
) WITHOUT ROWID;
CREATE INDEX envelopes_by_time ON envelopes (at);
-- A player who wrote in a conversation before this migration has accepted it, as one who writes after it.
INSERT INTO sides (player, conversation, accepted, declined)
  SELECT DISTINCT author, conversation, 1, 0 FROM envelopes;
