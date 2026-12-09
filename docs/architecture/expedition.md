# The Expedition (client)

The weekly individual event, from the design proposal of 2026-11-09: one board for the whole week, six tiles a day, four landmarks to
reach, four score tiers and no ranking. This note says what the client runs today. Nothing is on chain: the whole event is the mock
ledger's (`VITE_DATA_SOURCE=mock`), and on `chain` Play shows no Expedition card.

## The calendar

One expedition every week (the owner's ask of 2026-11-10 for the weekly events, in place of the proposal's first week of a season): a
new one starts when one ends.

| When (UTC) | What |
|---|---|
| Monday 00:00 to Sunday 24:00 | The board is open. Each day brings 6 tiles, drawn at the day's first visit. |
| From the next Monday | The week's tier is shown and its Cobbles claimed, beside the new week's map. |

The four seasons' maps come in turn, a week each (winter, spring, summer, autumn), whatever the real season.

## The rules (`packages/game-core/src/expedition.ts`)

- **The ration.** 6 tiles a day, the hand holds 12. The board keeps the last day it drew; a draw brings the rations due since then, up
  to 12 in hand, and the rest is lost. The whole hand is in view and laid in any order. A day's draw comes before its first move,
  whatever the route: the source settles it before it takes a move, and the board takes none until the day is drawn.
- **The bag.** 42 cards, the same for every explorer of the week, each board drawing them in an order of its own (its seed). The bag
  holds the cards the map's objectives need, then cards of the base deck kept by the week's seed.
- **The map.** 11 by 12 cells, the camp (a game's starter) at its centre row, the landmarks written at the start. A cell outside takes
  no tile. Every map has the two villages on the camp's road, the ruin and the old crossroads; the season's landmark is the farthest:
  the ruined citadel (winter), the old road (spring), the great wonder (summer), the sacred wood (autumn).
- **The trail.** A tile is laid next to the camp, a tile already laid or a landmark already reached, and matches every tile it touches.
  A landmark is reached by a tile laid against one of its tiles; until then it anchors nothing.
- **The objectives.** Reach the old crossroads (+300), surround the ruin (+600), link the two villages by one closed road (+900), the
  season's landmark (+1,500). A bonus is added once, beside the structure's own points.
- **The score.** The board's structures as in a Training game, less 50 per discard, plus the bonuses. A discard takes 50 from the
  total, bonuses included (at most what the total holds), the same in the bubble, on the board and in the replay.
- **The tiers.** Scout 4,000 (20 Cobbles), Pathfinder 6,000 (40), Explorer 8,000 (70), Cartographer 10,000 (100). The highest tier
  reached pays, claimed from the next Monday at level 3. No XP, no chest.

The board is a village's game on the engine (`EngineGame.village`: tiles given one by one, the map's cells as its territory); the
engine itself is unchanged.

## Where it lives

- Rules: `packages/game-core/src/expedition.ts` (`Expedition`, its log played again).
- Source and hooks: `packages/app/src/data/expedition-source.ts`, `expedition.ts`; the board on the page, `expedition-game.ts`
  (`ExpeditionGame`: the hand's pick is the tile the board places, each move applied at once and sent in order).
- Mock: `packages/app/src/data/mock/expedition.ts` (pure), run by `MockLedger` (`expedition*` methods), given by `mockExpedition`.
- Pages: `/play/expedition` (a view of Play's drawer), `/expedition` (the account's board of the week).
- Scenes: `scenes/expedition-scene.tsx`, `containers/expedition-hand.tsx` (the board's strip), the card in
  `containers/play-modes.tsx`; the board is the boards' scene (`BoardScene`, mode `expedition`).

## Read differently from the proposal

- One map per season, not four drawn in turn; the seasons come by the week, not by the calendar.
- The bag always holds the cards the map's objectives need; the proposal checks each layout with a planning bot instead.
- The sacred wood's grove is a wonder tile (the deck has no plain forest tile): closing its ring also scores the wonder's 900.
- The board's whole order is drawn at its first visit from its seed; on chain each day's ration is drawn at that day's first call.
- The result's shares ("78 % reached the crossroads") and its count of explorers are drawn from the week: no other explorer plays.

## On chain (`Voyage`, #1197)

The class of the week-long boards fed day by day (#1178's map): `Voyage` holds the Expedition (`ExpeditionComponent`), the
bags (`RationComponent`) and the calendar (`SchedulableComponent`, kind `KIND_EXPEDITION`), on the `Engine` class; the
Masterpiece (#1198) has a class of its own on the same components (`masterpiece.md`, "On chain"). The pure rules are
`contracts/src/expedition/` (the maps, the score, the tiers, the board's felt) and `contracts/src/ration/rules.cairo` (the
bag, the daily draw). Its ports: `Replay` and `Draw` local; `PurseClaim` remote
(`Account.credit_at_level`, `Voyage` a reporter of `Account`).

### The board

- **An engine game** keyed by `(kind, player, period)`. Its first open writes the camp and the week's landmarks with one replay
  of no move (`engine::replay`, `Board.placed`: the ids from `PLACED_ID`, as the client's `write`), the game kept. Each move is
  then one replayed move on that game: the tile is the card's plan (given, not drawn), the engine checks the cell (free, its
  neighbours in `u32`) and the edges, places, assesses and keeps the game. The engine is unchanged (`ENGINE_VERSION` stays 2).
- **One felt** (`expedition::packing::Board`, read once and written once by an open and by a move): the game, the hand (the
  last day drawn, the cards held, the cards gone from the bag, 42 bits each), the engine's score after the last move, the
  week's total, the sites reached, the objectives done, the surround rings (8 bits each) and the claim.
- **The cells bounded**: the map's 11 x 12 is a check of the coordinates (`expedition::rules::on_map`), no territory stored.
  **The trail**: a side neighbour that is the camp or a landmark of a site reached is known without a read (the map's
  constants and the board's bits); a laid tile costs one read of its position, made only when no known neighbour is on the
  trail.

### The ration (open point 1: each day, the default)

- **`open(period)`**, the current week only: the first call of a day draws, once (`'Expedition: day drawn'`). One VRF word
  (`DrawableComponent`, salt `draw_salt('EXPEDITION', Poseidon(period, player), day)`, the view `draw_salt`): the rations due
  since the last day drawn, each card picked among the bag's cards still to come by the engine's `draw_from_bitmap` on the
  word, the first picks into the hand up to 12, the others lost. A move needs today drawn (`'Expedition: draw first'`).
- **The bag**: the week's first draw also seeds the bag, `Poseidon(kind, week, word)`: the map's needs first (each the lowest
  deck index of its plan after the starter), then the rest kept from the simple deck by the engine's selection sampling
  (`types::deck::sample`), in plan code order, one felt of 5 bits a card (`bags`, event `BagDrawn`). A card is its place in the
  bag; a move names it.
- game-core computes the same (`expeditionChainBag(week, seed)`, `expeditionBagSeed`, `rationPicks`). The mock keeps its own
  bag and order (`expeditionBag`, `expeditionOrder`, unchanged): it stores a board as its week, seed and log and rebuilds the
  order from them, so a changed order would break the boards it saved (a test replays one saved before #1197).

### The objectives (constant cost on the move just made)

- **Reach**: the sites at the move's sides set their bits (no read: the landmarks are constants).
- **Surround**: the move's cell sets its bit in the ring of the site's tile; done at 8 bits.
- **Close**: the closed roots of the laid tile's areas of the category, then each site tile's roots against them
  (`structure::state`). A structure closes on the move that lays one of its tiles, so a closing through the site's tiles is
  found on that move, as the client's closings. A road or a city scores on the move that closes it (a game of one player), so
  it is tested only when the move scored. A forest scores only if no road along it is open: on the move that closes the
  grove's forest through its three tiles, the component runs the engine's own scan of that forest
  (`structure::forest::scan`, what `assess_forest` runs on the move), and the objective is done only if it finds no open road,
  the client's "a closing through the landmark's tiles". (A first version gated it on the engine's forest count, which another
  forest scoring on the same move could have satisfied.) A search over game-core's autumn board (every plan and orientation
  in any one, then any two, of the ring's six cells, written freely or laid) found no board where the grove's forest closes
  with a road open: its ring road closes with it. The scan holds whatever the map.
- **The landmarks' tiles written at the first open** (proposal 4), chosen by measure against reading the map's storage when a
  neighbour is looked up. The second strategy was prototyped (not merged) on `Voyage`'s modules built alone: the board made
  with no landmark written, and the engine's neighbourhood read (`tile_at`, `wonder_at`) reading one map slot at each empty
  position. Test profile, L2 gas:

  | Strategy | A board's open (x2) | A move (x4) | A week of 42 cards |
  |---|---:|---:|---:|
  | Written at the first open (chosen) | 21,638,431 | 6,202,718 | 21.6 M + 42 x 6.20 M = 282.1 M |
  | Read from the map at a look-up | 4,752,468 | 6,684,418 | 4.8 M + 42 x 6.68 M = 285.5 M |

  The look-up saves 16.9 M once a board and costs 481,700 on every move (the empty positions of the move's 8 neighbours,
  read again), 20.2 M over a week, before it writes a landmark's structure when the trail first touches it, which it must for
  the structure state to merge, and before the branch it adds to every neighbourhood read of the shared `Engine` class.

### The claim

`claim(period)` once the period is over (`'Expedition: week not over'`): the highest tier of the stored total, once
(`'Expedition: already claimed'`), none under 4,000 (`'Expedition: no tier reached'`); one call, `Account.credit_at_level(player,
cobbles, 3)`, which reads the level from the slot it credits (`'Purse: level too low'`).

### Calls (the plan's row "a move of the Expedition; a claim": 0; 1)

An open calls nothing but the VRF (and the `Engine` class by library call when it makes a board), a move only the `Engine`
class, a claim `Account` once. `tests::voyage` opens and plays with no `Account` set, and its claim then reverts on the missing
`Account`.

### Parity

`contracts/fixtures/expedition.json`, written by `packages/game-core/scripts/expedition-fixture.ts`, read by
`paved::tests::voyage` and `__tests__/expedition-parity.test.ts`: four weeks' bags from their first word; a week of each season
replayed from given words (every draw with its losses and hand, every move's total and objectives, two discards, cells refused
off the map, off the trail and on an edge); scripted boards completing each season's landmark, the villages and the ruin; the
tiers round each threshold.

### Measures

- **Size** (release CASM, counted as `scripts/class-sizes.sh` counts, 2026-12-05): `Voyage` 51,722 (63.1 % of the cap, 22,006
  under the 73,728 line, for the Masterpiece; 43,214 before the forest scan, which costs 8,508); `Account` 26,364
  (`credit_at_level` added); `Engine` 65,973, unchanged.
- **Gas** (`contracts/tests/gas.cairo`, x1 to x6, test profile, L2 gas; each ceiling the figure + 5 %):

  | Test | Entry point | L2 gas |
  |---|---|---:|
  | x1 | `open`, the week's first: its bag drawn, a board made (the camp and six landmark tiles written), six cards | 35,307,486 |
  | x2 | `open`, a new board in a week with its bag | 21,638,431 |
  | x3 | `open`, a board's next day: the draw only | 2,943,689 |
  | x4 | `play`, a build: a0's move (a straight road east of the camp) | 6,202,718 |
  | x4 | the same move on `Challenge` (a0, #1275's run) | 5,792,000 |
  | x5 | `play`, a discard | 1,959,155 |
  | x6 | `claim`, one call to `Account` (the level read with the credit) | 1,111,230 |

  A move costs 410,718 (7.1 %) more than `Challenge`'s: the board's felt read and written, the bag's read, the map's
  constants, the trail's check, and a replay in place of the engine's `build`. The bag costs about 13.7 M once a week
  (x1 against x2), a board 18.7 M once (x2 against x3).
- **The cost of a week** (the proposal's 6): 42 cards at a move's 6.2 M is about 261 M, with six later draws of about 2.9 M and a
  board's first open of 21.6 M (35.3 M for the week's first explorer): about 300 M of L2 gas a board and week, test profile.
- The figures are measured on `Voyage`'s modules built alone with their tests (the whole crate's test build passes the build
  machine's 8 GB memory cap; the scratch build peaked at 3.4 to 6.0 GB RSS), release not measured. CI's "Test game" run of the
  first revision gave the same figures to the unit (x1 35,328,729 ... x6 1,132,373, `Challenge`'s same move 5,792,000).

## Not done

- Contracts: done (`Voyage`, above). Indexer: its routes (`services.md`, #1229 part 4); the devnet comparison is part 4c.
- The season's calendar: week 1 of each season, the holidays' weeks, the Conquest.
- The week's map shown as a picture before the first visit (its landmarks are listed), and the landmarks marked on the board (the
  strip names them and what is done).
- The distance to each landmark ("3 tiles away") and the bag left by kind; the board's deck sheet lists the week's bag.
- The profile's journal stamp for a season's landmark closed.
- The card's icon; its scene is the proposal's hero image.
- Unclaimed tiers older than last week: the view shows last week's result only.
