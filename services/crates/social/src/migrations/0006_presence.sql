-- 6 (S2, #1232): presence (`services.md` 8.1): the last authenticated activity, written at most once a minute, and the
-- setting that hides it.
ALTER TABLE players ADD COLUMN last_seen INTEGER;
ALTER TABLE players ADD COLUMN presence_hidden INTEGER NOT NULL DEFAULT 0;
