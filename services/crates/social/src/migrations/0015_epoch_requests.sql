-- 15 (S4, #1234 part 4a2): when the guild's next epoch fell due (`messaging-encryption.md` 6.2), on its latest: the first
-- request of a member, or binding taken of a member it wraps (a membership change is read from the indexer's log).
ALTER TABLE epochs ADD COLUMN due_at INTEGER;
