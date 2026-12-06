-- 15 (S4, #1234 part 4a2): when a member asked for the guild's next epoch (`messaging-encryption.md` 6.2), on its latest.
ALTER TABLE epochs ADD COLUMN requested_at INTEGER;
