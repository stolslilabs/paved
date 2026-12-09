-- The Masterpiece (#1229, part 5; `masterpiece.rs`), the weekly boards of `Masterpiece`, each row written by one event and
-- deleted by a rewind above its block. Per week: at most seven `masterpiece_days` rows (a day's twelve cards, the same for
-- every board). Per player and week: one `masterpiece_boards` row (their first open), at most seven `masterpiece_opens`
-- rows (a day each), at most 84 `masterpiece_moves` rows (a card each: seven days of twelve) and at most one
-- `masterpiece_claims` row. A week whose next weeks' cards are drawn at or below the history's floor is over and no
-- rewind reaches it: it is compacted (`masterpiece::prune`) to each board's last open and last move (its final
-- masterpiece, score and bucket; `n` its moves counted), its board marked `compacted`; its days, boards and claims stay.
-- Kept depth: every past week, seven rows a week and at most four rows per player.
CREATE TABLE IF NOT EXISTS masterpiece_days (
  block INTEGER NOT NULL, week INTEGER NOT NULL, day INTEGER NOT NULL, cards TEXT NOT NULL, PRIMARY KEY (week, day)
);
CREATE TABLE IF NOT EXISTS masterpiece_boards (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL,
  game_id INTEGER NOT NULL, compacted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (week, player)
);
-- `hand`: the card in hand after the open (`1 + 12 d + c`, 0 none); `moves`: the board's moves before it.
CREATE TABLE IF NOT EXISTS masterpiece_opens (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, day INTEGER NOT NULL, hand INTEGER NOT NULL,
  moves INTEGER NOT NULL, PRIMARY KEY (week, player, day)
);
-- `n`: the board's move, from 1; `card`: the card played; `orientation` 0 a discard; `points`, `size` (0: none),
-- `discards`, `score`, `bucket` (plus 1, 0 not counted): the board after it; `hand`: the next card in hand.
CREATE TABLE IF NOT EXISTS masterpiece_moves (
  block INTEGER NOT NULL, tx INTEGER NOT NULL, idx INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL,
  n INTEGER NOT NULL, card INTEGER NOT NULL, plan INTEGER NOT NULL, orientation INTEGER NOT NULL, x INTEGER NOT NULL,
  y INTEGER NOT NULL, points INTEGER NOT NULL, size INTEGER NOT NULL, discards INTEGER NOT NULL, score INTEGER NOT NULL,
  bucket INTEGER NOT NULL, hand INTEGER NOT NULL, PRIMARY KEY (week, player, n)
);
CREATE TABLE IF NOT EXISTS masterpiece_claims (
  block INTEGER NOT NULL, week INTEGER NOT NULL, player TEXT NOT NULL, place INTEGER NOT NULL, counted INTEGER NOT NULL,
  tier INTEGER NOT NULL, cobbles INTEGER NOT NULL, PRIMARY KEY (week, player)
);
