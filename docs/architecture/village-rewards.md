# Village rewards v2: the chests, in `Account` (#1187, Contracts v2 B3)

Issue #1187 of the Contracts v2 plan (#1178), after #1186 (B2, the inventory) and #1185 (B1, the `Spoils` grant). It
supersedes #736, whose owner decisions (2026-10-24) hold: an attack's stars give a chest by rank, a chest shows distinct plans
of the base deck of which the player takes one, a small chance of Cobbles replaces v1's "take Cobbles", at most 3 PvP
chests a day. The rules are game-core's `packages/game-core/src/rules/chests.ts`, which the contract matches through a parity
fixture (section 6).

v1's `Rewards` (#642: three tiles to place or swap, copies and tiers, 10 a day) is **removed** with its tests, its ABI and
its wiring (section 8). Its design is in git (`git show 2b315198d:docs/architecture/village-rewards.md`).

## 1. Summary

- **`ChestComponent`** (`contracts/src/components/chest.cairo`) in `Account`, the rules in `contracts/src/chests/`
  (`rules.cairo`, `packing.cairo`, `errors.cairo`), as the pattern of #1179 (A1) asks: no rule in the system file.
- **One felt per player** (`chests`, key `player_id`): the pending queue, the chain day and the PvP chests granted that day,
  and the open chest. A grant, an opening and a claim each read and write it once.
- **Granted with the XP**, in the one `Spoils` call of a game over (`ISpoils::grant`, #1185): the chest's rank and the
  caller's league ride in the same felt. `Account` makes no call for the league.
- **Opened with one VRF draw** (`open_chest()`, the oldest pending chest), extended by Poseidon into the distinct plans and the Cobbles' roll;
  the Cobbles are credited at once (the purse, local). **Claimed** (`claim_chest(choice)`) into the inventory (`Stock`,
  local). Opening calls the VRF's provider and nothing else; claiming calls nothing.
- **Who grants is not here**: `Arena` (B6, #1190) and `Story` (#1192, B8) put the chest in their spoils. Until then no
  game over sends a chest (`Missions`' Story spoils send rank 0).

## 2. Storage

| Variable | Component | Key | Value |
|---|---|---|---|
| `chests` | `ChestComponent` | `player_id` | `paved::chests::packing::Chests`, below |
| `vrf_provider`, `vrf_last_draw_tx` | `DrawableComponent` (#638) | | the provider (the owner's `set_vrf_provider`), the transaction of the last draw |

The slot, two `u128` halves (`helpers::packing::halves`, `word`; no `u256` arithmetic):

| Half | Bits | Field |
|---|---|---|
| low | [0, 64) | `pending`: up to 8 entries of a byte, the oldest in the low byte |
| low | [64, 72) | `count`: the entries in `pending` |
| low | [72, 104) | `day`: the chain day of the last PvP grant (`block_time / 86400`, the quests' clock) |
| low | [104, 112) | `today`: the PvP chests granted on `day`; a slot of an earlier day reads 0 (no reset write, rule 3) |
| high | [0, 8) | `rank`: the open chest's, 0 none |
| high | [8, 32) | `plans`: its plans, a byte each, the first shown in the low byte |
| high | [32, 40) | `cobbles`: the Cobbles it held (0 or 10), already credited |
| high | [40, 72) | `opened`: the chests opened so far, the next draw's index |

A pending entry's byte: `rank` [0, 2) (1 basic, 2 rare, 3 epic) · `league` [2, 7) (0 to 22) · `origin` [7] (0 PvP, 1 Story).
The pin test (`tests::e2e::upgrades::test_upgrade_layout_pins_setup_components_by_name`) reads `chests` and `vrf_provider` at
the raw address of their names.

## 3. The grant

`ISpoils::grant(player_id, spoils)` (`paved::ports::spoils`): the level checks the caller (an allowlisted reporter of
`Account`) and grants the XP and the cobbles, then `ChestComponent::grant` reads the chest field:

- **Rank 0**: nothing, and the slot is not read (a game over with no chest pays nothing more).
- **Rank above 3**: refused, `'Chest: invalid rank'` (the whole grant reverts: a caller's bug, not a player's state).
- **Origin** from the spoils' source: `XP_STORY` (2) a Story chest, outside the daily cap; `XP_ATTACK` (3) a PvP chest.
- **League** from the spoils (the caller's knowledge: `Matchmaker`'s at a settle), stopped at 22 (`TOP_LEAGUE`), as
  game-core's `leagueBoostBps` clamps it. Kept in the entry: the Cobble chance is the league's when the chest was granted.
- **The daily cap**: a PvP chest after the day's 3 (`PVP_CHESTS_PER_DAY`) is dropped, `ChestDropped { reason: 1 }`; the
  game over is not reverted.
- **The queue's bound** (open point 1, the default): 8 pending chests (`MAX_PENDING`); a chest beyond is dropped,
  `ChestDropped { reason: 2 }`, as the cap does, and is not counted in the day's cap. A day gives at most 3 PvP chests and a
  Story level one chest once, so a player who opens what they win never meets it; one who lets chests pile up loses the
  newest, never one already held. A Story chest dropped so is lost for good (its level grants it once): 3 PvP chests a day
  fill the queue in under 3 days without an opening. The client should push to open before the queue is full.
- Queued at the end: `ChestGranted { player_id, rank, league, origin, index }`, `index` its place at the grant (an opening
  moves the later chests down one place, so an indexer never keys a chest by it).

The ranks themselves are the callers': `pvp_rank(stars)` (1 star basic, 2 rare, 3 epic, none at 0) and
`story_rank(level, levels, best, stars)` (3 stars the first time: the first half of a campaign basic, then rare, the last
level epic) are in `paved::chests::rules` for `Arena` and `Story` to use, checked against game-core.

## 4. The opening

`open_chest()` opens the caller's **oldest** pending chest (`'Chest: chest open'` while one waits for its claim,
`'Chest: no chest'` with none pending):

1. **One VRF draw**: `draw_random('CHEST', player_id, opened)` (`DrawableComponent`: the salt is
   `draw_salt('CHEST', player_id, opened)`, the first consume of its transaction, one draw per transaction). The client puts
   `request_random(Account, Source::Salt(that salt))` first in the multicall. Nothing the player chooses enters the salt, so
   a reverted opening sent again draws the same word for the same chest.
2. **The plans** (`paved::chests::rules::draw`, game-core's `drawChest`): for choice `i` (as many as the rank), the cards of
   the plans already shown leave the base deck's 72, and the choice is the plan of the card at
   `Poseidon(random, i) % left` among the cards left, in the deck's order. The base deck's cards are in the order of the plans'
   codes, so the walk is over the 19 plans and their copies (a table of constants), never over the 72 cards: at most 3
   Poseidons and 3 x 19 steps. The plans are distinct; the first follows the base deck's odds.
3. **The Cobbles**: 10 (`CHEST_COBBLES`) when `Poseidon(random, 'COBBLE') % 10,000` is under the chance: 200 / 500 / 1,000
   basis points by rank, times the league's boost `10,000 + 10,000 x league / 22` (x1 to x2), divided by 10,000. Credited
   to the purse at once (`Purse` port, local).
4. **The slot**: the entry leaves the queue (the later ones move down), `opened` grows by one, the open chest is written.
   `ChestOpened { player_id, rank, origin, plans, cobbles }`.

**Why the oldest, not a chest the player picks.** The salt is keyed by the count of openings, so the next opening's random
word is fixed before it is revealed. The issue's `open_chest(index)` let the player pick the chest it went to: a multicall
could open, read `chests(player)`, revert when it did not like the result and retry on another pending chest, sending a good
word to an epic or high-league chest and a poor one to a basic (at league 6, the words Poseidon(16) then Poseidon(15) give 0
Cobbles to a basic then an epic chest, 10 to the epic then the basic). With the chest fixed too (the oldest), a revert gets
the same word for the same chest: peeking changes nothing. Keying the salt by a chest instead would let a player peek at
each chest and still choose what to open first, and would need an id per pending chest in the slot; the queue's order is
the commitment already stored.

The draw is the opening's one call, made before the slot is written. The provider is the owner's (Cartridge's on Sepolia
and mainnet); a provider that re-entered `open_chest` would be refused by the component's one-draw-per-transaction check
before it could draw again.

## 5. The claim

`claim_chest(choice)`: the plan `choice` (0 first, under the open chest's rank) of the caller's open chest into its
inventory (`Stock::add`, one copy, the counter stopped at 4,095); the open chest is cleared. `'Chest: none open'`,
`'Chest: invalid choice'`. `ChestClaimed { player_id, plan, copies }`. No call. A basic chest is claimed too (`choice` 0):
one gesture to open, one to take, as the rare and the epic.

## 6. Parity

`contracts/fixtures/chests.json`, generated from game-core and read by both sides (`paved::tests::chests` and
`packages/game-core/__tests__/chests-parity.test.ts`): the choices and Cobble odds by rank, the base deck's copies, the
boost and the chance at every league 0 to 25, the PvP ranks by stars, the Story ranks case by case, the daily cap, and 120
draws (rank, league, the three plans, the Cobbles) from the random words `Poseidon(seed)`, 9 of which drop Cobbles. A rule
changed on one side fails the other's test.

**Differences found**: none between the contract and game-core. The issue words the draw as "a partial Fisher-Yates over the
deck's distribution"; game-core's walk of the cards left is what is built (the same distribution, and the parity asks the
same plans), with no swap table in storage or memory.

## 7. Callers and access

- `ISpoils::grant`: `Account`'s reporters (`set_reporter`), as the XP. As deployed today only `Missions`; `Arena` (B6) and
  `Story` (B8) join when they grant. A player or any other account is refused (`'Quest: not reporter'`).
- `open_chest`, `claim_chest`: any account, for its own chests.
- `set_vrf_provider`: the owner, never zero (`'VRF: provider is zero'`). `Account`'s constructor sets no provider, and
  `scripts/deploy.sh` does not set one yet (it sets `Challenge`'s only): until the owner calls `Account.set_vrf_provider`
  (Cartridge's provider on Sepolia and mainnet, the mock on devnet), every opening reverts with `'VRF: no provider'`. Adding
  that call to the deployment is the deployment's issue (D1); the grants and the claims do not need it.
- `chests(player_id)` (view): the slot, `today` read at the block's day.

## 8. `Rewards` removed

- `contracts/src/systems/rewards.cairo`, `contracts/src/tests/rewards.cairo`, `contracts/abis/Rewards.json`, and the
  `Rewards` port (`ports/rewards.cairo`).
- `Missions`: the grant at a game over, a Story star and a PvP report (`RewardsPort`, `RewardsRemote`), and
  `IMissionsRewards` (`set_rewards`, `rewards`, `credit_reward`, the `RewardsSet` event). Its `rewards` storage variable stays
  declared, unused, so its name is never reused (`upgrades.md`); `CLAIM_REWARD` (6) stays retired, as `CLAIM_LEAGUE`.
- `scripts/abis.sh`, `scripts/measure.sh` (the group `tests-chests` replaces `tests-rewards`), `scripts/check-system-files.sh`
  (`rewards.cairo` leaves `LEGACY`), `paved::tests::arena` (no `Rewards` in its world).
- No deployment held `Rewards` (`contracts/deployments/`), and no client package read its ABI.

## 9. Gas and sizes

Gas (`contracts/tests/gas.cairo`; L2 gas, snforge 0.64.0, 2026-12-03; the ceilings are the test profile's measure + 5 %):

| Scenario | Test profile | Release | Ceiling |
|---|---:|---:|---:|
| z52, `ISpoils::grant` of an attack's XP and an epic chest (one already pending) | 873,615 | 474,785 | 917,296 |
| z53, `open_chest`, basic (the VRF mock's draw included) | 1,736,089 | 950,986 | 1,822,894 |
| z54, `open_chest`, rare | 1,935,110 | 1,021,725 | 2,031,866 |
| z55, `open_chest`, epic | 2,228,523 | 1,266,373 | 2,339,950 |
| z56, `claim_chest` (the inventory's page read and written) | 774,516 | 442,206 | 813,242 |
| z57, `Account.set_vrf_provider` (the owner) | 270,350 | 199,330 | 283,868 |
| z58, the `chests` view (two pending, one open) | 232,664 | 156,434 | 244,298 |
| z59, the `vrf_provider` view | 130,370 | 108,910 | 136,889 |

**Against main** (`2b315198d`, every `test_gas_` scenario, test profile): every game over that reported to `Missions` costs
**45,780 less** (g, i, k, l, s, x, y, z6, z20, z40; z32 44,980 less): `Missions` no longer reads the v1 `rewards` address.
The other calls into `Account` cost 400 to 1,820 more (its class grew). **A grant with no chest** (z22, z22b) went from
471,828 to 496,418 (+24,590; 289,138 in release); on this change, with the chest's grant taken out of `ISpoils::grant`, it
measured 469,638, though a rank 0 returns before the slot is read. The cost follows the chest's code in `Account`, not the
branch: the queue as a function of its own (`#[inline(never)]`, as built), or behind a gas withdrawal, measured the same to
1 %. The openings move with the layout of `Account`'s code too: between builds whose opening code did not change, basic
measured 1.56 to 1.74 M and epic 2.23 to 2.43 M (test profile). The z22 ceilings are reset to the measure + 5 % (521,365).

Sizes (`scripts/class-sizes.sh`, release CASM felts, main `2b315198d` against this change): `Account` 14,665 -> 22,097
(27.0 % of the 81,920 cap, far under the 73,728 line); `Missions` 37,849 -> 36,766; `Rewards` 10,771 -> gone. Every other
class is unchanged.

**How it was measured.** The whole package's test build passes the machine's 8 GB memory scope, so, as B2 did
(`village-v2.md`, section 4), the tests ran on copies of the package: every source module with only the test modules this
change touches (`paved::tests::{chests, xp_level, ledger, setup}` and `e2e::{cobbles_ledger, upgrades}`: 309 tests, peak RSS
6.9 GB; `paved::tests::{arena, estate, leagues, ledger, setup}` and `e2e::{cobbles_ledger, setup_system, quests}`: 385 tests,
7.2 GB), and the gas without the unit tests (`setup` kept, the integration target kept: every `test_gas_` scenario, 94,
peak 6.1 GB). The CI runs the whole suite.

## 10. Open points, as settled

1. **A full queue**: the default, 8 pending chests; a grant beyond is dropped with `ChestDropped` (reason 2).
2. **The odds and the boost**: the default, the client's figures (2 / 5 / 10 %, x1 to x2 by league), constants of
   `paved::chests::rules`.

3. **`open_chest(index)` became `open_chest()`**, the oldest pending chest (section 4): with a chest of the player's choice a
   revealed word could be sent to the chest it pays most. A difference from the issue's proposal, made for that reason.

Raised by the audit, for the owner:

- **The chest's grant checks no caller of its own**: `ChestComponent::grant` trusts its host, as the purse's `credit` does;
  `ISpoils::grant` calls the level's grant first, which checks the reporter. A host that called it alone would have to check.
- **A chest's Cobbles** are in `ChestOpened.cobbles`; the purse's credit emits no event of its own, so an indexer that
  keeps balances adds them from there.

## 11. The daily tile shop (#1188, Contracts v2 B4)

Issue #1188, after #1186 (B2, the inventory). It supersedes #737, whose owner decisions (2026-10-24) hold: 3 plans a day, the
same for everyone, from the date; prices by rarity; each offer once a day. The rules are game-core's `rules/shop.ts` and
`rules/rarity.ts`.

- **`ShopComponent`** (`contracts/src/components/shop.cairo`) in `Account`, the rules in `contracts/src/shop/` (`rules.cairo`,
  `errors.cairo`). Ports: `Ledger` (the purse's slot, its `debit`) and `Stock` (the inventory), both local: a purchase calls
  no other contract (the tests deploy `Account` alone).
- **The offers** (`shop::rules::offers`): game-core's partial Fisher-Yates over the 19 base plans, the `k`-th pick
  `k + Poseidon('SHOP', day, k) % (19 - k)`, computed at the three positions it reads (no array of the pool, no loop over
  the plans); the modulo in `u128` halves (gas rule 5). The rarity is the base deck's copies (5 or more common, 3 or more
  uncommon, else mythic), the prices 10 / 20 / 50 Cobbles, constants (open point 1, the default).
- **The day's offers are stored by the day's first purchase**, decided by measure (proposal 1, below): `day_offers`, one
  `u64` for every player, the day times 2^24 plus the 3 plans a byte each. A purchase reads it; if it holds another day's,
  the purchase draws today's and writes them.
- **A player's purchases** sit in the purse's slot (`Purse.shop`, bits [96, 128) of the low half, free until now): the day of
  the last purchase times 8 plus the bitmap of that day's offers bought. A purchase reads and writes the purse once, as its
  `debit` needs it anyway (proposal 2); a new day reads an empty bitmap. The inventory's page has 11 free bits, too few for a
  day.
- **`buy_tile(day, slot, confirmed_price)`**: `'Shop: closed'` (another day than the chain's, `time / 86,400`),
  `'Shop: not a slot'` (above 2), `'Shop: price changed'`, `'Shop: bought'`, `'Setup: not enough cobbles'`, in that order;
  then the Cobbles spent and the offer marked in one write of the purse, one copy of the plan added to the inventory.
  Emits the purse's `CobblesSpent` (reason `'SHOP_TILE'`, spender `Account`) and `TileBought { player_id, day, slot, plan,
  price }`. No village is needed (the inventory exists before the founding, as in the client's mock).
- **The inventory's cap**: a plan's count stops at 4,095 (B2's open point 2), so a player who holds 4,095 copies of an offer
  still pays and the count stays (the client's mock has no cap). Raised by the audit; left as B2's default, for the owner.
- **`shop_offers(day) -> u32`** (view): the plans of any day's offers, drawn (the shop is predictable by design).

**The refusals' order** is the client's mock (`buyTile` in `packages/app/src/data/mock/ledger.ts`: `shop-closed`,
`not-a-slot`, `price-changed`, `bought`, `not-enough-cobbles`); the issue lists "a slot bought" before "a price that differs".
game-core's `rules/shop.ts` has no refusal function. Reported, not settled: the contract follows the client.

**Parity**: `contracts/fixtures/shop.json` (generated from game-core's `shopOffers`) holds the prices, the 19 plans'
rarities and the offers of 103 days (0 to 9, 20,400 to 20,489, 65,535, 1,000,000 and 2^29 - 1, the largest the purse's field
holds). Both sides read it: `paved::tests::shop` and game-core's `__tests__/shop-parity.test.ts`. No difference found.

### Proposal 1, decided by measure

z62 (`contracts/tests/gas.cairo`) measures the draw alone against one storage read, each in a loop of 10 (straight-line code
pays its gas before a measure starts): the draw costs **54,359** L2 gas in release (244,322 in the test profile), a read
**27,329** (35,980). The draw is dearer, so, as the issue asks, the day's first purchase stores the offers. Both variants of
`buy_tile` were built and measured on the same scenarios (release, the purse's field at [136, 168) for both, 2026-12-03):

| Scenario | Offers drawn each time | Offers stored by the day's first purchase |
|---|---:|---:|
| A purchase, the day's offers already stored (z60) | 521,796 | 503,250 (-18,546) |
| The day's first purchase (z60b) | 520,596 | 610,126 (+89,530) |

The stored variant comes out ahead from about 5 purchases a day across all players (each player can make 3); it adds one
storage diff a day (its L1 data gas is not in these figures). The audit's review of this choice: z62's assertion checks
only that the draw costs more than a read; the table above is what weighs the first purchase's write. z62 fails if the draw ever becomes the cheaper, so the choice is checked at each run.

### Gas and sizes

Gas (L2 gas, snforge 0.64.0, 2026-12-03; the ceilings are the test profile's measure + 5 %):

| Scenario | Test profile | Release | Ceiling |
|---|---:|---:|---:|
| z60, `buy_tile`, the day's offers stored (the purse and the inventory's page read and written) | 902,368 | 498,758 | 947,487 |
| z60b, `buy_tile`, the day's first purchase (the offers drawn and stored) | 1,190,400 | 605,724 | 1,249,920 |
| z61, the `shop_offers` view | 322,982 | 135,796 | 339,132 |
| z62, the draw alone (a storage read: 35,980 / 27,329) | 244,322 | 54,359 | 256,539 |

**The purse's field** is packed with every write of the purse. Two layouts were measured: `shop` above the Town Hall's byte
in the high half ([136, 168)) cost a read and a write +5,920 in release (z22, a grant) and a read +1,950 (z23); in the low
half ([96, 128), as built), with both halves split by divisions instead of masks, +3,654 and **-916** (release; test profile
+12,514 and -2,116). Every scenario that writes the purse moves by +11,294 to +12,694 in the test profile (z1, z2, z7 to
z11, z18, z22, z22b, z28, z33, z39, z42, z45 to z48, z52; z32 +22,588, two purses); z39 passed its ceiling and is reset to
measured + 5 % (678,752), as is the purse's packing test's budget (`e2e::cobbles_ledger`, 2,572,678). The chests' openings
moved with the layout of `Account`'s code, as section 9 notes (z53 -205,334, z54 -59,296, z55 +86,742; all under their
ceilings).

Sizes (`scripts/class-sizes.sh`, release CASM felts): `Account` 22,097 -> 25,262 (30.8 % of the 81,920 cap, far under the
73,728 line); `Missions` 36,766, as on main.

**How it was measured**: as sections 4 of `village-v2.md` and 9 above, on copies of the package (every source module, only the
test modules this change touches: `paved::tests::{chests, estate, ledger, setup, shop, xp_level}` and
`e2e::{cobbles_ledger, upgrades}`, 103 tests, peak RSS 7.3 GB; and the gas without the unit tests, 98 scenarios, against
`main` built the same way). The release run of the whole first copy passed the machine's 8 GB scope and was not used. The CI
runs the whole suite.
