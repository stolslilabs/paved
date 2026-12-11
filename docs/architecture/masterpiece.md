# The Masterpiece

The weekly individual building event, from the design proposal of 2026-11-09: one board, one week, one structure. This note says what
the client runs today, then the contracts (#1198, C6; "On chain" below). The client's event is the mock ledger's
(`VITE_DATA_SOURCE=mock`), and on `chain` Play shows no Masterpiece card: no client reads the contract yet (#1200, D1).

## The calendar

One Masterpiece every week (the owner's ask of 2026-11-10 for the weekly events, in place of the proposal's weeks 3 and 7 of a
season): a new one starts when one ends.

| When (UTC) | What |
|---|---|
| Monday 00:00 | The week's board opens: the first twelve tiles wait. Last week's result is shown, its Cobbles claimed. |
| Every day 00:00 | Twelve new tiles: the same cards for every builder, each board in its own order. A missed day's tiles wait, in day order. |
| Sunday 24:00 | The board freezes; the tiles not played are lost, with no penalty. The next week's board opens. |

The four seasons' kinds come in turn, a week each: the city (winter), the road (spring), the crowned wonder (summer), the forest
(autumn). The proposal's kind is the calendar season's; the client's turn lets every kind be played within a month.

## The rules (`packages/game-core/src/masterpiece.ts`)

- A board is a Training board with no deck of its own: the week's 84 tiles, one in hand at a time, laid by the engine's rules or
  discarded. A day's twelve cards are drawn from the base deck (its 72 less the starter's) by the day's seed, and are public once
  the day opens; a board draws each day's twelve in an order from its own seed.
- The masterpiece is the closed structure of the week's kind that scores the most (the larger at equal points). Its points are the
  engine's own for that structure. A later closing that scores more replaces it; every other structure counts for nothing.
- The crowned wonder: a completed wonder and the closed road, city or forest that scores the most among those with an area on one
  of the wonder's nine tiles, their points added; its size is the wonder's nine tiles plus that structure's size.
  An open wonder's "if closed now" is read the same way: nine tiles and the best structure already closed on its tiles laid so far.
- The score is the masterpiece's points less 50 a discard, never under zero. A discard never brings another card.
- The ranking counts a masterpiece of 8 or more (the engine's size). Order: the score, then the size, then the earlier closing.
- Tiers, by place among the week's counted masterpieces (each share rounded up, the kinder side): top 1 % 300 Cobbles, top 5 % 150,
  top 20 % 60, top 50 % 20, a counted masterpiece below 5. No XP, no chest. Claimed from the next Monday.

## What was read into the proposal

- "Size" is the engine's size of a structure (the figure its points are computed from), for the floor of 8, the ties and the pages.
- "The largest closed structure touching" a wonder is read as the best-scoring closed structure lying on one of its nine tiles.
- The claim asks no level (the proposal names none).
- The first visit's rules are the week's view before the board is opened, not a screen of their own.

## Where it lives

- Rules: `packages/game-core/src/masterpiece.ts` (`Masterpiece`, a village's game on the engine with no territory).
- Source and hooks: `packages/app/src/data/masterpiece-source.ts`, `masterpiece.ts`; the board on the page, `masterpiece-game.ts`
  (each move applied at once and sent in order, as a Puzzle game's; midnight opens the next tiles on an open board by itself).
  The week's reads are read again at each UTC midnight on a page kept open (a new day's tiles, Monday's new week); the gold
  button goes straight to the board only when the state read is this week's.
- Mock: `packages/app/src/data/mock/masterpiece.ts` (pure), run by `MockLedger` (`masterpiece*` methods), given by `mockMasterpiece`.
  The other builders are drawn: 360 to 600 a week, four in five with a counted masterpiece closed at a time of the week (a modest
  one first, a larger one later), so the ranking and its bars move while the week runs.
- Pages: `/play/masterpiece` (a view of Play's drawer; `?view=ranking`), `/masterpiece` (the board).
- Scenes: `scenes/masterpiece-scene.tsx`, `containers/masterpiece-strip.tsx` (the board's strip), the card in
  `containers/play-modes.tsx`.

## On chain (`Masterpiece`, #1198)

The class of the weekly building event (#1178's map). Its components are `Voyage`'s (#1197): the board
(`MasterpieceComponent`, new), the days' cards (`RationComponent`), the calendar (`SchedulableComponent`, kind
`KIND_MASTERPIECE`), the VRF (`DrawableComponent`) and the `Engine` class (`EngineHostComponent`). The pure rules are
`contracts/src/masterpiece/` (the kind, the piece's order, the score, the buckets and the tiers; the histogram's felts; the
board's felt). Its ports: `Replay` and `Draw` local; `PurseClaim` remote (`Account.credit_at_level`, `Masterpiece` a reporter
of `Account`).

**Its own class (proposal 5).** `Voyage` with both events measured 77,957 CASM felts (95.2 % of the cap, above the 73,728
line). The Masterpiece takes a class of its own on the same components: `systems/masterpiece.cairo` is the only new system
file; `Voyage` stays the Expedition's (51,738).

### The board

- **An engine game** keyed by `(player, period)`, the usual starter written at the first open by one replay of no move
  (`engine::replay`, the game kept). A laid tile is one replayed move on that game (the engine checks the cell, its
  neighbours and the edges, places, assesses and keeps the game). A discard calls nothing: the board counts it, the engine's
  game never sees it (its score is not the Masterpiece's). The engine is unchanged (`ENGINE_VERSION` stays 2).
- **One felt** (`masterpiece::packing::Board`, read once and written once by an open and by a move): the game, the days
  opened, the week's 84 cards gone (played or in hand), the card in hand, the order's seed, the moves and the discards, the
  masterpiece (points, size), the bucket, the claim, and the engine's score and count of forests after the last move.
- **No board bound**: the board is a village's game with no territory, as game-core's.

### The days' cards and the order

- **`open(period)`**, the current week only, once a day (`'Masterpiece: day opened'`): one VRF word (`DrawableComponent`,
  salt `draw_salt('MASTERPIECE', Poseidon(period, player), day)`, the view `draw_salt`). A move needs today opened
  (`'Masterpiece: open first'`), as the Expedition's.
- **A day's cards**: the twelve every builder plays that day, drawn once by the first open that needs them, whoever's
  (`RationComponent::day_bag_of`, seed `Poseidon(4, period, day, word)`): `ration::rules::bag` with no needs, twelve cards of
  the simple deck less the starter, kept by the engine's selection sampling, in plan code order (event `DayBagDrawn`, the view
  `cards`). An open on day 3 of a board last opened on day 0 draws days 1 to 3 if no board did.
- **The board's order**: its seed is the low 32 bits of its last open's word. The card in hand is drawn when the hand
  empties: the first day opened with a card left, and of its cards one not gone, by the engine's `draw_from_bitmap` on
  `Poseidon(seed, day)` (`masterpiece::rules::next_card`). A missed day's tiles wait, in day order; a card in hand stays in
  hand across an open. One card in hand at a time, as game-core's.
- game-core computes the same (`masterpieceChainCards`, `masterpieceChainSeed`, `masterpieceChainPick`; the bag of
  `rationChainBag`, which `expeditionChainBag` now calls). The mock keeps its own cards and order (`masterpieceCards`,
  `masterpieceOrder`, unchanged), so the boards it saved replay as they were.

### The best structure, kept as the game goes (proposal 1)

A move closes only structures that hold the tile it laid (and a wonder whose ring it fills). So after a laid tile:

1. **Did the move close anything that scored?** The engine's score went up (a road, a city or a wonder always scores), or,
   on a forest or a summer week, its count of forests did (a forest scores once, even with 0 points: `Game::forests`, one
   read of the game's state slot, `StoreImpl::forests_of`). Otherwise the move reads nothing more: that is most moves.
2. **The closings of the week's kind**: the closed roots of the laid tile's areas of that category
   (`structure::state`), each once. **The size** is the root record's (`record::size_of`): what the engine's `Scored`
   gives. **The points** of a road or a city are the engine's formula on that size (`assessment::structure_points`, the
   function `score_generic` calls). A forest's points need the closed roads and cities along it, which the engine counts
   in its walk and keeps nowhere: the component runs the engine's own scan of that forest (`structure::forest::scan`, what
   `assess_forest` ran on this move); an open road along it means the engine did not score it, and it is no closing.
3. **The board's best** is replaced if a closing has more points, or as many and more size (`rules::better`); at equal
   points and size the earlier stays, as game-core's.

Keeping the forest's count in the engine (a field of `Replayed`, or a slot the engine writes) would save the scan: it changes
the `Engine` class and its version for every host, so it is not taken here.

### The crowned wonder (proposal 2)

A summer board keeps its wonders (`mp_wonders`: the cell and whether its ring is full, written when a wonder tile is laid),
and the points of every forest the engine scored (`mp_forests`, by root, written on the move that closes it, so a wonder
laid later can count it). On a move that scored (step 1 above):

- **A wonder completed** by the move (the laid tile, or a wonder next to it whose structure's record is now closed: the
  engine's own ring) is crowned from its nine tiles (`crowned`): each tile's road, city and forest areas, their roots once,
  the closed ones (a forest only if in `mp_forests`) by `better`. The piece: 900 and the crown's points, 9 and its size.
- **A closing of the move** can lift the board's best to 900 and its points, 9 and its size, and to nothing else: a
  wonder's crown only grows, and the best is already the best crowned wonder. So a closing is checked only if that would
  beat the best, against the complete wonders within its reach (its size, in side steps from the laid tile: its tiles are at
  most its nodes), until one holds it on its nine tiles (`holds`: each tile's areas of that category, their roots).

**Worst case.** A move that scores nothing reads two slots more than a city week's (the forests' count, the wonders'
count) and writes a wonder's entry if it lays one. A move that scored reads every stored wonder's entry (at most 42 a week:
the deck holds 6 wonder tiles and a day draws 12 cards without repeat), crowns each wonder it completes (at most 9: the laid
tile and the 8 around it), and checks each of its closings that would lift the best (at most 8: the most road, city and
forest areas of a plan) against the complete wonders within its reach (at most 42) until one holds it. The crowns and the
checks (`masterpiece::crowns`: `crown_of`, `holds`) read nine tiles, the areas of each, and one `Structures::find` an area.

**The bounds, proved by measure** (`masterpiece::crowns`, tests `test_bound_*`, each a ceiling of the figure + 5 %; test
profile, L2 gas). The code measured is the component's own: `crowns::crown` (the nine tiles, then each forest's registry entry
read at the `Map`'s address, `test_forest_address_is_the_maps`, and compared) and `crowns::holds`. The state is written to
bounds no board reaches: the nine tiles are the plan with the most areas of the categories read (the centre the wonder plan
with the most), every area is at the end of a chain of 9 parents to a root of its own, each node on a page slot of its own,
and every forest is in the registry. Union by size keeps a chain to log2 of its structure's nodes, 9 for 1,023, more than a
week's 85 tiles hold; a root of its own for every area is more than the board's nodes allow (a chain of 9 needs 512 nodes);
a closed city of 100 nodes, as the roots are, is near the most the engine's `u32` points hold.

| Bound | Cold | On the move's cache |
|---|---:|---:|
| A crown (`crown`: 9 tiles, their areas, and the 33 forests' registry reads and comparisons) | 151,652,599 | 29,994,195 |
| A check of a road (the dearest; a forest 69,734,936, a city 35,299,559) | 69,806,565 | 8,882,181 |
| The cache's misses a move can have: 255 record slots (85 tiles, 3 slots each), each through `Structures::find` (the slot read, its four records unpacked into the cache, the slot marked loaded) | 59,887,765 | |

A move shares one cache (`Structures`) between its closings, its crowns and its checks: a record slot misses once a move, and
each miss costs at most what the third row measures (0.235 M); the "cache" column is the rest of a crown's or a check's work,
the registry's reads included (they are not cached). A cold crown is its cached cost and its misses (151.7 M less 30.0 M:
121.7 M of misses, each under the 0.235 M bound). So **the crowns and the checks add at most 59.9 M (every miss of the
move) + 30.0 M a crown (9 at most) + 8.9 M a check (8 x 42 at most) to a move**. The last term is the large one: about 3.0 G
for a move that closes 8 structures at once, each lifting the best and each in reach of 42 complete wonders on none of whose
tiles it lies. Such a move costs only the board of the player who builds it toward it; if it exceeds a transaction's limit it
reverts, and the card can be laid elsewhere or discarded. A cap on the checks of a move (an exact rule then lost) is the
owner's to ask.

**The constructs** (`contracts/tests/gas.cairo`, mp14 and mp15, on real moves): a 7 x 6 block of the 42 wonder tiles, its
inner cell laid last, one move completing 9 wonders at once (mp14, 56,986,778; 22,595,690 with the crowns read as none); a
road of 9 nodes closed beside it, on none of its tiles, checked against the 17 complete wonders in its reach (mp15,
69,763,612; 14,378,445 with no wonder checked). The block's tiles hold forests only, so these are far under the bounds. The
fixture's summer week, played by the bot, peaks at 24,150,330 (mp12) against 15,713,076 with the best's reading switched off,
the week +106.4 M (+15.2 %).

### The ranking (proposal 3)

- **The histogram**: the counted boards of a week (a masterpiece of 8 or more) by bucket of their score, 96 buckets (open
  point 1, the default): bucket 0 under 400, then each bound 5 % above the one before (`bound / 20` more, rounded down; the
  95 bounds written out in `rules::BOUNDS`, from 400 to 38,477, the last bucket open). 96 counters of 20 bits (a million
  boards a bucket, `'Masterpiece: bucket full'` past it), 12 a felt, 8 felts a week (`histograms`, view `histogram`).
- **A board's bucket moves** when its masterpiece or its discards move its score across a bound, or its masterpiece
  crosses the floor of 8 (both ways: a smaller structure with more points replaces a counted one, as game-core's): one
  counter less and one more, in one or two felts. Any other move writes no counter.
- **At the claim** the place is 1 plus the counted boards of the buckets above the board's; the tier's last places are the
  shares of every counted board, rounded up (game-core's `masterpieceTierPlaces`). game-core takes the same rule:
  `masterpieceBucketOf`, `masterpieceBucketBound`, `masterpieceHistogramPlace`, `masterpieceHistogramTier`.
- **What the bucket's width costs.** game-core's ranking orders by the score, then the size, then the earlier closing; the
  histogram orders by bucket only, and the boards of one bucket (scores within 5 % of each other) share its best place. No
  board is placed lower than its exact place: the rule is the kinder side, as the tiers' shares are rounded up. A bucket
  across a tier's last place pays all its boards that tier: with 1,001 counted boards, one above and 1,000 in the next
  bucket, the exact ranking pays the top 1 % to 11 boards and the histogram to 1,001. The strict side (the worst place of the
  bucket) would pay less than the share instead. **Ranking rule confirmed by the owner on 2026-12-07: a bucket's boards
  share the bucket's best place.** The client shows a place as "top x %" of the bucket's best place.

### The claim (proposal 4)

`claim(period)` once the period is over (`'Masterpiece: week not over'`: a period before the current one; open point 2, the
default: the boards freeze at the period's end, since a move is always on the current week's board, and claims open after
it), for a counted board
(`'Masterpiece: not counted'`), once (`'Masterpiece: already claimed'`): its tier by place, top 1 % 300 Cobbles, top 5 %
150, top 20 % 60, top 50 % 20, counted 5; one call, `Account.credit_at_level(player, cobbles, 0)` (no level asked, as the
client's). The claim does not read the claimed week's schedule: the periods' indexes run on across the calendar's changes (a
new schedule starts at a boundary of the one before), and the calendar keeps only the schedule in force and the next, so a
week of an older schedule is over when it is before the current period (`test_claim_after_the_calendar_changed_twice`).

### Calls (the plan's row "a move of the Expedition or the Masterpiece; a claim": 0; 1)

An open calls nothing but the VRF (and the `Engine` class by library call when it makes a board), a laid tile only the
`Engine` class, a discard nothing, a claim `Account` once. `tests::masterpiece` opens and plays with no `Account` set, and
its claim then reverts on the missing `Account` (`'Masterpiece: account not set'`).

### Parity

`contracts/fixtures/masterpiece.json`, written by `packages/game-core/scripts/masterpiece-fixture.ts`, read by
`paved::tests::masterpiece` and `__tests__/masterpiece-parity.test.ts`: a week of each kind (2976 a city, 2977 a road, 2978 a
crowned wonder, 2979 a forest) played from given words by a greedy bot, days 2 and 5 never opened (their tiles wait), Monday's
last four tiles kept for Tuesday, a discard on Tuesday and on Saturday; after every open the card in hand, after every move
the plan played, the masterpiece (points, size), the score and the bucket; then the claim. Every week ends counted (the
summer one on a wonder crowned twice), and a discard moves a bucket. Also: the buckets round their bounds, places by
histograms (the 1,001 boards above among them) and the tiers round every share. No difference with game-core was
found.

### Measures

- **Size** (release CASM, counted as `scripts/class-sizes.sh` counts, 2026-12-05): `Masterpiece` 62,898 (76.8 % of the cap,
  10,830 under the 73,728 line); `Voyage` 51,738 (the event `DayBagDrawn` of the shared `RationComponent`); `Engine` 65,973,
  unchanged. Both events in `Voyage` measured 77,957.
- **Gas** (`contracts/tests/gas.cairo`, mp1 to mp13, test profile, L2 gas; each ceiling the figure + 5 %):

  | Test | Entry point | L2 gas |
  |---|---|---:|
  | mp1 | `open`, the week's first: a board made, Monday's cards drawn | 11,661,182 |
  | mp2 | `open`, a new board on a day whose cards are drawn | 3,052,419 |
  | mp3 | `open`, a board's next day | 1,334,359 |
  | mp4 | `play`, a move closing nothing (a0's: a straight road east of the starter) | 5,325,685 |
  | | the same move on `Challenge` (a0, #1275's run); on `Voyage` (x4) | 5,792,000; 6,202,718 |
  | mp5 | `play`, closing the starter's city: the best read and improved, not counted | 6,137,961 |
  | mp6 | mp5's move beating a counted best: its counter leaves the histogram (one felt) | 6,360,414 |
  | mp7 | `play`, a discard on a counted board, its bucket kept (asserted: no histogram felt touched) | 1,459,462 |
  | mp8 | `play`, a discard that moves the bucket to the felt below (two counters, two felts) | 2,178,748 |
  | mp9 | `claim`: the 8 felts read, one call to `Account` | 4,988,079 |
  | mp10 to mp13 | `play`, the costliest move of the fixture's city, road, summer and forest weeks | 11,525,504; 12,768,324; 24,150,330; 24,265,578 |
  | mp14, mp15 | `play`, the crowned wonder's constructs on real moves (above; the bounds are `test_bound_*`) | 56,986,778; 69,763,612 |

  **The histogram's cost**: 222,453 on mp6 (one felt; mp5, not counted, touches none) and 719,286 on mp8 (two felts; mp7,
  whose bucket stays, touches none), on the moves whose bucket moves; nothing on the others (the bucket is computed in memory, a binary search of the bounds).
- **What reading the best costs**, by kind: the fixture's weeks replayed (an open a day, 84 moves), against the same weeks
  with the best's reading switched off (a variant measured, not merged): city 679.2 M against 654.1 M (+3.8 %), road 688.9 M
  against 665.5 M (+3.5 %), forest 736.8 M against 694.9 M (+6.0 %: the scans), summer 807.8 M against 701.4 M (+15.2 %:
  the scans and the crowns).
- **The cost of a week**: 680 to 810 M of L2 gas a board (84 moves and five opens), test profile; the Expedition's is
  about 300 M for 42 cards.
- The figures are measured on the contracts built with only this feature's and `Voyage`'s tests and this section of the
  gas file, as #1197 measured `Voyage` (the whole crate's test build does not fit the build machine's 8 GB memory rule); the
  runs peaked at 6.8 to 7.8 GB RSS, the release build of `contracts/` at 6.7 GB. The variant without the best's reading was
  measured with the component in `Voyage`, before the split (the split moved the figures by about 1,000).

### Read differently from the client

- **The cards and the order** are the chain's draws (above); the mock keeps its own.
- **A discard** never reaches the engine's game: the chain's game shows no discard and no discard penalty, the client's
  `EngineGame` counts them. The Masterpiece's score is the same on both.
- **The ranking** is the histogram's place, not the exact one (above).

## Not done

- Contracts: done (`Masterpiece`, below). Indexer: its routes (`services.md`, #1229 part 5; the Hall of past weeks reads them);
  the devnet comparison is a later part. The client: the mock ranks every builder
  exactly; the chain's rule (the histogram's place, "The ranking" below) is game-core's (`masterpieceHistogramPlace`), not yet
  the mock's or the ranking page's.
- Seasons: weeks 3 and 7, the season's record of its two weeks, holidays and the Conquest move nothing.
- The Hall: the mock keeps each kind's best of the last eight weeks; nothing is engraved, no board replays move by move, no laurel
  on a profile.
- The week's tiles as a page of cards by day (the proposal's fourth screen): the week's view counts each day's tiles played, and the
  board's deck sheet lists the cards of the days opened.
- The spread's histogram on the ranking, and the builders' profiles from a line of it.
- The card's icon: the card shows the day; its scene is the proposal's hero image.
- A calibration of the figures (the floor of 8, the discard's cost, the tiers and their Cobbles): they are the proposal's.
