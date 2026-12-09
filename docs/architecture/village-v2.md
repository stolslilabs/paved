# The village v2: the inventory, the Town Hall and the layout slots (B2), the layouts (B5)

Issues #1186 (B2) and #1189 (B5) of the Contracts v2 plan (#1178). Sections 1 to 5 are B2's, in `Account`: the inventory, the
Town Hall and the layout slots bought. Sections 6 to 12 are B5's, in `Village`: the layouts saved round the Town Hall, scored
and activated; the v1 village (parcels, forced placement, demolition, `village-territory.md`) is gone. The rules are
game-core's: `rules/free-village.ts` (the inventory, the layouts), `rules/town-hall.ts`, `rules/layout-slots.ts` and
`rules/starters.ts`.

## Summary

- **Two components in `Account`**: `StockComponent` (the inventory) and `HallComponent` (the founding, the Town Hall, the
  layout slots bought). Their ports: `Stock` (local only: its callers, the founding, the chests (#1187) and the shop (#1188),
  live in `Account`) and `Estate` (one view for `Village`). No entry point calls another contract: the tests deploy `Account`
  alone, with no wiring, and every one passes.
- **The inventory**: one counter of 12 bits per plan (4,095 copies at most; an add above it is cut, open point 2), 20 a felt
  (a page: two `u128` halves of 10 counters), the number of pages from the tables' `PLAN_COUNT`
  (`PAGES = ceil(PLAN_COUNT / 20)`): 19 plans today take one page, 32 plans two, 64 plans four. An add, the founding's
  credit and the comparison of `has_all` are word operations on each half (one pass for every plan of the half, no loop over
  the plans), all in `u128` (gas rule 5 of #1178: no `u256` outside the ERC20 interfaces). Nothing removes a tile.
- **The Town Hall and the slots bought sit in the purse's felt** (`Purse.estate`, one byte at bits `[128, 136)`), decided by
  measure (section 3): an upgrade and a slot's purchase read and write one slot (its cobbles, its XP for the player's level,
  the Town Hall), 136k L2 gas less each in release than with the Town Hall in the inventory's page; every other access to the
  purse pays 1.9k to 2.8k more in release.
- **Parity**: `contracts/fixtures/estate.json` (generated from game-core) holds the Town Hall's tables, the layout slots' prices,
  both refusals case by case (100 and 64 cases), the 64 starter layouts' plans and the layout eight addresses pick. Both sides
  read it: `paved::tests::estate` and game-core's `__tests__/estate-parity.test.ts`. No difference found.

## 1. Storage

| Where | Key | Layout | Written by |
|---|---|---|---|
| `PurseComponent.accounts` (the purse) | `player_id` | `cobbles` [0, 64) · `xp` [64, 96) · `estate` [128, 136) | `PurseComponent`, `LevelComponent`, `PackComponent`, `HallComponent` |
| `StockComponent.stock` (the inventory) | `(player_id, page)` | plan `p` is the field `f = (p - 1) % 20` of the page `(p - 1) / 20`, 12 bits at bit `12 x (f % 10) + 128 x (f / 10)`: fields 0 to 9 in the low half, 10 to 19 in the high half; bits [120, 128) and [248, 251) free | `StockComponent` |

`estate`, one byte: the Town Hall's level in its low 4 bits (0: no village founded, 1 to 10), the bitmap of the layout slots
bought above them (bit 1 slot 1, bit 2 slot 2; slot 0 is always open). The purse's packing stores it as a raw byte, in the
felt's high half, which `halves` splits anyway: its fields are read (`estate::rules::hall_level`, `hall_bought`) only where the
Town Hall is used. A purse written before #1186 reads `estate` 0: no village founded.

**The SWAR of a page** (`estate::inventory`). A page is split into its two `u128` halves by the shared `helpers::packing::halves`
and joined by `word`, as every packed slot; each half is worked alone. The even fields (0, 2, ...) and the odd ones of a half are
taken apart, so each field has the 12 free bits of its neighbour above it; the lowest of them is its guard (the guard of a
half's last field is its bit 120, still in the `u128`):

- `add(page, added)`: the sums of the even and of the odd fields; a field that passes 4,095 carries into its guard, and the
  guard, brought down 12 bits and multiplied by `0xfff`, fills that field. Every counter is cut alone; none spills on its
  neighbour.
- `has_all(held, asked)`: `(held_even | guards) - asked_even`, and the same for the odd fields; a field of `held` below its
  `asked` borrows its guard. Every guard intact is "every plan held". One comparison pass over a packed argument, as the
  issue asks.
- `add(plan, n)`, by plan: `n` (cut at 4,095) times the field's unit in its half (`2^(12 x (field % 10))`, a constant table),
  then the same `add`.

## 2. The entry points (`IAccountEstate`, `IEstate`)

- **`found()`**: once per account (`'Estate: founded'`). The Town Hall at level 1; the starter layout is
  `Poseidon('STARTER', address) % 64`, as `rules/starters.ts` (open point 1: from the address, no VRF call), and its 8 plans
  (a constant table, a byte each) are added to the inventory: one read and one write of the purse, one of the page. Emits
  `Founded { player_id, starter }`. The layout itself (cells, orientations) is `Village`'s (#1189, B5); `Village.found` calls
  nothing here, the client sends both calls in one multicall.
- **`upgrade_town_hall(confirmed_price)`**: `'Estate: not founded'`, then `townHallRefusal`'s refusals in its order
  (`'Estate: max level'`, `'Estate: level too low'` against the level of the purse's XP, `'Estate: price changed'`,
  `'Setup: not enough cobbles'`), then the Cobbles spent and the level raised in one write of the purse. Emits `CobblesSpent`
  (reason `'TOWN_HALL'`, spender `Account`) and `TownHallUpgraded { player_id, level, slots }`.
- **`buy_layout_slot(slot, confirmed_price)`**: `'Estate: not founded'`, then `buySlotRefusal`'s in its order
  (`'Estate: not a slot'`, `'Estate: slot open'` for slot 0 or a slot bought, `'Estate: price changed'`,
  `'Setup: not enough cobbles'`), then one write. Slots 1 and 2 in any order, as game-core (the issue's "slots in order" is
  read as the slots' indexes, 0 to 2: game-core's `buySlotRefusal` takes any order, and the parity holds). Emits `CobblesSpent`
  (reason `'LAYOUT_SLOT'`, as the client's mock) and `LayoutSlotBought { player_id, slot }`.
- **`estate(player_id) -> Estate`** (`IEstate`, the `Estate` port's remote side, a view): `{ level, slots, bought, inventory }`,
  `slots` the Town Hall's count (`9 + 2 x (level - 1)`, the Town Hall counted as one; 0 before the founding), `bought` the
  bitmap of the slots open (slot 0 included once founded), `inventory` the pages. One call for everything `Village` checks.
- **Spending inside `Account`.** The purse's `debit` (`Ledger` port) spends from the purse its caller read, in memory, and
  emits the purse's own `CobblesSpent`; the caller writes the slot once with the rest of its change (gas rule 1). `Purse.spend`
  would have written the slot a second time.
- **The prices and the player levels** are constants (`estate::rules`, a `match`), never storage.

**Not founded.** game-core has no account without a village; the client's mock refuses an upgrade or a slot's purchase with
`no-village` before the rules' refusals. The contract does the same with `'Estate: not founded'`.

## 3. Which felt holds the Town Hall: measured

The issue's proposal 2 leaves the choice to the measure: the purse's felt, or the inventory page's free bits. Both
were built (the page's variant as a prototype, not merged: the byte above the counters of page 0, the purse as on `main`) and
measured on the same scenarios (`contracts/tests/gas.cairo`, z46 to z49; snforge 0.64.0, 2026-12-02; L2 gas of the call):

| Entry point | Purse (chosen), test / release | Inventory page, test / release | Page against purse, release |
|---|---:|---:|---:|
| z46 `found` | 1,070,367 / 512,527 | 973,431 / 425,231 | -87,296 |
| z47 `upgrade_town_hall` | 482,856 / 268,726 | 697,346 / 405,116 | +136,390 |
| z48 `buy_layout_slot` | 446,952 / 262,672 | 663,042 / 398,962 | +136,290 |
| z49 `estate` | 266,569 / 176,829 | 227,123 / 148,113 | -28,716 |

The purse's variant costs every other read and write of the purse one byte's conversion (against `main` at `d954efede`):

| Scenario | `main`, test / release | B2, test / release |
|---|---:|---:|
| z22 a grant (one read, one write) | 467,658 / 280,748 | 471,828 / 283,548 (+0.9 % / +1.0 %) |
| z23 `player_level` (one read) | 234,056 / 137,596 | 236,726 / 139,446 (+1.1 % / +1.3 %) |
| z11 a skin bought | 853,622 / 571,852 | 857,192 / 574,652 |
| z1 a quest's claim | 1,044,029 / 607,279 | 1,047,199 / 610,079 |

Both variants of this table were measured with the first version of the page's arithmetic, in `u256`; the review asked for
`u128` (gas rule 5), which made `found` cheaper by 13,330 in the test profile and 25,350 in release (section 4) and left the
other three unchanged to the unit. The page's variant would gain about as much on `found`; nothing else in the comparison
moves.

Every other scenario that touches the purse moves by +1,200 to +6,340 in the test profile (z7 to z10, z18, z28, z2, z32, z33,
z39, z42, z45), each under its ceiling; nothing else moves. The purse is chosen. It is what the issue asks of an upgrade
("reads and writes the slots it needs once"), and a purchase in the page's variant writes two slots, so two storage diffs
where the purse's variant writes one (its cost on the other purse accesses is computation only). Over an account's life,
in release: the page's variant pays 136k on each of at most eleven purchases (1.5M) and saves 87k once and 29k per read of
`Village`; the purse's variant pays 2.8k per write of the purse. The page's variant comes out ahead in L2 gas only for an
account with about 400 writes of the purse and 10 layouts saved, or more. Two earlier packings of the same byte were measured and dropped:
the level and the slots as two fields in the low half (+21k a read and a write in the test profile), then in the high half
(+10k).

## 4. Gas and sizes

- **Gas** (test profile, the committed ceilings at measured + 5 %): z46 `found` 1,057,037; z47 `upgrade_town_hall` 482,856;
  z48 `buy_layout_slot` 446,952; z49 `estate` 266,569. Release: 487,177, 268,726, 262,672 and 176,829.
- **Sizes** (`scripts/class-sizes.sh`, release, CASM felts): `Account` 9,223 -> 14,665 (17.9 % of the cap), far under 73,728;
  the other game classes are unchanged. `StockHost` (3,751) is a test host, never deployed.
- **How it was measured on the VPS.** The whole package's test build no longer fits the machine's memory caps (`main` alone
  peaked at 12.7 GB RSS and failed on a 16 GiB address space). The figures come from a copy of the package with every source
  module and only the test modules this change touches (`paved::tests::{estate, ledger, setup, xp_level}`,
  `e2e::cobbles_ledger`, the integration `gas` and `setup`), `main` and the branch built the same way: its test build peaked
  at 6.9 GB, its release test build at 8.1 GB (388 tests pass there). The CI runs the whole suite.

## 5. For B3, B4 and B5

- **The chests and the shop** add through `StockPort::add(player, plan, n)` or `add_plans(player, plans, count)` (a byte per
  plan), and emit what the tiles are for.
- **`Village`** reads `IEstate::estate` once per save or activation and checks a layout's tiles against the inventory with the
  same page layout: it packs the layout's counts as pages and compares each with `estate::inventory::has_all`. It builds
  those pages from fields (`estate::inventory::locate`, `copies`), never from a felt a caller sends: `has_all` reads the 20
  fields only, and ignores the bits between and above them. Its count
  against `slots` and its slot against `bought`.
- **A plan beyond the 20th** opens a second page: no code changes, `PAGES` follows `PLAN_COUNT`. A starter layout keeps plans
  of the first page (every one is a common or uncommon plan of the 19).

## Open points (defaults kept)

1. **The founding drawn by the VRF or from the address.** From the address, no VRF call (the default).
2. **A counter of 12 bits** caps a plan at 4,095 copies: an add above it is cut (the default).

# B5: the layouts (#1189)

## B5 summary

- **`Village` v2 is one component**, `LayoutComponent` (`components/layout.cairo`), its pure rules in `contracts/src/village/`
  (`packing.cairo`, `rules.cairo`, `errors.cairo`), and three ports: `Estate` (remote: `Account`'s `IEstate::estate`, one call
  per save), `Replay` (local: the `Engine` class of A2, one library call per save) and `Access` (the owner, for the wiring).
  The system file holds the assembly only (`scripts/check-system-files.sh` checks it: `village.cairo` left the legacy list).
- **`save_layout(slot, tiles)`**: the tiles packed nine a felt, in the canonical order; one read of the estate, one pass over
  the tiles (the plans counted against the inventory, the cells unique, the Town Hall's cells free), the order checked by
  walking the list itself (section 7), then the engine lays the layout and gives the score. **`activate_layout(slot)`** reads
  nothing outside: nothing it checks can go stale (section 8). A village's first activation joins it to `Matchmaker`'s pool
  (#1330, section 8): a village with no layout has nothing to attack, so it does not enter the pool before then.
- **The views**: `layout(player_id, slot)` and `active_layout(player_id)`, the score, the tiles' count, the Town Hall's slots
  at the save and the packed tiles in one read: what `Arena` reads of a village (its snapshot and its playable check), and what
  `Matchmaker` will (it reads nothing of a village today).
- **The Town Hall on the engine** is four tiles of the base deck written before the moves (the board's starter and three
  placed tiles), as game-core lays it: no change of the structure state, so no correctness audit is due (section 9).
- **Parity**: `contracts/fixtures/village.json` (177 cases, generated from game-core by `packages/game-core/scripts/
  village-fixture.ts`) holds layouts from the Town Hall alone to 26 tiles, the 64 starters, and each refusal. Both sides read
  it: game-core's `__tests__/village-parity.test.ts` and `paved::tests::village`, which saves every case on the component's
  host with the real engine: **every refusal and every score is game-core's**. Differences found are in section 11.
- **Measured** (section 10): a save of 8, 16 and 26 tiles 52.5M, 89.7M, 147.8M L2 gas in the test profile (25.6M, 43.6M,
  71.8M in release); an activation 286k (216k); `Village` 10,827 CASM felts (58,019 for v1), `Arena` 65,994 (65,383).
- **Founding**: `Account.found` credits the starter's 8 tiles (B2); the client then saves the starter layout into slot 0 in
  the same multicall (`save_layout(0, starter)`). `Village` has no `found`: a founded village with no layout saved has no
  active layout, and `Arena` skips it as an empty village.

## 6. Storage and packing

| Where | Key | Layout | Written by |
|---|---|---|---|
| `LayoutComponent.estate` | | `Account`'s address (the `Estate` port's owner) | constructor, `set_estate` (owner) |
| `LayoutComponent.heads` | `(player_id, slot)` | tiles [0, 8) · the Town Hall's slots at the save [8, 16) · score [16, 48); 0: none saved | `save_layout` |
| `LayoutComponent.tiles` | `(player_id, slot, felt)` | the packed tiles as sent, nine a felt | `save_layout` |
| `LayoutComponent.actives` | `player_id` | the active slot (0 until an activation) | `activate_layout` |
| `Village.matchmaker` | | `Matchmaker`'s address, where `Village` is an operator (#1330) | `set_matchmaker` (owner) |
| `Village.joined` | `player_id` | whether the village joined `Matchmaker`'s pool (its first activation), never cleared | `activate_layout` |

Saving over a slot rewrites its head and its felts; a shorter layout leaves the felts past its own, never read (the head
counts the tiles). The games a save lays are the engine's (`selector!("paved")`), written by the replay and never read again:
only the score is kept.

**A tile is 25 bits** (`village::packing`): plan [0, 8), orientation [8, 11) (the code as sent, 1 to 4 valid: a wrong code is
the layout's refusal, not the packing's), x [11, 18) and y [18, 25), the cell relative to the Town Hall's south-west cell
biased by 64. A felt holds nine: five in its low `u128` half (125 bits), four in its high one (100 bits: the high half of a
felt holds 123 bits at most). A layout of `n` tiles is `ceil(n / 9)` felts, every one full but the last, every bit that holds
no tile 0: one layout has one packing, and `decode` refuses any other (`'Village: bad packing'`: a tile after a zero field, a
felt not full before the last, an empty felt, a bit above the tiles). Three felts hold 27 tiles, one more than the largest
Town Hall's 26; a fourth felt means at least 28 tiles and is refused as too many before anything is read. The client sends the
felts as `Village` stores them (rule "pass a felt as it is stored", `contracts-v2.md`, section 2).

## 7. The canonical order, checked

game-core scores a layout by building its tiles in one canonical order: a breadth-first walk from the Town Hall's four cells
(south-west, south-east, north-west, north-east), the neighbours of each cell taken north, east, south, west
(`buildOrder`). The contract does not compute that order (it would need the walk's queue and a lookup of every cell's tile
before knowing the first tile); **the client sends the tiles in it and the contract checks it** (`village::rules::walk`):

- The one pass that checks each tile keys its cell to its index (`Felt252Dict`, cell `x x 256 + y`).
- The walk's queue is the Town Hall's four cells, then **the list itself**: after `r` tiles are reached, they are the list's
  first `r`. A cell taken from the queue looks at its four neighbours: a tile with an index below `r` is reached already; the
  tile with index `r` is the next, and `r` grows; any other tile is refused, `'Village: out of order'`.
- The queue ends when every reached tile was taken from it; a tile never reached is not connected
  (`'Village: not connected'`).

**Proof.** Run game-core's walk and the check side by side. Both start from the same queue (the Town Hall's four cells in the
same order) and look at the same neighbours in the same order. By induction on the steps: while the check has not refused, the
tiles game-core's walk has reached are, in order, the list's first `r`, so both queues hold the same cells in the same order.
At a step, the neighbour looked at holds a tile not reached (both sides agree, the cells being unique) or not: if it does,
game-core appends it to its order, and the check accepts it only if it is the list's `r`-th, so the two stay equal or the check
refuses. When the walk ends, game-core's order is the reached tiles; the check passes only if they are all of the list, so the
list is `buildOrder(tiles)`. Conversely the list `buildOrder` gives always passes (every step accepts). Each cell leaves the
queue once and looks four times, each look one dictionary read: **linear** in the tiles.

The check runs before the engine lays anything, so the refusals keep game-core's order (`not-connected` before
`cannot-place`); the engine then lays the tiles in the list's order, the canonical one.

## 8. The entry points, the calls, what can go stale

- **`save_layout(slot, tiles)`**, in this order: `'Village: not a slot'` (above 2), the packing (`'Village: bad packing'`,
  `'Village: too many tiles'` for a fourth felt), then **one call**, `IEstate::estate` (`Account`: the Town Hall's level and
  slots, the slots bought, the inventory), `'Village: not founded'` (level 0), `'Village: slot locked'` (not bought), then
  game-core's `layoutRefusal` in its order: `'Village: too many tiles'`, `'invalid plan'`, `'invalid orientation'`,
  `'town hall cell'`, `'duplicate cell'` (each tile in the list's order, as game-core), `'not held'` (the plans counted in one
  pass and compared with each inventory page by `estate::inventory::has_all`), `'not connected'` (the walk), then the
  engine's `'Tile: cannot place'`. The Town Hall alone (no tile) scores 0 with no library call. Emits `LayoutSaved` (the
  slot, the counts, the score, whether the slot is the active one, the packed tiles).
- **Open point 1, the default**: saving the active slot changes what attackers face at once (the views read the slot as
  saved), as the client's mock does.
- **`activate_layout(slot)`**: `'Village: not a slot'`, `'Village: slot empty'`, then the active slot written; **no call**,
  but at the village's first activation, which joins it to `Matchmaker`'s pool (#1330: one call, `Matchmaker.join`, behind
  the initial shield; `Village` an operator of `Matchmaker` in the wiring table, `'Village: no matchmaker'` while none is
  set). The `joined` flag keeps it once in a life: `join` refuses a village that has joined.
  What a save checked against the estate cannot go stale: the inventory only grows (`StockPort` has no take), the Town Hall
  never goes down and a bought slot stays bought, so a layout saved stays valid against every later estate. The one thing
  checked is the only one that can be missing: a layout saved in the slot.
- **The calls**, as `contracts-v2.md`'s budget: a save 1 (`Account`) and one library call (`Engine`), the first activation 1
  (`Matchmaker.join`), a later one 0. A test proves it: `Village` wired to addresses with no contract, its `estate` and
  `join` mocked for one call each, saves, then activates twice.
- **`set_estate(address)`**, **`set_matchmaker(address)`** (the owner, never zero) and `set_engine_class`
  (`EngineHostComponent`) are the wiring.

## 9. The Town Hall on the engine

game-core starts a village's board with the Town Hall's four cells (`TOWN_HALL_TILES`, `engine/town-hall.ts`), each a plan of
the base deck whose inner edges match the others', written with `board.place` (no score, no check). The contract's board is
the same: the south-west cell (plan 6 facing West) is the board's starter (tile 1), the south-east (10 East), north-west (10
North) and north-east (16 West) its placed tiles (`engine::replay`'s `start_board`, `Store::set_tile`: placed on the structure
state with their neighbours, nothing scored). The walls round the hall are drawing only: on the engine the outer edges are
the four plans' (forest, road north, forest, forest east, road, city south, city, road west, from the north-west clockwise),
and only they score. **The structure state does not change**, so the correctness audit the issue asks for when it does is not
due. The ids differ (game-core numbers the cells 1 to 4 and the tiles from 5; the contract's board gives the cells 1 and 200 to
202 and the tiles from 2): the 136 valid cases of the fixture, the starters and every size to 26 tiles included, score the same
on both sides. `paved::tests::village::test_town_hall_matches_game_core` checks the four cells against the
fixture, which game-core's test checks against `TOWN_HALL_TILES`.

## 10. Gas and sizes

Gas (`contracts/tests/gas.cairo`, z63 to z67; L2 gas of the call; snforge 0.64.0, 2026-12-03). The layouts are game-core's
(the fixture's first layout of 26 tiles at a Town Hall of level 10, and its first 8 and 16 tiles, a prefix of the canonical
order being a layout of its own), saved at 9, 17 and 27 slots; `Account` alone as the estate. Ceilings at measured + 5 %.

| Scenario | Test profile | Release |
|---|---:|---:|
| z63 `save_layout`, 8 tiles, 9 slots (1 felt) | 52,456,284 | 25,601,902 |
| z64 `save_layout`, 16 tiles, 17 slots (2 felts) | 89,668,415 | 43,560,271 |
| z65 `save_layout`, 26 tiles, 27 slots (3 felts) | 147,825,940 | 71,793,891 |
| z66 `activate_layout` (a later one since #1330: 348,240 in the test profile, its `joined` flag read) | 285,970 | 216,110 |
| z89 the first `activate_layout`, with `Matchmaker.join` (#1330) | 1,353,642 | not measured |
| z67 `active_layout` of 26 tiles (the attack's read) | 478,949 | 306,109 |

A tile costs about 5.3M in the test profile and 2.6M in release (z65 against z63), the engine's lay of a tile with its
structure state written (the issue's estimate from `Story`: about 4M). The engine writes each save's game to storage, read
never again; that is most of a save's cost and the engine's (A2), not this component's.

**Open point 2, stored or hashed** (both measured; the hashed variant was a prototype, not merged: the felts' writes replaced
by one Poseidon of them, written in the same place):

| Scenario | Stored (the default), test / release | Hashed, test / release | L1 data gas of the test, stored / hashed |
|---|---:|---:|---:|
| z63, 1 felt | 52,456,284 / 25,601,902 | 52,450,665 / 25,600,053 | 4,416 / 4,416 |
| z64, 2 felts | 89,668,415 / 43,560,271 | 89,560,587 / 43,483,283 | 6,624 / 6,528 |
| z65, 3 felts | 147,825,940 / 71,793,891 | 147,613,442 / 71,639,503 | 9,216 / 9,024 |

The hash saves at most 0.15 % of a save (212k in the test profile, 154k in release, 192 L1 data gas, for 26 tiles), and costs
every attack the layout in its call data (three felts and a Poseidon to check them) and every reader the tiles (the views
could give only the hash; the client would read them from the events). **Stored**, the default.

**Sizes** (`scripts/class-sizes.sh`, release CASM felts, main `bc65c550b` against this change): `Village` 58,019 -> 10,827
(13.2 % of the cap; v1 compiled the engine in, v2 reaches the `Engine` class); `Arena` 65,383 -> 65,994 (80.6 %: the layout's
decode, the Town Hall's table and the drawn opponent's check, +611); every other game class unchanged. `LayoutHostMock` (54,561, the engine compiled in)
is a test host, never deployed. The map's estimate for `Village` (54,000 with the engine compiled in, `contracts-v2.md`,
section 5) is replaced by the measure.

`Arena`'s own gas (its tests, test profile): a start on a layout of 26 tiles 13,182,634 (19,632,710 ceiling on 38 placed
tiles before; the layout read once for both the playable check and the snapshot, where v1 read the village twice), a move
4,281,619, the finish of 26 moves 245,468,090 (347,054,382 for 38); the start and finish ceilings are
reset to measured + 5 %.

## 11. Parity, and the differences found

`contracts/fixtures/village.json`: the Town Hall's four cells, then 177 cases `[slots, refusal, score, n, (plan, orientation,
x + 64, y + 64) x n, the inventory by plan]`: the Town Hall alone, the 64 starter layouts (each against exactly its 8 plans),
a random layout (`randomLayout`) at each Town Hall level twice, every prefix of the two largest, and from a starter each
refusal (too many tiles at the edge of the slots, plans 0, 20 and 255, orientations 0, 5 and 7, each Town Hall cell, a cell
twice, each of three plans one copy short, a tile far away, a lone tile, every turn of a tile that stops matching), and
faults two at a time (the first in game-core's order wins). The tiles are in the order the client sends: the canonical one,
and for a layout not connected the tiles the walk reaches first. Regenerate it with `bun scripts/village-fixture.ts` in
`packages/game-core`; it is deterministic.

No difference in a refusal or a score. **Reported, not settled** (the issue's rule):

1. **The order.** game-core takes a layout's tiles in any order; the contract takes the canonical one only (`'Village: out of
   order'`). The client sends `buildOrder(tiles)`, which `VillageDraft` already computes. A layout both not connected and
   listed with an unreached tile before a reached one is refused `'out of order'` where game-core says `not-connected`.
2. **The Town Hall's slots in the views** are those of the save. game-core's attack deck is `ceil(1.15 x S)` with S the
   defender's slots now (`rules/attack.ts`); after an upgrade, a layout not saved again shows the old slots. #1190 (B6) reads
   them for the deck: it either takes the saved slots (the defender's slots when the layout was made) or reads `Account`'s
   once at the attack's start. Its choice.
3. **An activation of a slot not bought** is refused `'Village: slot empty'` (no layout can be saved in it), where game-core
   says `slot-locked`; it is refused all the same.
4. **What the packing cannot carry**: a plan above 255, an orientation above 7, a cell beyond 63 of the Town Hall. game-core
   refuses each (invalid plan, invalid orientation, not connected: 26 tiles reach 27 cells at most); the client never builds
   one.

## 12. How it was measured (B5)

As B2 (section 4): the whole package's test build does not fit this machine's caps, so a copy of the package with every
source module and only the test modules this change touches (`paved::tests::{village, arena, ledger, setup}`, the integration
`gas` and `setup`) was built and run under the 15 GiB address-space cap of `AGENTS.md`, one Cairo run at a time. Peak RSS: the
village tests 5.46 GB, the arena tests 2.96 GB, the gas tests 2.95 GB (7.79 GB in release); `scarb build` of the package 4.9 GB.
`snforge test paved::tests::village`: 58 tests pass; `paved::tests::arena`: 37. The CI runs the whole suite.

## Open points (B5, defaults kept)

1. **A save that also activates.** Saving the active slot changes what attackers face at once (the default).
2. **Layouts stored or only hashed.** Stored (the default), measured against hashed in section 10.
