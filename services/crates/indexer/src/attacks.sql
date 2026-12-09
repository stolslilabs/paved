-- The attack v2 (#1228, part 4; `attacks.rs`), beside `schema.sql`'s `pvp_attacks` (the TypeScript store's, which keeps
-- the attack's opening and end). Each row is written by one event and deleted by a rewind below its block.

-- An attack's moves (`AttackPlayed`), the replay's source: `move` from 0, the plan, discarded or built turned to
-- `orientation` at (x, y), the running score after it. At most the deck's tiles per attack (32 at 27 slots, a
-- Story level's for an NPC), a few attacks per player and day.
CREATE TABLE IF NOT EXISTS attack_moves (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, attacker TEXT NOT NULL, id INTEGER NOT NULL,
  move INTEGER NOT NULL, plan INTEGER NOT NULL, discard INTEGER NOT NULL, orientation INTEGER NOT NULL,
  x INTEGER NOT NULL, y INTEGER NOT NULL, score INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE UNIQUE INDEX IF NOT EXISTS attack_moves_attack ON attack_moves (attacker, id, move);

-- An attack's end (`AttackFinished`), what `pvp_attacks` does not keep: the engine's game its moves were played in. One
-- row per attack.
CREATE TABLE IF NOT EXISTS attack_ends (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, attacker TEXT NOT NULL, id INTEGER NOT NULL,
  game_id INTEGER NOT NULL, time INTEGER NOT NULL,
  PRIMARY KEY (block, tx, idx)
);
CREATE UNIQUE INDEX IF NOT EXISTS attack_ends_attack ON attack_ends (attacker, id);
