-- 19 (S6, #1236 part 2): the accounts whose data was deleted on request, by the SHA-256 of their address only
-- (`moderation::sealed_account`): a guild's next epoch may leave out such a member while they have no messaging key
-- (`deletion`), since they are still a member on chain.
CREATE TABLE deleted_accounts (account_hash TEXT PRIMARY KEY, at INTEGER NOT NULL) WITHOUT ROWID;
-- The moderation log stays never edited but in one way: the retention seals a deleted account's address in its entries
-- (`target` replaced by its SHA-256, `sha256:` and 64 digits) when the private messages kept for the other player go,
-- a year after the deletion at the latest (`retention`).
DROP TRIGGER moderation_log_kept_on_update;
CREATE TRIGGER moderation_log_kept_on_update BEFORE UPDATE ON moderation_log
  WHEN NOT (NEW.id = OLD.id AND NEW.at = OLD.at AND NEW.moderator = OLD.moderator AND NEW.action = OLD.action
    AND NEW.detail = OLD.detail AND OLD.target NOT LIKE 'sha256:%' AND NEW.target LIKE 'sha256:%'
    AND length(NEW.target) = 71)
  BEGIN SELECT RAISE(ABORT, 'the moderation log is never edited'); END;
