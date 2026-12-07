-- 16 (S5, #1235 part 1): the guilds' signed join requests and invitations (`social.md` 6.3), each kept with its signature
-- and the joining player's nonce it names until it is redeemed on chain (that nonce raised), declined, cancelled or past
-- its expiry. One request per player; one invitation per guild and invitee. `head`: the indexer's block the guild (and
-- the inviter's rank) was checked at (#1235's proposal 2).
CREATE TABLE guild_requests (
  player TEXT PRIMARY KEY, guild INTEGER NOT NULL, message TEXT NOT NULL, nonce INTEGER NOT NULL,
  expiry INTEGER NOT NULL, sent_at INTEGER NOT NULL, request TEXT NOT NULL, signature TEXT NOT NULL, head INTEGER NOT NULL
);
CREATE INDEX guild_requests_guild ON guild_requests (guild, sent_at);
CREATE TABLE guild_invitations (
  guild INTEGER NOT NULL, invitee TEXT NOT NULL, inviter TEXT NOT NULL, nonce INTEGER NOT NULL,
  expiry INTEGER NOT NULL, sent_at INTEGER NOT NULL, invitation TEXT NOT NULL, signature TEXT NOT NULL, head INTEGER NOT NULL,
  PRIMARY KEY (guild, invitee)
);
CREATE INDEX guild_invitations_invitee ON guild_invitations (invitee, sent_at);
