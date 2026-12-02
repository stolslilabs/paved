# Tile properties beyond the nine letters (A6)

#1184, part of the Contracts v2 plan (#1178), after #1179 (A1). A tile was described by nine letters, and a plan's
identity was its layout. The owner wants the properties of the base game of Carcassonne on a tile (a shield, a river,
and others later), and wants them able to change the score. Nothing uses them today (the client draws no shield).
This note settles how they are encoded; the code of the same pull request follows it. **Every property is zero on the
19 shipped plans**: no tile, no art and no score changes.

Status: built (contracts and game-core), awaiting the owner's acceptance of the list in "What the encoding carries".

## 1. A plan is an id, not its letters

- **The tables are the source.** `contracts/src/structure/tables.cairo` is keyed by the plan's code (a `u8`): one plan
  row and one row per area, which hold the layout and the properties. `structure/oriented.cairo` holds the same rows
  rotated for each orientation, with the edge word and the record areas of each plan: the hot path reads only those.
  The layouts of `elements/layouts/*` hold the same facts for the 19 shipped plans as arrays; the tests of
  `tables.cairo` check them against the rows field by field (the direction of the check is unchanged, its meaning
  is: the rows are what the engine plays). game-core's `src/engine/tables.ts` is generated from the same rows.
- **Two plans may share nine letters.** A new tile is a new code with its rows (`tables.cairo`: its plan row and area
  rows; `oriented.cairo`: its four oriented plan rows, its oriented area rows, its record areas and its four edge
  words), and nothing else: no layout, no new `Plan` variant. The `Plan` enum keeps its names for today's 19 codes;
  `IntoPlan` maps an unknown code to `Plan::None`, and only the layouts and the tests use the enum. The engine
  (`placement`, `Game::assess`, `forest`) reads `Tile.plan` as a code.
- **The number of plans** is `tables::PLAN_COUNT` (19 shipped). The code is a `u8`: up to 255 plans with no change of
  the tile slot, the Story levels' or the layouts' packing (a byte per plan, see section 5).

## 2. Two kinds of property

### A kind of land: the river

A property that changes how edges match is a **category**. The category is 3 bits; codes 0 to 5 are used (none,
forest, road, city, stop, wonder) and 6 and 7 were free.

- **River = 6** (`Category::River`, letter `V`, felt `'RIVER'`).
- **Matching**: an edge fits only an edge of the same category, so a river edge fits only a river edge (and a river
  never fits a road). The fit check compares one edge word per tile (`oriented::edges`, 2 bits per side, forest 1,
  road 2, city 3): the river is the field **0**, the one value no other edge takes. No wider word, no cost to the
  other plans. game-core compares the categories themselves (`edgeCategory`), which gives the same answer.
- **It never scores.** `Category::River.base_points()` is 0, and `Game::assess` scores only roads, cities, forests
  and wonders: a river area is skipped as a stop is. A river area may have moves: it then forms a structure in the
  union-find like a road (so a later rule could read it), which no assessment reads. A forest does not count a river
  as a road (the river areas are not in the forests' road adjacency).
- **Code 7 stays free** for one more kind of land.

### A mark on one area: the shield

A property that changes a score without changing the matching is a **mark** on one area of a tile.

- **Area row bits 125..128** (the 3 free bits of the `u128`): 0 none, 1 to 7 a kind. `MARK_SHIELD = 1`. The kind is
  read with the area's category: kind 1 on a city is a shield, kind 1 on a road would be an inn. The oriented area
  rows keep the mark at the same bits, so one reader (`tables::row_mark`) reads both.
- **Tile mark: plan row bits 76..80** (4 bits, 0 none, no code used): a property of the whole tile (a garden, a
  source). Read by `tables::tile_mark`; nothing counts it yet (see section 6).

## 3. The score reads the marks through the structure

The score never walks a structure's tiles to find its marks: the structure counts them as it grows.

- **The record's dead bits.** A record is 48 bits; bits 32..48 were `chars`, the role bitmap of the characters
  removed by D-18, dead since. The marks take the **high byte, bits 40..48**: `marks`, the number of the structure's
  areas that carry a mark (any kind), a root only. No role ever used that byte (roles stopped at 7, bits 1 to 7), so
  a record written before D-18 reads 0 marks, the right value. The low byte (32..40) stays dead: an open structure
  of a game played across the D-18 upgrade may still hold role bits there.
- **When a node founds a structure** its record starts with 1 mark if its area has one (`record::node_marks`: the
  mark is the highest field of the area row, so `row >= 2^125` is the whole test).
- **When it joins one structure** the root grows by its size, its open half-edges and its mark (`record::grow`).
- **When it joins several**, the union adds the roots' marks as it adds their sizes (`Structures::merge`). The
  counter is 8 bits: a structure of more than 255 marked areas reverts (`Record: out of range`), as a size above
  1,023 does.
- **At the closing** a road or a city scores `structure_points(category, size, record)` (`structure/assessment.cairo`).
  The shipped rule is today's, `size x base x bonus(size)`: it ignores the marks. A shield worth `n` points is one
  line there: `+ marks_of(record) * n` for `Category::City`.

game-core mirrors it: `StructureRecord.marks`, counted in `Board.place` (found and merge), and the score of a road or
city adds `markPoints(category, size, marks)` (`src/engine/extensions.ts`), 0 unless a test sets a rule.

## 4. It costs nothing today

With every property at zero, the shipped build adds to a move:

- per area of the placed tile: one `u128` comparison (`node_marks`) and one `u64` addition of 0;
- per area that joins one structure: one comparison in `grow`;
- per union of several roots: one mask and one addition per root and one comparison;
- nothing at the closing (the shipped `structure_points` is the old formula, `cfg(not(test))`).

The figures of `contracts/tests/gas.cairo` before and after are in the pull request (snforge, test build). The test
build carries the test-only rule below, so its closing moves pay one comparison more than the shipped build. The
goldens and the differential games are unchanged and pass as they are: no figure was generated again.

## 5. What it changes for the other issues

- **The inventory (B2)** holds one counter per plan. With `w`-bit counters a felt holds `floor(251 / w)` of them: at
  8 bits (255 copies), 31 a felt, so 32 plans take 2 felts and 64 plans 3; at 7 bits (127 copies), 35 a felt, so 32
  plans take 1 felt and 64 plans 2. B2 sizes its counter and its felts from `PLAN_COUNT`, not from 19.
- **The decks, the chests' and the shop's draws** take the number of plans from the tables (`PLAN_COUNT` on chain,
  `PLAN_ROWS.length - 1` in game-core), never a literal 19.
- **The Story levels and the layouts** keep a byte per plan in their packing: the code is a `u8`.

## 6. What the encoding carries, and what it does not

Carried with no new change (a new row and, for a score, a line of `structure_points`):

- one more kind of land (code 7), with the rule "fits only itself" and no score;
- up to 7 kinds of area mark, each read with its area's category (a shield on a city, an inn on a road, a
  cathedral as kind 2 on a city);
- a score that reads the number of marked areas of a closed road or city, with the category and the size;
- up to 15 kinds of tile mark in the plan row.

Not carried without a new change:

- **two mark kinds counted apart in one structure** (a city with shields and a cathedral scored by different rules):
  the counter counts marked areas of any kind. A second counter fits in the record's low dead byte after a fresh
  deployment (open point 2), or in the 32 free bits of each half of a page slot (16 a record);
- **a tile mark that scores**: nothing counts it yet; it needs a counter (in a structure, a game or the score of the
  move) and its rule;
- **marks of forests or wonders in the score**: only roads and cities read `structure_points`; a forest or a wonder
  rule is a line in `forest::assess_forest` or `assessment::score_wonder`, with its counter read from the root;
- **a river that scores, or one with its own placement rules** (a river laid first, never turning back on itself):
  new rules in the build, not table rows;
- **more than 255 plans**: the code is a `u8` in the tile slot and in every packing.

## 7. The proof: a test-only plan

`tables::TEST_PLAN` (code 20, `VFFFVFCFV`) is `RFFFRFCFR` whose road is a river and whose city carries a shield. Its
rows live under `cfg(test)` (`tables::test_plan_row`, `test_area_row`; `oriented::test_*`): the shipped build has
none (`plan_row(20)` is 0 there), and no deck holds it. Its rule is the test build's `structure_points`: each shield
of a closed city adds the city's base points (200).

`contracts/src/tests/properties.cairo` plays it through `Challenge.build` and `packages/game-core/__tests__/
tile-properties.test.ts` through the engine (`definePlan` and `setMarkRule` of `extensions.ts`), on the steps of
`packages/game-core/__tests__/fixtures/tile-properties.json` (the TypeScript test reads the Cairo list back):

| Step | Result |
|---|---|
| its city cap on the starter's city | city of 2, 1 shield: 419 + 200 = 619 |
| a river edge against the starter's road, two orientations | `Tile: cannot place` |
| a river edge against its own river | placed, 0 |
| two shielded caps written on both sides of a city corridor, then the corridor | the union of 2 roots: city of 3, 2 shields: 643 + 400 = 1,043 |

## Open points (defaults kept)

1. **Which properties first.** The encoding only; the shield and the river are the test cases. The owner names the
   real ones later.
2. **Storage of games in progress.** A fresh deployment (the plan's open point 4). Under an upgrade, the marks read 0
   on every record written before (section 3), which is right; the low dead byte is not reused.

## Constraints kept

- A correctness audit of the structure state is due before the merge (the record's fields and the union changed).
- One brief at a time on `structure/` with #1180 (A2).
