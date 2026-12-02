# The village v2: the inventory, the Town Hall and the layout slots (B2), the layouts (B5)

Issue #1186 (B2) of the Contracts v2 plan (#1178), in `Account`. This note holds B2's storage; #1189 (B5) adds the layouts
`Village` saves, scores and activates. The rules are game-core's: `rules/free-village.ts` (the inventory), `rules/town-hall.ts`,
`rules/layout-slots.ts` and `rules/starters.ts`.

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
