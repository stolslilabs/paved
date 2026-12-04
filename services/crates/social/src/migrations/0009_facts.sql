-- 9 (S2, #1232): each player's facts as the indexer last served them (name, level), kept by the service so that the
-- search by name and the ranking read the players it knows without one indexer read each. A cache, not the truth: a
-- profile served is read again from the indexer.
CREATE TABLE player_facts (account TEXT PRIMARY KEY, name TEXT, level INTEGER NOT NULL, read_at INTEGER NOT NULL)
  WITHOUT ROWID;
