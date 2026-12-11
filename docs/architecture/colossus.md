# The Colossus

The weekly collective event, from the design proposal of 2026-11-10: one site for the whole server for one week, three tiles a day each,
every closed structure setting its tiles as stones of the monument, a gauge that pays every builder and a top 10 paid on top. This note
says what the client runs today, then the contracts (#1199, C7; "On chain" below). The client's event is the mock ledger's
(`VITE_DATA_SOURCE=mock`), and on `chain` Play shows no Colossus card: no client reads the contract yet (#1200, D1).

## The calendar

One Colossus every week (the owner's ask of 2026-11-10 for the weekly events, in place of the proposal's week 4 of a season): a new
site opens when one closes.

| When (UTC) | What |
|---|---|
| Monday 00:00 to Sunday 24:00 | The site is open. Each day at 00:00 brings every builder 3 tiles. A tier is claimed from the time it is reached. |
| From the next Monday | Last week's plaque is shown, its tiers and its top 10 claimed, beside the new week's site. |

The four seasons' monuments come in turn, a week each (the Citadel, the Great Road, the Colossal Wonder, the Sacred Wood), whatever
the real season.

## The rules (`packages/game-core/src/colossus.ts`)

- **The site.** A heart of 16 by 16 cells and districts of 8 by 8 around it, in rings: `2 x rings + 2` lots a side, the four middle
  ones the heart. Each board starts with 28 tiles and 36 holes for 64 cells. The size follows the builders of the last Colossus, 10
  holes each (`colossusRingsFor`, `colossusSize`: the proposal's table). The mock's site has one ring: 12 districts, 1,024 cells.
- **The wall.** A wall runs round the heart and every district: an edge facing it counts as closed (`Board.wall`, an option of the
  engine's structure state that no other game sets). A full board has no open structure, so all its tiles are stones.
- **The hand.** 3 tiles a day from the day's seed and the player's address (`colossusRation`), drawn from the 72 cards of the base
  deck. A day's tiles wait until the next day's end: 6 in hand at most. No discard: a tile left expires at no cost.
- **Placing.** A hole, a side neighbour, the same edge on every side. The heart takes tiles once the gauge reached 50%.
- **Fair play.** The enclosure rule: a tile may not close a neighbouring hole on its fourth side unless a card of the deck still fits
  it. The pair rule: it may not leave two facing holes that no pair of cards fills. Of the 81 ways to close a hole on four sides, 26
  fit no card (`colossusFitting`, tested).
- **The seal.** A hole that no card can take under these rules becomes a wall, and the structures round it can close.
- **Stones.** When a structure closes (a road, a city, a forest, a wonder with its eight neighbours), each of its tiles not yet
  counted becomes a stone, the pre-built ones included, to the builder whose tile closed it. The gauge is the stones over the site's
  cells; 100% is every hole filled.
- **Rewards.** The tiers at 25, 50, 75 and 100%: 10, 15, 20 and 30 Cobbles to every builder who laid at least one tile that week,
  whenever the tier came. The top 10 by stones set: 150, 100, 75, then 50 each, a tie to the earlier total. No XP, no chest.
- **The name.** 9 tiles in the week: the scene says the builder's name wears the season's stone (the chat does not draw it yet).

## The mock (`packages/app/src/data/mock/colossus.ts`)

The community's first 56 players are the server's builders. Each tries about seven in ten of their tiles, at a time of day of their own
(the day the tile comes, and once more the day after when it fitted nowhere), where the site hints: the legal placement that touches
the most tiles (`Colossus.suggest`). A week's site is played again from its start, the device's accounts' stored tiles among the
builders' by their times, kept in memory and moved on as the clock does; a whole week takes about 0.1 s. With that pace the heart
opens around Wednesday or Thursday and the site is complete, or nearly, by Sunday.

## Where it lives

- Rules: `packages/game-core/src/colossus.ts` (`Colossus`, `ColossusBoard`); the wall in `engine/structures.ts`.
- Source and hooks: `packages/app/src/data/colossus-source.ts`, `colossus.ts`.
- Mock: `packages/app/src/data/mock/colossus.ts` (pure), run by `MockLedger` (`colossus*` methods), given by `mockColossus`.
- Page: `/play/colossus`, a view of Play's drawer; its builders (`?view=builders`) and a board (`?lot=`, 0 the heart) are views of it.
- Scenes: `scenes/colossus-scene.tsx`; `containers/colossus-site.tsx` (the gauge, the map), `colossus-board.tsx` (a board and the
  hand), `colossus-plaque.tsx` (last week's result, the builders' list); the card in `containers/play-modes.tsx`.

## Read differently from the proposal

- Every board is drawn from the week's seed (a whole legal tiling, less its holes, the season's kind of tile favoured); the proposal
  has a hand-drawn heart and eight hand-made district templates per season.
- The structures the pre-built tiles already close are stones of nobody from Monday (about 12% of the site), so that 100% stays "every
  hole filled".
- The seal is applied at once, after the tile that makes a hole dead, by nobody's call; a sealed hole counts as a stone of nobody.
  The proposal lets anyone call it.
- A forest's stones are set when the forest closes, whatever the roads along it (the engine scores a forest only once those roads
  are closed).
- A hard hole is a hole closed on its four sides that one or two of the 72 cards fit; the state lists the five hardest, with the
  builders who hold a fitting tile today.
- A hand's draw mixes the day's seed and the address by a plain hash (one Poseidon a day); on chain, a Poseidon of both.
- Claims: this week's tiers and last week's tiers and place. A week older than the last is not kept.
- The board is drawn in the drawer as a grid of tiles seen from above (the hand's chips), not on the 3D board; the heart is shown a
  quarter at a time.

## On chain (`Colossus`, #1199)

The class of the weekly collective event (#1178's map): the site (`ColossusComponent`, new) and the calendar
(`SchedulableComponent`, kind `KIND_COLOSSUS`), with the VRF (`DrawableComponent`). The pure rules are
`contracts/src/colossus/`: the figures and the hands (`rules`), a board in memory with the placing and fair-play rules and the
dead holes (`grid`), the stones (`stones`), a board's start (`draw`), the felts (`packing`). Its ports: `Draw` local;
`PurseClaim` remote (`Account.credit_at_level`, `Colossus` a reporter of `Account`). `systems/colossus.cairo` holds only the
wiring.

**Calls**: `open(period)`, `raise(period, board)`, `place(board, card, orientation, x, y)`, `claim(periods)`. The issue's
`open_day` and `seal` are not calls (the hands need no daily draw, the seal is applied inside `place`, below).

### The engine it compiles (proposal 8): none

A board is 8 by 8 cells, the heart 16 by 16: the whole board fits in 3 felts (9 for the heart) of 31 cells of 8 bits, read once
by a transaction into memory and written once (only the felts that changed). Every rule then runs on memory:

- **No structure state.** A structure's closing is found by a walk of the board (`stones::settle_area`): from an area of the tile
  laid, the walk follows the area's moves (the engine's oriented rows, `structure::oriented`) to the area each lands on, as the
  engine's union-find joins them; a move toward a hole leaves the structure open (the walk stops there), a move toward the wall or
  a sealed hole is closed, as the client's `Board.wall` reads them. A wonder is closed when its eight neighbours are tiles or wall.
  The walk visits each node of the board at most once a transaction, so it is bounded by the board's nodes: 64 tiles of at most 8
  areas with moves (512), 2,048 for the heart. Each node keeps the walk that reached it: a walk that meets a node of an earlier
  walk is in that walk's structure, which stopped at a hole, so it is open too (`stones::Visited`).
- **Constant tables.** The oriented facts a walk and a placement read (each code's edge word, plan row and area rows) are constant
  arrays of `colossus::tables`, and a board's start reads its candidates from constant lists (`colossus::draw`), each checked
  against the engine's own readers by a unit test: the engine's `match` readers cost about 34,000 L2 gas a call in the test
  profile, an index a few hundred. A constant array is copied whole when it is first read, so a board takes its tables once.
- So the class compiles none of the engine's move code (placement, the record pages, the assessment, the forests' scan): only
  the oriented facts it reads (the edges, the area rows, the plan rows). The estimate before code, from `class-headroom.md`'s
  per-module figures: the engine's move code is about 62,000 CASM felts, and `contracts-v2.md`'s map gave `Colossus` 58,000 with
  the engine in a library; without it, about 45,000 (the components, Ownable, Upgradeable, Drawable and Schedulable, about 10,000
  as in `Masterpiece`; the oriented facts about 15,000; the site's rules about 20,000). Measured: 59,589 CASM felts (72.7 % of the
  cap, 14,139 under 73,728): the constant tables of the hot paths (below) and the helpers inlined into them cost more than
  estimated.
- **The structure state's wall option is not taken**: no structure state, so nothing in the engine changes for the Colossus, and
  the correctness audit the issue asks if the structure state gains the wall has no change to read. The engine's `Engine` class
  and `ENGINE_VERSION` are untouched.
- **No tile id**: a cell is its own key, so the heart's 256 cells need no id beyond the engine's 255.

The client's `Board` (`engine/structures.ts`) keeps a union-find with the wall; the chain's walk gives the same closings (the
parity fixture checks every move's stones), because a closed structure takes no tile: a structure that closes holds the tile
laid, or after a seal a tile beside the sealed hole, so walking those is enough, and a walk of a structure closed earlier finds
no new stone.

### The site, the week's seed and its size (proposal 1, open point 1)

- **`open(period)`**, anyone, the current week, once (`'Colossus: opened'`): one VRF word (`DrawableComponent`, salt
  `draw_salt('COLOSSUS', period, 0)`, the view `draw_salt`), the week's seed. The site's rings come from the builders of the last
  site opened (`col_last`), `rules::rings_for` (game-core's `colossusRingsFor`: the fewest rings holding 10 holes a builder, 20
  at most); the first site has one ring. **Open point 1, the default**: a counter of the week's distinct builders (the site's
  felt, +1 at a builder's first tile), read by the next week's first transaction (its open). A week with no open counts nothing;
  the next site is sized from the last one opened.
- **`raise(period, board)`**, anyone, the current week, once a board (`'Colossus: raised'`): its start drawn on chain from the
  week's seed, with no trusted writer (the issue's default): a whole tiling cell by cell, rows from the south, each cell a plan and
  a turn whose west and south edges match the cells drawn (the wall takes any), weighted by its copies in the base deck times the
  season's weight (3 plus its letters of the season's kind, a wonder week 12 for a wonder plan and 3 for the others: three times
  the client's weight, in integers), drawn from a stream of 32-bit words (`Poseidon(seed, board, n)`, four words each); then the
  holes, the last 36 (144 for the heart) of a partial Fisher-Yates shuffle (`colossus::draw`). The structures it closes are stones
  of nobody (`stones::settle_all`), counted in the gauge at once. **No tile before every board of the site is raised** (the site
  counts its raises, `Site.raised`; `'Colossus: not raised'`): the client's gauge counts every board's start from the week's
  start, so the chain's does too from the week's first tile, and a tier is reached by the same tile on both (a start alone is
  about 12 % of its cells, under the first tier). A board's cost fits one transaction: 46.4M L2 gas a
  district, 174.3M the heart in the test profile, 14.3M and 53.2M in release (cl2, cl3): the heart's raise is the Colossus's
  costliest call, once a week, by whoever comes first; a one-ring site's thirteen raises are about 225M in release, spread over
  the week's first builders (a district's start against its 36 holes, about 4 builders: a raise each is less than a tile's
  cost). A committed root (the issue's second option) would ask every `place` to
  prove the cells it reads; the owner's writing (its third) a trusted writer: neither is needed at this cost.
- game-core draws the same (`colossusChainBoard`, `colossusChainSource`); the mock keeps `drawBoard` and its own hands.

### `place` (proposal 2)

In this order, each refusal a revert (the client's reasons, in its order):

1. The week open (`'Colossus: closed'`) and its site opened (`'Colossus: not opened'`), not complete (`'Colossus: complete'`).
2. **The card in hand**: card `3 d + s` of day `d` today or yesterday (`'Colossus: not in hand'`), not used: its plan is the base
   deck's card of index `(word >> 32 s) mod 2^32 mod 72`, the word `Poseidon(seed, d, address)` (`rules::hand_plan`; game-core's
   `colossusChainHand`). No VRF and no storage but the used cards' 21 bits in the builder's felt. A day's three cards wait until the
   next day's end: 6 in hand at most; no discard.
3. **The board**: one of the site's (`'Colossus: no such board'`), the heart only from 50 % of the gauge (`'Colossus: heart not
   open'`), every board of the site raised (`'Colossus: not raised'`, above).
4. **The placement** on the board in memory (`grid::refusal`, game-core's `ColossusBoard.refusal`): a hole (`'Colossus: not a
   hole'`), a side neighbour (`'Tile: no neighbors'`), the same edge on every side (`'Tile: cannot place'`), then side by side the
   enclosure rule (`'Colossus: hole no tile fits'`) and the pair rule (`'Colossus: pair no tiles fit'`). Both rules are lookups in
   one constant table: whether some card fits a hole of four given sides, each a category or the wall (any edge), 256 bits read
   16 at a time (`grid::fits_chunk`); of the 81 keys of four categories, 26 fit no card (`test_grid_fitting_table_is_the_decks`
   derives the table from the deck's edges).
5. **The stones**: the closings of the tile laid (its areas' structures and the wonders around it), each tile not yet a stone set
   as one, the builder's (`stones::settle_laid`). The last hole of a board sets every tile left as a stone (`settle_full`).
6. **The seals** (proposal 4, below), then the counters: the board's (holes, stones), the builder's (the card, the tile, the stones
   and when that total was reached), the site's (the stones, the builders, the tiers reached), the top ten.

A cell holds its tile's code and its stone bit, so the board's felts are all the per-tile storage there is.

### The stones of a closing (proposal 3)

A closing touches every tile of the structure, by the walk above: bounded by the board's nodes. The worst case measured is the
heart as one forest: 255 tiles of `WFFFFFFFF` (a forest on every edge, one forest over the whole heart), its last hole laid by a
forest tile: 255 nodes walked, 256 stones set and nine wonders checked in one move, 157.8M L2 gas in the test profile, 49.8M in
release (cl7, a state written to the bound). The fixture's `place` that sets the most stones on a district: 21.3M (cl5), against
26.5M for a builder's first tile that closes nothing (cl4: the seal search around the tile, and the builder's entry in the top
ten, cost more than a closing). The worst case fits one
transaction, so the stones are counted by the walk: a root record would need the structure state the design leaves out.

### The seal (proposal 4): inside `place`

A hole that no card can take under the rules is sealed in the `place` that makes it so, by nobody's call, as the client does. The
client searches the holes within 3 side steps of the tile (the pair rule's reach), then, after a seal, the whole board again,
until no hole is dead (`ColossusBoard.dead`: no plan in no turn passes the placing and fair-play rules, or no tile beside it and
no hole either). The chain searches the holes within 3 steps of the tile, then within 3 steps of the holes just sealed, until none
(`grid::dead_near`), and finds the same holes: a hole's deadness reads only the cells within 3 steps of it (its sides, its
neighbour holes' sides, their pair's sides), and a board has no dead hole after a move (a start has none: each hole's drawn tile
passes both rules there), so a hole that a seal kills is within 3 steps of it. `dead` asks each open side's fair-play rules once
per category the card would show it (12 checks at most), then the fitting table, instead of the 76 plans and turns
(`test_grid_dead_is_every_refusal` compares the two). A sealed hole is a wall and a stone of nobody; the structures it closes are
the builder's (`stones::settle_sealed`). Measured: the fixture's sealing move (three holes at once, then the holes around them
searched again) 57.7M, 16.9M in release (cl6); one round of the search at the middle of a district's start 14.0M and of the
heart's 13.9M (cl9, cl10: the most holes a board has, every hole within 3 steps asked).

A seal by its own call (the proposal's) would leave a dead hole open until someone calls it, a stone no one can lay, and a gauge
that cannot reach 100 % without that call; inside `place`, the builder whose tile kills the hole pays the search, at most one
board's (its passes bounded by the holes it seals). So the client's reading is kept.

### The top ten (proposal 5)

Kept sorted in storage, ten places (`col_top_players`, `col_top_scores`: the builder, then their stones and when they reached
them), updated by a builder's first tile, with no stone too, and by each `place` that sets stones: the client's ranking holds
every builder who laid a tile, the one with no stone at their first tile's time (`test_colossus_top_ten_without_stones`: alone in
a week, a tile that closes nothing takes the first place and its 150 Cobbles). A builder not in the top ten (a bit of their felt)
reads the last place only and leaves if they do not beat it; one who enters or is in it moves up place by place (ten at most),
the builder pushed out losing their bit. The order is the client's: more stones, then the earlier total, then the lower address
(the chain compares addresses as numbers; `colossusChainSource.tie`, the client's mock compares their strings).

### Claims (proposal 6)

`claim(periods)`: for each week given, the tiers reached and not claimed, if the caller laid a tile that week (10, 15, 20, 30
Cobbles; claimable from the moment the tier is reached); and once the week is over, the top ten's (150, 100, 75, then 50), once.
Several weeks and tiers in one call, one call to `Account` (`credit_at_level(player, cobbles, 0)`); nothing to claim reverts
(`'Colossus: nothing to claim'`). Each week's claim is an event (`ColossusClaimed`: the tiers, the place, the Cobbles). No week
expires (the client keeps the last week's only).

### Concurrency (proposal 7)

Two builders aim at the same hole in the same block: the second `place` reads the cell taken and reverts at its first board check,
`'Colossus: not a hole'` (`test_colossus_same_hole_twice`): its cost is a failed transaction's, the hand, the board's felts and
one cell read. Its card is not used. The same holds for two `open` or two `raise` (`'Colossus: opened'`, `'Colossus: raised'`).
The client's handling, for #1200 (D1), which wires it (no client reads the contract yet): on a refused `place` it reads the board
again and shows the tile back in hand; while the site reads boards not raised, it puts their `raise` (and, on Monday, the
provider's `request_random` and `open`) before `place` in the multicall, as many as one transaction holds (each `place`
refused with `'Colossus: not raised'` until the last), and on `'Colossus: raised'` or `'Colossus: opened'` sends the rest again
without it.

### Calls (the plan's row: place 0, claim 1)

`open` calls the VRF provider only; `raise` and `place` call nothing; `claim` calls `Account` once. `tests::colossus` raises and
places with no `Account` set, and its claim then reverts on the missing `Account` (`'Colossus: account not set'`).

### Parity

`contracts/fixtures/colossus.json`, written by `packages/game-core/scripts/colossus-fixture.ts`, read by `paved::tests::colossus`
and `__tests__/colossus-parity.test.ts`: week 2980 (a winter) from a given word, its 13 boards raised (every cell, its stone bit),
and board 1 of the three next weeks (the road, the wonder and the forest kinds); then 671 attempts by 30 builders over the
seven days, each a tile laid (its stones, the gauge after it, the holes it sealed) or refused with the client's reason (every
refusal of the placing and fair-play rules, a card not in hand, the heart not open, a hole taken); the 13 boards and the site at
the end (971 stones of 1,024, the heart opened, three tiers), the top ten, and each builder's claim after the week. The site is
game-core's `Colossus` given the chain's draws (`colossusChainSource`); its rules are unchanged. The week does not fit one
test's steps (the whole week is about 13 billion L2 gas in the test profile; "Measures"), so the file holds a checkpoint before
every 16th attempt (the site, the 13 boards' cells, the builders, the top ten, as the contract stores them):
`test_colossus_parity_week_00` to `_41` each write one in storage, replay the attempts to the next and compare the storage then
with the next checkpoint slot by slot (the site, every board's cells and counters, every builder, the top ten: no part's error is
hidden by the next part's start), the last then the end, the top ten and the claims. No difference with game-core was found in
the rules; the differences of reading are below.

### Read differently from the client

- **The boards' starts and the hands** are the chain's draws (above); the mock keeps its own.
- **The starts are raised by calls**, all before the week's first tile (above): the gauge then reads as the client's, which has
  every board from Monday.
- **The top ten**: a tie at equal stones and equal time goes to the lower address as a number (the mock: as a string).
- **Claims** have no expiry (the client keeps the last week's).

### Measures

Test profile (the ceilings') and release, L2 gas, snforge 0.64.0 and scarb 2.20.1, 2026-12-07, each figure the delta of
`get_available_gas` around one call (`contracts/tests/gas.cairo`, cl1 to cl10). They were measured on the Colossus's modules
built alone with their tests: the whole crate's test build does not fit the build machine's 8 GB memory scope (as for the
Masterpiece); the class and the measured code are the same.

| Test | The call | Test profile | Release |
|---|---|---|---|
| cl1 | `open`: the VRF word, the size | 1,241,073 | 822,401 |
| cl2 | `raise` of a district (64 cells drawn, 36 holes, its closed structures walked) | 46,447,876 | 14,314,539 |
| cl3 | `raise` of the heart (256 cells, 144 holes) | 174,250,282 | 53,161,570 |
| cl4 | `place`: the fixture's first tile, closing and sealing nothing (its builder enters the top ten) | 26,464,869 | 9,279,609 |
| cl5 | `place`: the fixture's tile setting the most stones on a district | 21,291,770 | 6,743,563 |
| cl6 | `place`: the fixture's tile that seals three holes | 57,741,576 | 16,893,693 |
| cl7 | `place`: the worst closing, the heart's one forest (256 stones) | 157,813,854 | 49,841,571 |
| cl8 | `claim`: four tiers, one call to `Account` | 1,259,058 | 717,458 |
| cl9 | one round of the seal search, a district's start | 13,970,364 | 3,479,764 |
| cl10 | one round of the seal search, the heart's start | 13,946,667 | 1,989,317 |

**Size** (`scarb --release build`, counted as `scripts/class-sizes.sh` counts): `Colossus` 59,589 CASM felts, 27,387 Sierra
felts, 1,871,029 bytes. **Peak RSS** (`/usr/bin/time -v`, the largest process): the test build and run 4,409,792 kB (4,080,064
kB on the last run), the release test build 5,587,628 kB, the release build 4,861,060 kB.

**The tests' steps.** A snforge test has a bound of steps (tests that raised the 13 boards and replayed a district, about 1.5
billion L2 gas, ran out; 1.3 billion passed), and reading the fixture costs a large share of a test: the week runs in 42 parts of
at most 16 attempts (the largest 1.08 billion, its end compared with the next checkpoint), the starts in two tests, a
checkpoint's cells six a word.

## Not done

- Contracts: done (`Colossus`, above). Indexer: its routes (`services.md`, #1229 part 6); the devnet comparison is a later part.
- The season's calendar: week 4 of each season, the holidays' weeks, the Conquest.
- The name in the season's stone and the plaque's gilded names in the chat and on the profile; the Colossus's mark beside a name.
- The archive: a past week's board and its replay; the plaque drawn at the heart of the monument.
- The rules shown as their own screen at the first opening (they are a section of the site's view).
- Two builders taking the same hole at the same moment: on the device there is one writer (on chain: "Concurrency" above).
- A site sized from the last week's builders: the mock's is always one ring (the contract sizes it: "On chain").
- The card's icon; its scene is the proposal's hero image.
