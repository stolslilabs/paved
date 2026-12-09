# Public read-only interface

> Removed contracts (#1200): `Setup`, `Rewards`, `Daily`, `Tutorial` and `Lobby` no longer exist (`Setup` was split into `Account` and `Missions` (A4, #1182), `Rewards` went into `Account` (B3, #1187), `Daily` is `Challenge` since D-23, `Tutorial` left in D-21 (the tutorial is off chain), `Lobby`, a class declared and never deployed, left in D-24). Where this document names them, it describes those contracts as they were; the deployed set is `contracts-v2.md`, section 23.

> History note: `packages/app-web`, which this document names, was removed in P-70; see git history.

The views that `Challenge` (named `Daily` before D-23) and `Tutorial` expose so that a client can show a game, its board, the
characters of its player and the Daily tournaments without an indexer. Events give the lists ("my
games", history); views give the current state of one game or one tournament.

**Since D-21 a fresh network has no Tutorial**: the rows below that name `Tutorial`, its deck or `mode` `3` describe the
old Sepolia `Tutorial` only (legacy), and `Mode` `3` reads as `None` in the contracts.

This is a published interface. Its types (`contracts/src/views.cairo`) are plain structs built for
the client, not the storage structs: the storage will change in phase P5 (persistent structure
state, packing) and these views will not.

**Where the current state is.** The sections from "Breaking change D-18" on are a changelog, read as a stack: an earlier
row keeps the names and strings a later section renamed. The state as it stands is in three sections at the end: "The
events of `Challenge`, current", "What the constructors emit at deployment", "Current surface: `Economy`, `PavedToken`,
`Faucet`", and the two short notes after them (the price constant, `Collection.set_minters`).

**D-18 broke this interface once** (characters leave the game, built in D-18b): see "Breaking change D-18" at
the end. Where the sections before it mention characters (`role`, `spot`, `characters`, the counters of
`builder`), they describe the interface before D-18.

## Stability promise

- A view keeps its name, its arguments and the meaning of every field.
- A struct only grows at its end: a new field is appended after the last one. A field is never
  removed, reordered, renamed or given another meaning, and its type never changes.
- A new code of an enumerated field (`mode`, `status`, `plan`, `role`, `spot`, `orientation`) may be
  added; existing codes keep their meaning. A client treats a code it does not know as "unknown".
- The paging cap (`MAX_PAGE`) may only grow.
- A view never writes state and costs nothing to the write path: no storage is added or read by
  the write entry points for the views.
- **Exception, D-18:** the promise above is broken once, by "Breaking change D-18" below. It is
  accepted for Sepolia because mainnet is not launched. The promise holds again from the D-18
  release on.
- **Exception, D-20:** broken once more by "Breaking change D-20" below, for the same reason. The promise holds
  again from the D-20 release on.

A client that decodes by ABI (starknet.js, starknet.py) keeps working when fields are appended, as
long as it reads the ABI of the deployed class.

## Conventions

| Thing | Type | Meaning |
|---|---|---|
| `game_id` | `u32` | Id of a game, counted per contract from 1 (`Challenge` game 1 and `Tutorial` game 1 are two games). A Challenge game's token id in `Collection`, and since D-23 the source of its seed |
| `player_id` | `felt252` | Address of the player's account, as a felt |
| tile id | `u32` | Order of draw within the game, from 1. Tile 1 is the starter tile, placed at spawn. Each drawn tile is placed or discarded before the next is drawn, so the order of the placed tiles by id is their order of placement |
| `x`, `y` | `u32` | Board position; the starter tile is at (`CENTER`, `CENTER`), `CENTER = 0x7fffffff`; `y + 1` is north, `x + 1` is east. `0, 0` means "not on the board" |
| `mode` | `u8` | `1` Challenge (named Daily before D-23, same code); `3` Tutorial (legacy: the old Sepolia `Tutorial` only, `None` on a fresh network); `2` was Weekly. `2` and `3` are never given again |
| `plan` | `u8` | `Plan` code (`types/plan.cairo`); `0` means none |
| `orientation` | `u8` | `0` none (not placed), `1` north, `2` east, `3` south, `4` west |
| `role` | `u8` | `1` Lord, `2` Lady, `3` Adventurer, `4` Paladin, `5` Pilgrim, `6` Woodsman, `7` Herdsman (the last two since P4) Removed by D-18 |
| `spot` | `u8` | `0` none, `1` center, `2` north-west, `3` north, `4` north-east, `5` east, `6` south-east, `7` south, `8` south-west, `9` west Removed by D-18 |
| score, points | `u32` | Game points, no decimals |
| time | `u64` | Block timestamp, seconds |
| prize | `u256` | Amount of the entry token, in its base unit (18 decimals for the test token) |

## Missing data

- **A game that does not exist** (id 0, or above the last id given): `game`, `tiles`, `builder`,
  `initial_seed` and `characters` revert with `Game: does not exist`. A zeroed view would be indistinguishable from a
  real game in some fields (score 0, not over), so the views refuse it.
- **A player who is not the player of the game**: `builder` and `characters` revert with
  `View: not the game player`. Games are single-player; the player is the one who spawned it.
- **A tournament**: `tournament` never reverts. A day with no entry returns its id, its start and
  end times, and zero everywhere else. An id above `MAX_TOURNAMENT_ID = 213503982334600`
  (`(2^64 - 1) / 86400 - 1`, the last day whose end time fits in a `u64`) can never hold a
  tournament: it returns its id and zero everywhere else, `start_time` and `end_time` included.

## Views of `Challenge` and `Tutorial` (`IGameView`)

### `game(game_id: u32) -> GameView`

| # | Field | Type | Meaning |
|---|---|---|---|
| 1 | `id` | `u32` | `game_id` |
| 2 | `player_id` | `felt252` | The player of the game |
| 3 | `mode` | `u8` | Mode code (see conventions) |
| 4 | `seed` | `felt252` | Current seed of the game. It changes after every draw; tutorial games always draw the same deck |
| 5 | `score` | `u32` | Current score (the final score once `over`) |
| 6 | `over` | `bool` | The game has ended (last tile played, or surrender) |
| 7 | `tile_count` | `u32` | Tiles drawn so far, the starter tile included. It is the total that `tiles` pages over: ids `1..=tile_count` |
| 8 | `placed_count` | `u32` | Tiles on the board, the starter tile included |
| 9 | `discarded_count` | `u32` | Tiles discarded |
| 10 | `tile_id` | `u32` | Id of the tile to place now; `0` when there is none (the game is over) |
| 11 | `plan` | `u8` | Plan of the tile to place now; `0` when there is none |
| 12 | `remaining_count` | `u32` | Tiles still to draw after the tile to place now; `0` when the game is over |
| 13 | `deck_size` | `u32` | Tiles in a full game of this mode, the starter tile included (Daily 38, Tutorial 10) |
| 14 | `start_time` | `u64` | Time of the spawn |
| 15 | `end_time` | `u64` | Time of the end of the game when it ended in the day it started; `0` otherwise (game not over, ended after its day closed). Always `0` for a Tutorial game, even when it is over: no day, so no end time |
| 16 | `day_id` | `u64` | The day the game counted for (`timestamp / 86400`), set when the game ends in the day it started; `0` otherwise. `0` while a Daily game runs, set at game over, and still `0` for a Daily game over after its day closed. Always `0` for a Tutorial game: it belongs to no day. Named `tournament_id` before D-20 (same position, type and values) |
| 17 | `expires_at` | `u64` | `start_time + 86400` (S1): from this second on, `build` and `discard` revert `'Game: expired'`; `surrender` stays open. The same second as `Economy`'s expiry (`terms.time + 86400`). Fixed for the life of the game, over or not. Appended by S1 |

`tile_count = placed_count + discarded_count + (1 if a tile is held, else 0)`. A game abandoned by
`surrender` keeps the tile that was in hand: it is in `tile_count` but neither placed nor
discarded, and `tile_id` is `0`.

### `tiles(game_id: u32, from: u32, count: u32) -> Array<TileView>`

Pages over the tiles of the game in id order. `from` is a zero-based offset: the page holds the
tiles with ids `from + 1` to `from + n`, where `n = min(count, MAX_PAGE, tile_count - from)`.

- `from >= tile_count`, or `count = 0`: an empty array (no revert).
- `count` above `MAX_PAGE = 64` is read as 64. A Daily game has at most 38 tiles, so one call
  `tiles(game_id, 0, 64)` returns a whole game.
- A client pages with `from += page.len()` until a page comes back shorter than the count it asked.

`TileView`:

| # | Field | Type | Meaning |
|---|---|---|---|
| 1 | `id` | `u32` | Tile id (order of draw) |
| 2 | `status` | `u8` | `1` placed, `2` discarded, `3` held: drawn, neither placed nor discarded (the tile to place now, or the tile in hand at a surrender) |
| 3 | `plan` | `u8` | Plan of the tile |
| 4 | `orientation` | `u8` | Orientation; `0` unless placed |
| 5 | `x` | `u32` | Position; `0` unless placed |
| 6 | `y` | `u32` | Position; `0` unless placed |

The draw order is a promise (S1, for the client's next-tile prediction): `tiles` lists every drawn
tile, ids `1..=tile_count` in the order they were drawn, with its status. A discarded tile reads
`x = y = 0` here, but its reseed hashed the position it was drawn with, `(CENTER, CENTER)`
(`docs/architecture/client-spec-core.md`, section 3).

### `initial_seed(game_id: u32) -> felt252`

**Since #645 (D-30)**, a game spawned on the VRF stores its seed and never changes it: `initial_seed` reads it, the
random of the spawn's VRF draw (for a game moved to the VRF by its first move after the upgrade, its seed at that move).
It still gives the deck (G1's walk), but no longer the draws: they come from the VRF, one per move, and the client reads
them from the chain (`draw`, below, and the `Queued` events). What follows holds for the games spawned before #645.

The seed the game started with, before the deck's withdrawal and the first draw (S1): its token's
seed, `Poseidon(0, Challenge, game_id)` (`TokenSeed`, D-23), right for every game. With `tiles`, what a
client replays to compute the next draw locally (`client-spec-core.md`, section 3), for every game spawned
by a class from G1 (78ab2ab0) on: the only games a network gets under D-27 (one fresh Sepolia deployment, no
upgrade of the pre-G1 class live there). A game spawned by a pre-G1 class built its deck with the old walk
(`tests::legacy_g1::tiles_before_g1`): if a class were ever upgraded over such games, the client's open-time
check against `game()` fails for them, and it falls back to no prediction. Reverts `Game: does not exist`
for no game.

### `builder(game_id: u32, player_id: felt252) -> BuilderView`

| # | Field | Type | Meaning |
|---|---|---|---|
| 1 | `game_id` | `u32` | `game_id` |
| 2 | `player_id` | `felt252` | `player_id` |
| 3 | `tile_id` | `u32` | Tile in hand: the tile to place now; `0` when there is none. After a surrender it is the tile that was in hand (`status` 3 in `tiles`), unlike `GameView.tile_id` |
| 4 | `plan` | `u8` | Plan of the tile in hand; `0` when there is none |
| 5 | `placed_count` | `u8` | Characters on the board |
| 6 | `available_count` | `u8` | Characters still to place (`7 - placed_count`; `5 - placed_count` before P4) |

A character placed on a structure comes back to the player when the structure is solved, so
`available_count` can grow again.

### `characters(game_id: u32, player_id: felt252) -> Array<CharacterView>`

Always seven entries, one per role, in role order (Lord, Lady, Adventurer, Paladin, Pilgrim, Woodsman,
Herdsman). Before P4 there were five: the first five entries are unchanged, the two roles of P4 are
appended.

| # | Field | Type | Meaning |
|---|---|---|---|
| 1 | `role` | `u8` | Role code |
| 2 | `placed` | `bool` | The character is on the board |
| 3 | `tile_id` | `u32` | Tile it stands on; `0` unless placed |
| 4 | `x` | `u32` | Position of that tile; `0` unless placed |
| 5 | `y` | `u32` | Position of that tile; `0` unless placed |
| 6 | `spot` | `u8` | Spot on that tile; `0` unless placed |

## Views of `Challenge` only (`IChallengeView`)

`ITournamentView` before D-20; the `tournament(id)` view and its `TournamentView` left with the prize (D-20).

### `current_day() -> u64`

The day of the current block time: `block_timestamp / 86400`. One day per UTC day. `current_tournament_id()` before
D-20 (same value; a new selector, since a selector is the name's hash).

### `entry_price() -> PriceView`

What `spawn` pulls from the player: the ERC20 and the amount. It is read from the same source as
`spawn` (the token the contract was deployed with, and the price of the mode), so the two cannot
diverge. `Economy` checks the price against `BASE_PRICE`, which is built from the same constant, so `spawn` and `Economy`
cannot disagree either ("One constant sets the price of a stake unit", at the end).

| # | Field | Type | Meaning |
|---|---|---|---|
| 1 | `token` | `ContractAddress` | The ERC20 that `spawn` pulls the entry price from (the player approves the `Challenge` contract on it) |
| 2 | `amount` | `u256` | The price of one stake unit, in the base unit of the token: 2,000,000 (2 USDC, 6 decimals). `spawn(stake, ..)` pulls `stake x amount` |

## The spawn pause of `Challenge` (`IChallengeGuardian`, G4)

The emergency stop of new purchases (`upgrade-owner.md`, section 3). A guardian, set by the owner, may pause `spawn`;
only the owner unpauses. Nothing else pauses: `build`, `discard`, `surrender`, the game-over report to `Setup`,
`Economy.record` and `Economy.settle` work while paused, so every game already bought can end and be paid.

| Entry point or view | Who | What |
|---|---|---|
| `set_guardian(guardian: ContractAddress)` | owner | sets the guardian; zero means no guardian. Emits `GuardianSet { guardian }` (every call). Others revert `'Ownable: caller is not owner'` |
| `pause_spawn()` | the guardian (non-zero) or the owner | pauses `spawn`. Emits `SpawnPaused { by }` (the caller) when it pauses; while already paused it does nothing (no revert, no event). Others revert `'Challenge: not guardian'` |
| `unpause_spawn()` | owner | unpauses `spawn`. Emits `SpawnUnpaused` when it unpauses; while not paused it does nothing. Others, the guardian included, revert `'Ownable: caller is not owner'` |
| `guardian() -> ContractAddress` | anyone | the guardian, zero if none |
| `spawn_paused() -> bool` | anyone | whether `spawn` is paused |

While paused, `spawn` reverts with `'Challenge: spawn paused'` before any call or transfer: no game, no purchase, no
token. A client reads `spawn_paused()` to disable its "play" button and say why, and follows `SpawnPaused` and
`SpawnUnpaused` to refresh. The three events have no keyed field:

| Event | `keys` | `data` |
|---|---|---|
| `GuardianSet` | `[selector("GuardianSet")]` | `[guardian]` |
| `SpawnPaused` | `[selector("SpawnPaused")]` | `[by]` |
| `SpawnUnpaused` | `[selector("SpawnUnpaused")]` | `[]` |

A fresh deployment has no guardian and is not paused; so is a `Challenge` upgraded in place to this class (both
storage slots read zero).

## The VRF draws of `Challenge` (`IChallengeDraw`, #645)

Since #645 (D-30, `challenge-vrf.md`) every random of a Challenge game comes from Cartridge's VRF provider (the devnet
mock on devnet), one draw per transaction: the spawn's random gives the seed (the deck) and the first three tiles, and
each `build` or `discard` that leaves a tile to queue draws one, two tiles ahead. The game holds the tile in hand and the
next two (`next`, `after`).

| Entry point or view | Who | What |
|---|---|---|
| `set_vrf_provider(provider: ContractAddress)` | owner | sets the provider; zero reverts `'VRF: provider is zero'`. Emits `VrfProviderSet { provider }`. Others revert `'Ownable: caller is not owner'` |
| `vrf_provider() -> ContractAddress` | anyone | the provider, zero until set (a spawn or a drawing move then reverts `'VRF: no provider'`) |
| `draw(game_id: u32) -> DrawView` | anyone | the queue of a game and what its next `build` or `discard` draws. Reverts `Game: does not exist` for no game |
| `spawn_salt(player: ContractAddress) -> felt252` | anyone | the salt the player's next spawn draws with: `draw_salt('CHALLENGE_SPAWN', player, spawn count)` |

`DrawView`, serialized in this order:

| # | Field | Type | Meaning |
|---|---|---|---|
| 0 | `game_id` | `u32` | the game |
| 1 | `next` | `u8` | the plan of tile `tile_id + 1` (0: none, at the deck's end) |
| 2 | `after` | `u8` | the plan of tile `tile_id + 2` (0: none) |
| 3 | `tiles` | `u128` | the deck bitmap: a set bit is out of the deck (left out by the deck's walk, the starter, or drawn, the queue included); the clear bits under the deck's 72 are the tiles still to draw. 0 once the deck's last tile is drawn |
| 4 | `vrf` | `bool` | the game draws from the VRF (always, once it has moved under this class) |
| 5 | `draws` | `bool` | the next `build` or `discard` of the game's player draws (false when the move ends the game, leaves no tile to queue, or cannot be played) |
| 6 | `salt` | `felt252` | the salt of that draw, `draw_salt('CHALLENGE', game_id, the queued tile's id)`; 0 if none |

**The multicall.** A call that draws puts the provider's `request_random(Challenge, Source::Salt(salt))` first
(`withVrfRequest` in `@paved/chain`): `spawn` and `spawn_free` always, with `spawn_salt(player)`; `build` and `discard`
when `draw(game_id).draws`, with its `salt`; `surrender` never. A call that requests and does not draw reverts in
Cartridge's `assert_consumed`; one that draws without a request reverts `NOT_FULFILLED`. The draw is the transaction's
first consume (`'VRF: not first consume'`), and a second draw in a transaction reverts `'VRF: one draw per tx'`.

**The event.** Each tile that enters the queue emits `Queued { game_id, tile_id, plan }`: `tile_id` is the id the tile
takes in the hand. A spawn emits three (tiles 2, 3 and 4), a drawing move one (tile `tile_id + 2` after the move).

| Event | `keys` | `data` |
|---|---|---|
| `Queued` | `[selector("Queued"), game_id]` | `[tile_id, plan]` |
| `VrfProviderSet` | `[selector("VrfProviderSet")]` | `[provider]` |

## The errors of `Challenge.build`

`build(game_id, orientation, x, y)` checks `x` and `y` first, before any read or write:

| Error | When |
|---|---|
| `'Challenge: invalid position'` | `x` or `y` is `0` or `4294967295` (`u32::MAX`). Checked before everything else, so it also wins over `'Game: does not exist'` and the others below |
| `'Game: does not exist'`, `'Game: not yet started'`, `'Game: is over'`, `'Game: expired'` | the game is not there, has not started, is over, or is past `expires_at` |
| `'Builder: does not exist'` | the caller is not the player of the game |
| `'Tile: already exists'`, `'Tile: no neighbors'`, `'Tile: cannot place'` and the other board errors | the position is taken, has no neighbour, or the tile does not fit |

The rule is exact: a build reads the eight neighbours of `(x, y)`, so a position with a coordinate of `0` or `u32::MAX`
can never be built (its neighbour leaves `u32`), and every other position is left to the board's own checks. The board
has no other bound: `CENTER` (`0x7fffffff`) only marks where the starter tile lies. Before this check, such a call
reverted with a raw `u32_sub Overflow` (or `u32_add Overflow`). The ABI does not change: only the error is new.

## Events for lists

The views read one game; lists come from events. The player id is a key of the two events a list
needs, so a node can filter them (`starknet_getEvents` with `keys`):

| Event | Keys, in order | Data |
|---|---|---|
| `GameSpawned` | selector, `game_id`, `player_id` | `mode`, `day_id` (`0` for Tutorial), `start_time`, `price` |
| `GameOver` | selector, `game_id`, `player_id`, `day_id` | `mode`, `score` (final), `start_time`, `end_time` |

"My games": `GameSpawned` with keys `[[selector], [], [player_id]]`. "My finished games and their
scores": `GameOver` with the same filter. "Games of a day": `GameOver` with keys
`[[selector], [], [], [day_id]]` (`day_id` is `0` for a game that did not count, and
for every Tutorial game). A Tutorial game belongs to no day: its `GameSpawned` and its
`GameOver` carry `day_id = 0`. The field was `tournament_id` before D-20: same position, type and values.
The other events of `Challenge` are listed in "The events of `Challenge`, current" at the end (the table of
`native-storage.md` is history).

## How the views are read today

For the record, not part of the interface: the views are computed from the storage of
`native-storage.md`. The player of a game is `GameConfig.player_id`, recorded at spawn (so a game
with no build has one too). `placed_count = built + 1`, `discarded_count = discarded`, the tile to
place now is tile `tile_count` while the game is not over, and a tile is `held` when it is the
builder's `tile_id`, which is `GameState.held_tile` (kept by a surrender, 0 after the last tile).
`end_time` and `day_id` come from `GameEnd`. Phase P5 may compute them otherwise; the fields
keep their meaning.

## Changes since publication

Append only: each entry says what changed and why a client that follows the promise above keeps
working.

- **P4, Woodsman and Herdsman** (the forest roles of 2024 come back).
  - `role` has two new codes: `6` Woodsman, `7` Herdsman. A client that does not know them treats
    them as unknown roles.
  - `characters` returns seven entries instead of five: the two new roles are appended after
    Pilgrim, the first five entries are what they were.
  - `builder`: `available_count` counts against seven characters (`7 - placed_count`), and
    `placed_count` can reach 7. No field was added, moved or retyped.
  - `Daily.build(role, spot)` accepts the two new roles: `Role::Woodsman` on a forest or on a road,
    `Role::Herdsman` on a forest or on a city (the codes of the other roles and their permissions
    are unchanged). The ABI of `Daily` gains the two variants of `Role`; `Tutorial` does not take a
    role.
  - A forest scores like any structure through the `Scored` event, with `category` `FOREST`,
    `size` the number of tiles of the forest and `points` the points of one character (a Woodsman
    and a Herdsman of the same forest give two events). The event is also emitted when the points
    are 0 (a forest that closes next to no closed city for the Herdsman): the character comes back
    all the same. Forests are scored only when closed, see `native-storage.md`.

- **S1, Lobby library class** (P-26).
  - The constructors of `Daily` and `Tutorial` take a new last argument, `lobby_class: ClassHash`:
    `Daily(owner, account, token, lobby_class)` and `Tutorial(owner, account, lobby_class)`. The class is
    set at construction and cannot change.
  - Every function, view and event of both contracts is unchanged. A client does not call the Lobby and
    needs no ABI for it; `contracts/deployments/<network>.json` gains `classes.Lobby`, the class hash.

- **P8 E3, the economy wired** (`docs/architecture/economy.md`, "As built: E3").
  - `Daily.spawn()` becomes `Daily.spawn(stake: u8, referrer: ContractAddress, min_out: u256) -> u32`. The player
    approves `Daily` on USDC for `stake x entry_price().amount` (stake 1 to 10). `referrer` is a registered player
    other than the caller, or zero (any other is ignored). `min_out` is the least PAVED the burn's swap must buy:
    the pool's quote (`Economy.quote_swap(Economy.quote(stake).burn_quote)` on devnet) less the slippage. (Both
    rules changed afterwards. **Referrer, since D-25 E and P-58**: it counts only if it is a non-zero address other than the
    payer, the Vault, the router, `Economy` and the game (`Challenge`); `Challenge` drops the payer, `Economy` and itself
    (`challenge.cairo:476-480`), `Economy.purchase` drops the payer, the Vault, the router, `Economy` and the game
    (`economy.cairo:668-673`), and a dropped referrer is ignored: no referral, the spawn goes on, `Purchased.referrer`
    and `referral` read 0. **`min_out`, since P-56**: it bounds the whole swap, the burn quote and the Vault's part
    together less any referral, not the burn's part alone; the swap itself must pay at least `min_out`
    (`economy.cairo` `swap`, `'Economy: swap below min_out'`), and the client takes it from
    `quote_swap(price - referral)`: see "`Economy`" under P-56 below.) A
    client that calls `spawn()` without arguments must change: this is the one breaking change, agreed in P-31.
  - `entry_price()` keeps its shape. `token` is USDC (`MockUSDC` on devnet, 6 decimals) and `amount` is the price of
    one stake unit (2,000,000), which is also `GameSpawned.price`.
  - The tournament's `prize` no longer grows with entries: it is sponsor-only, and `sponsor` works on a day with no
    game.
  - `Account` gains `set_economy(economy)` (owner, once) and the view `economy() -> ContractAddress`, and the
    event `EconomySet { economy }`, emitted once at deploy.
  - `Economy` (its own address in `contracts/deployments/<network>.json`) emits `Purchased` (keys `game_id`,
    `player_id`), `Recorded` (key `game_id`), `DayClosed` (key `day`) and `Settled` (keys `game_id`,
    `player_id`); its views are `quote`, `quote_swap`, `day`, `terms`, `config`, `ema`, `rate`, `pool`,
    `addresses`, `owner`, and `settle(game_ids)` is open to anyone from `(D + 2) x 86400`. (It now also has `router()`
    and, since P-56, `split_bps()`; the full current surface is under "Current surface: `Economy`, `PavedToken`,
    `Faucet`" at the end.)
    `contracts/abis/Economy.json` is its ABI. Every view and event of `Daily` and `Tutorial` keeps its fields.
  - P-37, P-37b: after a day nobody ranked in (nobody played, or every score 0), its sponsors take back what each put
    in. `Daily.claim(tournament_id, 0)` (rank 0) is a sponsor's reclaim, once, after the day is over; on a day with
    a ranked game it reverts, since rank 1 takes the shares of the empty ranks as before (the ranks' rewards are
    unchanged). New event, emitted from `Daily`'s address and declared in `contracts/abis/Lobby.json`: `Reclaimed`
    (keys `tournament_id`, `sponsor`; data `amount: u256`). The ABI of `Daily` is unchanged. The prize of a reclaimed
    day stays its historical total (`tournament(day).prize` does not go down); the `Reclaimed` events give what went
    back to each sponsor.
- **P8 E5b, the game NFT minted at spawn** (`docs/architecture/economy.md`, "As built: E5b").
  - `Account` gains `set_collection(collection)` (owner, once, non-zero), the view `collection() -> ContractAddress`
    and the event `CollectionSet { collection }`, as `set_economy`. `contracts/abis/Account.json` is regenerated.
  - `Daily.spawn(...)` and `Tutorial.spawn()` keep their signatures. Each now mints the game's token in `Collection`
    to the caller, in the same transaction: id `game_id` for Daily and `2^32 + game_id` for Tutorial, a plain mint
    with no receiver callback (the `Transfer` event with `from = 0`). While the `Account` has no collection the spawn
    reverts with `'Lobby: collection not set'` and leaves no game.
  - No entry point of `Daily`, `Tutorial` or `Lobby` takes a token id, and none calls `Collection.mint` on a caller's
    behalf.
  - `contracts/deployments/<network>.json` gains `contracts.Collection`.

- **U-1, upgradable contracts** (D-17, P-42, `docs/architecture/upgrades.md`).
  - `Daily`, `Tutorial`, `Account`, `Economy` and `Collection` expose OpenZeppelin's `IUpgradeable`:
    `upgrade(new_class_hash)`, owner only, emitting `Upgraded { class_hash }`. `Daily`, `Tutorial` and `Account`
    had an `upgrade(class_hash)` already, with the same selector and event; only the argument's name changes.
  - `Economy` and `Collection` gain the two-step ownership of the other three: `owner()` (unchanged selector and
    result), `pending_owner()`, `transfer_ownership(new_owner)`, `accept_ownership()`, and the events
    `OwnershipTransferStarted` and `OwnershipTransferred` (the latter emitted once by each constructor). Their
    owner-only setters revert with `Ownable: caller is not owner` instead of `Economy: not owner` and
    `Collection: not owner`.
  - `Daily` and `Tutorial` gain `set_lobby_class(class_hash)` (owner only) and the event
    `LobbyClassSet { class_hash }`. The constructors are unchanged.
  - A client that reads the views and sends the player calls keeps working. An indexer that refuses unknown
    selectors must know `LobbyClassSet` before the owner first calls `set_lobby_class`.

- **G4, the pause guardian on `Challenge.spawn`** (above, "The spawn pause of `Challenge`"; `upgrade-owner.md`,
  section 3).
  - `Challenge` gains three entry points, `set_guardian(guardian)` (owner), `pause_spawn()` (the guardian or the
    owner) and `unpause_spawn()` (owner), two views, `guardian()` and `spawn_paused()`, and three events,
    `GuardianSet { guardian }`, `SpawnPaused { by }` and `SpawnUnpaused`, under the new interface
    `paved::systems::challenge::IChallengeGuardian` (impl `ChallengeGuardianImpl`). `contracts/abis/Challenge.json`
    is regenerated.
  - `spawn` keeps its signature; while paused it reverts `'Challenge: spawn paused'` and leaves no game. Nothing else
    changes: a client that never reads the new views keeps working, and sees that revert only once the guardian
    pauses. An indexer that refuses unknown selectors must know the three events before the owner first calls
    `set_guardian`.

- **CHALLENGE-VRF, the Challenge on the VRF** (#645, D-30; above, "The VRF draws of `Challenge`").
  - `Challenge` gains `set_vrf_provider(provider)` (owner), the views `vrf_provider()`, `draw(game_id)` and
    `spawn_salt(player)`, and two events, `Queued { game_id, tile_id, plan }` (in `paved::events::Event`, so in `Story`'s
    ABI too, which never emits it) and `VrfProviderSet { provider }`. `contracts/abis/Challenge.json` and `Story.json`
    are regenerated. `GameView` and every other view keep their shape.
  - Every entry point keeps its signature, but `spawn`, `spawn_free`, and every `build` or `discard` that leaves a tile
    to queue, now draw from the VRF: on Cartridge's provider they revert unless the client requests the draw first. A
    client that predicted the next tile from the seed no longer can: it reads the queue (`draw`) and the `Queued`
    events. An indexer that refuses unknown selectors must know `Queued` and `VrfProviderSet`.

- **Cobbles v1, part 1** (P-61, `docs/architecture/cobbles-v1.md`; below, "Cobbles v1, part 1: `Setup` and `Challenge`").
  - `Setup` gains the interface `ISetupCobbles`: seven entry points and five views, and five events. `Challenge` gains
    `spawn_free() -> u32`. `contracts/abis/Setup.json` and `Challenge.json` are regenerated. No entry point changes
    signature and none is removed.
  - A free game's `GameSpawned.price` is 0 (a paid game's never is). Its game over emits `GameOver` as any game's, then
    reports achievement progress only: no `QuestProgressed`, and `Economy` emits nothing for it (no `Purchased`,
    `Recorded` or `Settled`).
  - An indexer that refuses unknown selectors must know the five new events of `Setup` before the contracts that emit them
    are indexed.

- **Cobbles v1, part 2** (P-61, `docs/architecture/cobbles-v1.md`; below, "Cobbles v1, part 2: packs (`Setup`) and `sell`
  (`Economy`)").
  - `Setup` gains the interface `ISetupPacks`: `set_pack`, `buy_pack` and the view `pack`, and the events `PackSet` and
    `PackBought`. `Economy` gains `sell`, `set_seller` and the view `seller` (in `IEconomy`), and the events `SellerSet` and
    `Sold`. `contracts/abis/Setup.json` and `Economy.json` are regenerated. No entry point changes signature and none is
    removed. `set_quest_cobbles` refuses two more cases (below).
  - An indexer that refuses unknown selectors must know `PackSet`, `PackBought`, `SellerSet` and `Sold` before the contracts
    that emit them are indexed.
- **Cobbles v1, part 3** (P-61, `docs/architecture/cobbles-v1.md`; below, "Cobbles v1, part 3: skins (`Setup`)").
  - `Setup` gains the interface `ISetupSkins`: `set_skin_price`, `buy_skin`, `set_skins` and the views `skin_price`, `skins`
    and `active_skins`, and the events `SkinPriced`, `SkinBought` and `SkinsActivated`. `contracts/abis/Setup.json` is regenerated;
    `Economy.json` is unchanged (`Economy.sell` gains an error, which is not in the ABI). No entry point changes signature and none is removed.
  - An indexer that refuses unknown selectors must know `SkinPriced`, `SkinBought` and `SkinsActivated` before the contracts
    that emit them are indexed.
- **Story mode** (#546, #548, `docs/architecture/story-mode.md`; not deployed yet).
  - A new contract, `Story` (`contracts/abis/Story.json`): `set_campaign`, `set_level` and `set_setup` (owner), `submit_run`
    (any account, for itself), the views `campaign`, `level`, `progress`, `stars`, `best_score` and `setup`, and the events
    `CampaignSet`, `LevelSet`, `RunSubmitted` and `SetupSet`, beside the engine's own (`Scored` of the replayed games).
  - `Setup` gains the interface `ISetupStory`, `credit_story` (an allowlisted reporter only), and `CobblesClaimed` a value
    of `kind`: 3, a star of a Story level (`id` `(campaign_id << 8) | level_id`, `period` the star, 1 to 3). No event is
    added to `Setup`, no entry point changes signature and none is removed. A client that reads `kind` as 1 or 2 only
    must accept 3; the indexer does since this change.
- **XP-LEVEL** (#641, `docs/architecture/xp-level.md`; below, "XP-LEVEL: the player's XP and level (`Setup`)").
  - `Setup` gains the interface `ISetupLevel`: `credit_xp` (an allowlisted reporter only; replaced by `ISpoils::grant` in #1185) and the view `player_level`, and the
    event `XpGained`. `report` and `credit_story` emit it too. **The `account` view changes shape**: `Account` gains a last
    field, `xp: u32`, so a client that decodes `Account` by its ABI must take the new ABI (`@paved/chain` does). No entry point
    changes signature and none is removed.
  - An indexer that refuses unknown selectors must know `XpGained` before the contracts that emit it are indexed: every game
    over emits one.
- **The village** (#640, `docs/architecture/village-territory.md`; not deployed yet).
  - A new contract, `Village` (`contracts/abis/Village.json`): `found`, `buy_parcel` and `demolish` (any account, for
    itself), `place` (the placers the owner allows), `set_setup`, `set_max_cells` and `set_placer` (owner), the views
    `village`, `cells`, `tiles`, `is_owned`, `parcel_price`, `parcel_level`, `next_demolition`, `max_cells`, `setup` and
    `is_placer`, and the events `VillageFounded`, `ParcelBought`, `TilePlaced`, `TileDemolished`, `SetupSet`,
    `MaxCellsSet` and `PlacerSet`, beside the engine's own (`Scored`). Its constructor takes `(owner, setup, max_cells)`.
  - `Setup` is unchanged: `Village` reads the level with `ISetupLevel::player_level` (#641) and pays with
    `ISetupSpend::spend_cobbles` (#639), as an allowlisted spender, with the reasons `'VILLAGE_PARCEL'` and
    `'VILLAGE_DEMOLISH'` (`CobblesSpent`, which the indexer already applies).
- **The avatar on chain** (#627, `docs/architecture/avatar-chain.md`; not deployed yet).
  - A new contract, `Avatar` (`contracts/abis/Avatar.json`): `set_parts`, `set_price_bounds`, `set_item`, `withdraw_item`
    and `set_setup` (owner), `buy_avatar_item` and `set_avatar` (any account, for itself), the views `avatar`, `owned`,
    `item`, `items`, `parts`, `price_bounds` and `setup`, and the events `PartsSet`, `PriceBoundsSet`, `AvatarItemListed`,
    `AvatarItemBought`, `AvatarSet` and `SetupSet`, beside `Ownable`'s and `Upgraded`. Its constructor takes `(owner, setup)`.
    A look is a `u128` in AVATAR-LOOK's format (#626 PR 1): the version in byte 0, one item id per part after it.
  - `Setup` is unchanged: `Avatar` pays with `ISetupSpend::spend_cobbles` (#639) as an allowlisted spender, with the reason
    `'AVATAR_ITEM'` (`CobblesSpent`, which the indexer already applies).
- **The player's name** (PLAYER-RENAME, `docs/architecture/avatar-chain.md`, section 9; not deployed yet).
  - `Avatar` gains a second interface, `IAvatarName`: `set_rename_price` (owner), `rename(name: ByteArray, max_cobbles)` (any
    account, for itself), the views `name` (a `ByteArray`), `renames`, `rename_price` and `name_owner(name: ByteArray)`, and the
    events `RenamePriceSet` and `Renamed` (`player_id` key; `name` a `ByteArray`, `cobbles`, `count`). Its storage is appended
    (P-42): an upgrade keeps every look and item.
  - A name is UTF-8 text of 3 to 15 characters, the letters and digits of any script with single spaces and hyphens between
    words, unique whatever its case. The first change is free, a later one costs the rename price in Cobbles, paid with
    `ISetupSpend::spend_cobbles` (reason `'RENAME'`, `CobblesSpent`). `Setup` is unchanged.

## Breaking change D-18

D-18 (`docs/programme/DECISIONS.md`) removes characters from the game; P-45 gives the details. **Built in
D-18b**: the lists below are the ABIs of the branch (`contracts/abis/Daily.json`, `Tutorial.json`, regenerated by
`scripts/abis.sh`). A client that follows the stability promise does not keep working: it must follow this list.
One more ABI changes than the plan said: `Account.json` declares the shared `paved::events::Event`, so its `Built`
loses `role` and `spot` too (`Account` never emits it). The other contracts' ABIs (`Lobby`, `Economy`,
`Collection`, the tokens and mocks) do not mention roles, spots or characters and are unchanged.

### `Daily` and `Tutorial`: functions

| Item | Before | After |
|---|---|---|
| `Daily.build` | `build(game_id: u32, orientation: Orientation, x: u32, y: u32, role: Role, spot: Spot)` (`systems/daily.cairo:223`) | `build(game_id: u32, orientation: Orientation, x: u32, y: u32)` |
| `Tutorial.build` | `build(game_id: u32)` (`systems/tutorial.cairo:142`) | unchanged; the scripted role and spot of each Tutorial move go (`Mode::parameters`, `types/mode.cairo:80`) |
| `characters(game_id, player_id) -> Array<CharacterView>` (both) | seven entries, one per role | **removed** |
| `builder(game_id, player_id) -> BuilderView` (both) | `BuilderView { game_id, player_id, tile_id, plan, placed_count: u8, available_count: u8 }` | `BuilderView { game_id, player_id, tile_id, plan }`; the two counters go, so the decoded layout changes |

Types that leave the ABI of `Daily`: the enums `Role` (`None`, `Lord`, `Lady`, `Adventurer`, `Paladin`,
`Pilgrim`, `Woodsman`, `Herdsman`) and `Spot` (`None`, `Center`, `NorthWest`, `North`, `NorthEast`,
`East`, `SouthEast`, `South`, `SouthWest`, `West`), and the struct `CharacterView { role, placed, tile_id,
x, y, spot }`. `GameView` and `TileView` do not mention characters and are unchanged. The character checks of `build` go with the arguments: `Builder: already placed`, the structure-idle check
(`Game: structure not idle`) and the role and category compatibility check. The other errors of `build` are
unchanged.

### Events

| Event | Before | After |
|---|---|---|
| `Built` | keys `game_id`; data `player_id, tile_id, plan, orientation, x, y, role, spot` (`events.cairo:126-137`) | data `player_id, tile_id, plan, orientation, x, y`: **`role` and `spot` go** (they are the only character placement; there is no other event) |
| `Scored` | keys `game_id`; data `player_id, category, size, points` | **layout unchanged**; no field names a role, a spot or a character. The meaning changes: one `Scored` per closed structure, whether or not a character stood on it; a forest gives one event (no longer one per Woodsman and Herdsman), with `category` FOREST, and its points are the roads plus the cities |
| `Discarded`, `GameSpawned`, `GameOver`, `PlayerCreated`, `Sponsored`, `Claimed` | | unchanged |

`Built` is emitted by `Daily` and `Tutorial` from the same struct, so both lose the two fields. The event
selector is the name's hash and does not change. Tile positions are not affected; `Tile.occupied_spot`
stays in storage as a dead field (`structure-state.md`, "D-18").

### 1. Tutorial

Yes, `Tutorial` changes, through the code it shares with `Daily`; its own functions keep their signatures.

- **Entry points.** `spawn()`, `discard(game_id)`, `surrender(game_id)` and `build(game_id)` keep their
  signatures (`systems/tutorial.cairo:142`; the ABI already has no `role` or `spot`). The scripted
  deck gives each move its orientation, position, role and spot (`Mode::parameters`, `types/mode.cairo:80`,
  read at `components/tutoriable.cairo:171`), and `build` places that character
  (`tutoriable.cairo:205-219`). After D-18 the role and spot of the script go, so a Tutorial move only
  builds the tile. Tutorial scores change like Daily's (structures score on closing).
- **Views.** `Tutorial` embeds the same `IGameView` as `Daily` (`systems/tutorial.cairo:155-190`, the
  `ViewsImpl` of `views.cairo`): `characters` is removed and `builder` changes as below.
- **Events.** `Tutorial` emits the same `paved::events` structs: `Built` loses `role` and `spot`
  (`tutoriable.cairo:188-198`), `Scored` is unchanged in layout.
- **Shared code.** `tutoriable` is a twin of `playable` (the build of `Daily`): both call
  `Game::assess`, `Structures` and `Store`, and both use `Builder::place` and the `Characters` word. The
  storage layout is `Daily`'s.

### 2. The builder view and the views that remain

`builder` **stays**, with fewer fields (built in D-18b): it still answers the tile in hand and the
"not the player of the game" revert, and a `characters` view cannot be kept without characters. As built: the
counters simply go (`placed_count` and `available_count` would be a constant 0 and 7), so the struct is shorter, not
padded. Every view that remains on `Daily` and `Tutorial` after D-18, fields in order:

| View | Contract | Status | Fields, in order (type) |
|---|---|---|---|
| `game(game_id: u32) -> GameView` | both | unchanged | `id` u32, `player_id` felt252, `mode` u8, `seed` felt252, `score` u32, `over` bool, `tile_count` u32, `placed_count` u32, `discarded_count` u32, `tile_id` u32, `plan` u8, `remaining_count` u32, `deck_size` u32, `start_time` u64, `end_time` u64, `tournament_id` u64 |
| `tiles(game_id: u32, from: u32, count: u32) -> Array<TileView>` | both | unchanged | `id` u32, `status` u8, `plan` u8, `orientation` u8, `x` u32, `y` u32 |
| `builder(game_id: u32, player_id: felt252) -> BuilderView` | both | **changed** | old: `game_id` u32, `player_id` felt252, `tile_id` u32, `plan` u8, `placed_count` u8, `available_count` u8. New: `game_id` u32, `player_id` felt252, `tile_id` u32, `plan` u8 |
| `characters(game_id, player_id) -> Array<CharacterView>` | both | **removed** | old: `role` u8, `placed` bool, `tile_id` u32, `x` u32, `y` u32, `spot` u8 |
| `tournament(id: u64) -> TournamentView` | `Daily` | unchanged | `id` u64, `start_time` u64, `end_time` u64, `over` bool, `prize` u256, `top1_player_id` felt252, `top1_score` u32, `top1_claimed` bool, `top2_player_id` felt252, `top2_score` u32, `top2_claimed` bool, `top3_player_id` felt252, `top3_score` u32, `top3_claimed` bool |
| `current_tournament_id() -> u64` | `Daily` | unchanged | `u64` |
| `entry_price() -> PriceView` | `Daily` | unchanged | `token` ContractAddress, `amount` u256 |

### 3. Quests

The Daily quests count `Scored` events through the tally of a finished game (`quests.cairo:63-93`). Today
`Scored` is emitted **per structure** for roads, cities and wonders (`assessment.cairo:41-52`, `:84-95`:
one event, every character of the structure recovered) and **per character** for forests (`forest.cairo:182-193`,
one `solve` per Woodsman or Herdsman, `count_forest` each time). After D-18 a forest gives one event and one
`count_forest` per closure, so task 4 (`FOREST_SCORED`) counts forest closures. Whether a forest with 0
points still emits: yes (D-18b, `structure/forest.cairo` `assess_forest`): `Scored` with category FOREST and
points 0, and one `count_forest`, because the unit is the closure. `docs/architecture/quests.md`, tasks 2, 4 and 5, say so. Tasks 2, 5 and 6 keep their definitions but count more, since a structure no longer needs a character to score; tasks 7 to 10 are unchanged.

### Scoring seen from a client

Points no longer depend on the player's choices: a road, a city, a forest and a wonder score when they
close (`structure-state.md`, "D-18: scoring without characters"). A structure still open at game over
scores nothing. A client has no role picker, no `characters` call and no available-character counter.

Games open when the upgrade is installed (Sepolia) are scored under the new rules from the upgrade on, and keep
what they scored before (`structure-state.md`, "As built: D-18"). Their `Built` events from before the upgrade keep
`role` and `spot`: an indexer decodes `Built` by the shape of its data.

## Planned change D-19

D-19 and P-47 (`docs/programme/DECISIONS.md`): a tile's owner is the player who places it, and a closed structure
scores for the owner with the most tiles in it (nobody on a tie). Built in D-19b; the design as built is in
`structure-state.md`, "As built: D-19". Read from the ABIs on main (`contracts/abis/Daily.json`, `Tutorial.json`)
and the code, and confirmed by D-19b: `scripts/abis.sh` shows no diff, `TileView` has no `owner` field, `Built` and
`Scored` keep their layouts. `Lobby`'s ABI does not change, but its class does: it writes tiles through the same
store, whose tile slot now carries the owner's seat, so its class hash goes from `0x0005889…45e3` to `0x075abca…dfa2`
and the D-19 upgrade needs a `set_lobby_class` (until D-24 removes the Lobby library).

**D-19 itself needs no ABI change.** In single player (Daily, Tutorial: the only modes) every tile is the game's
player's, so the winner of every structure is that player, and every view and event already says so:

| Item | Today | What D-19 does to it | Kind |
|---|---|---|---|
| `TileView` (`views.cairo:55-62`; `tiles`, `daily.cairo:283`, `tutorial.cairo:178`) | `id, status, plan, orientation, x, y` | nothing required: the owner of every tile is `GameView.player_id`. An `owner: felt252` field appended after `y` is optional | addition (new field at the end), not a break |
| `Built` (`events.cairo:43-52`) | keys `game_id`; data `player_id, tile_id, plan, orientation, x, y` | unchanged: `player_id` is the caller who builds, which is the tile's owner | none |
| `Scored` (`events.cairo:65-72`) | keys `game_id`; data `player_id, category, size, points` | unchanged in layout. `player_id` becomes the structure's winner, which is the game's player in single player; `size` stays the node count of the formula, not the majority's tile count | none |
| `GameView`, `BuilderView`, `GameOver`, the other events | | unchanged | none |
| `Lobby` (`Lobby.json`) | | ABI unchanged: `Lobby` does not score; it writes tiles with seat 0 (the game's player), so its class changes with the tile's packing, not its ABI | none |

What the multiplayer mode would add (each one decided with that mode, not by D-19):

- `TileView.owner: felt252`, appended after `y` (an addition): the client cannot otherwise colour a tile by its
  owner. A tile written before D-19, and the starter tile, read owner 0, which means the game's player in single
  player; a multiplayer mode needs its own value for a starter tile owned by nobody.
- `Scored` on a tie: `player_id` 0 and `points` 0, still emitted so that an indexer sees the closure (built by
  D-19b, unreachable in single player; the multiplayer mode confirms it). Same layout, a new meaning of `player_id`
  0: META's indexer must not credit it to a player.
- Per-player scores: `GameView.score` and `GameOver.score` are the game's one score (`GameState.score`). A
  multiplayer game needs a score per player: a new view (or fields appended to `GameView`) and a `GameOver` per
  player, or a new event. A new field appended to a struct is an addition; changing what `score` means would be a
  break.
- The players of a game (`GameView.player_id` is one player) and whose turn it is: new views or appended fields.

## Breaking change D-20

D-20 and P-48 (`docs/programme/DECISIONS.md`), with the PM's rulings of 2026-10-13: tournaments leave the code. The
daily prize goes (sponsoring, claiming, reclaiming, the `tournament` view), the on-chain ranking goes (task 9 is no
longer reported), and the day id is renamed `day_id`; the daily seed, the economy settlement and the daily leaderboard
(served by the indexer) stay. **Built by D-20b**: the lists below are the diff of `contracts/abis/*.json` regenerated
with `scripts/abis.sh` on the D-20b branch against main. The inventory is in `leaderboard.md`, "As built: D-20". D-20
reaches Sepolia with the fresh deployment of P-53, not as an upgrade (`upgrades.md`, "D-20 on Sepolia").

**Stability promise.** D-20 is a stated exception, as D-18 was: a view, two entry points, a struct and three events
leave the interface, and the day id's names change, which the promise above does not allow. It is accepted for the
same reason (mainnet is not launched; Sepolia only). The promise holds again from the D-20 release on.

### The renames (ruling 2)

Layouts, order and types unchanged; only the names change. A renamed event field keeps every selector and every
key and data position; a renamed function gets a new selector (the hash of its name), so a caller must use the new
name.

| Before (main) | After | Where |
|---|---|---|
| `GameSpawned.tournament_id: u64` (data, 2nd field) | `GameSpawned.day_id: u64` | `Daily`, `Tutorial`, `Account` ABIs (`paved::events::GameSpawned`) |
| `GameOver.tournament_id: u64` (3rd key) | `GameOver.day_id: u64` | `Daily`, `Tutorial`, `Account` ABIs (`paved::events::GameOver`) |
| `GameView.tournament_id: u64` (16th field) | `GameView.day_id: u64` | `Daily`, `Tutorial` ABIs (`paved::views::GameView`) |
| `current_tournament_id() -> u64` | `current_day() -> u64` (new selector) | `Daily` |
| interface `paved::views::ITournamentView`, impl `TournamentViewImpl` | `paved::views::IDailyView`, `DailyViewImpl` | `Daily` ABI only: no selector depends on it |

`entry_price() -> PriceView` stays, now under `IDailyView`.

### `Daily`: entry points and views

| Item | Before (main) | After |
|---|---|---|
| `claim(tournament_id: u64, rank: u8)` (`IDaily`) | rank 1 to 3: the reward; rank 0: a sponsor's reclaim of a day nobody ranked in (P-37b) | **removed** |
| `sponsor(amount: felt252)` (`IDaily`) | adds to the current day's prize | **removed** |
| `tournament(id: u64) -> TournamentView` (`ITournamentView`) | the prize, the claimed flags and the three ranks of a day | **removed** |
| `TournamentView` (struct) | `id` u64, `start_time` u64, `end_time` u64, `over` bool, `prize` u256, `top1_player_id` felt252, `top1_score` u32, `top1_claimed` bool, `top2_player_id` felt252, `top2_score` u32, `top2_claimed` bool, `top3_player_id` felt252, `top3_score` u32, `top3_claimed` bool | **removed** from the ABI with the view |
| `current_tournament_id() -> u64` | `block_timestamp / 86400` | **renamed** `current_day()` (above) |
| `entry_price() -> PriceView` | | unchanged |
| `spawn`, `discard`, `surrender`, `build`, `IDailyQuests`, `IGameView`, `IOwnable`, `upgrade`, `set_lobby_class` | | unchanged (`GameView`'s 16th field renamed) |

The errors of the prize leave with it: `Tournament: not found`, `not over`, `already claimed`, `invalid player`,
`nothing to claim`, `prize overflow`, `nothing to reclaim`, and `ERC20: refund failed`. `ERC20: pay failed` stays, from
`Lobby`'s purchase only (`PayableComponent::pay` raised it too, and went).

### `Tutorial` and `Account`

No entry point or view changes (they never had `claim`, `sponsor` or `tournament`). Their ABIs lose the events
`Sponsored` and `Claimed`, which they declared through `paved::events::Event` and never emitted, and the struct
`core::integer::u256`, which only `Claimed` used in them. `GameSpawned` and `GameOver` carry `day_id` (above), and so
does `Tutorial`'s `GameView`.

### `Lobby` (declared class, never deployed)

| Item | Before (main) | After |
|---|---|---|
| `ILobby.claim(tournament_id: u64, rank: u8)` | | **removed** |
| `ILobby.sponsor(amount: felt252)` | | **removed** |
| event `Reclaimed` (`Lobby::Event`) | | **removed** |
| the other `ILobby` functions, `ILobbyClass` | | unchanged |

On an existing deployment a new `Lobby` class is declared and set on `Daily` and `Tutorial` with `set_lobby_class`
(`LobbyClassSet` emitted); Sepolia gets it with the fresh deployment of P-53.
Superseded by D-24: the `Lobby` class ends and its cold paths go back into Challenge.

### Events

| Event | Emitted by | Before (main) | After |
|---|---|---|---|
| `Sponsored` | `Daily` | keys `tournament_id`; data `sponsor, amount` | **removed** from the ABIs of `Daily`, `Tutorial` and `Account`; a past event (below) |
| `Claimed` | `Daily` | keys `tournament_id`; data `player_id, rank, reward` | **removed**, as `Sponsored`; a past event |
| `Reclaimed` | `Daily`'s address (declared by `Lobby` only, so it was in `Lobby.json`, not in `Daily.json`) | keys `tournament_id, sponsor`; data `amount` | **removed** from `Lobby.json`; a past event |
| `GameSpawned` | `Daily`, `Tutorial` | keys `game_id, player_id`; data `mode, tournament_id, start_time, price` | layout and values unchanged; `tournament_id` renamed `day_id` |
| `GameOver` | `Daily`, `Tutorial` | keys `game_id, player_id, tournament_id`; data `mode, score, start_time, end_time` | layout and values unchanged; `tournament_id` renamed `day_id` |
| `AchievementProgressed` with `task_id` 9 (`WIN`) | `Daily` | at the game over of a game that took rank 1 of its day at that moment | **never emitted** from the D-20 upgrade on (ruling 1); task 9 stays defined, never reused |
| `PlayerCreated`, `Built`, `Discarded`, `Scored`, `LobbyClassSet`, the other quest and achievement events | | | unchanged |

`Vault`'s own `Claimed { account, amount }` (`economy/vault.cairo`, the stakers' USDC) is another event of another
contract and stays. Its selector is the same as the past `paved::events::Claimed`'s (the hash of the name): a reader
tells them apart by the emitting address.

### Past events: what an indexer replaying history must know

Emitted before the D-20 upgrade, from `Daily`'s address only, and never after it. An indexer that replays history
strictly (ruling 7) keeps knowing them and skips them. Their layouts, in felts (selector = `sn_keccak` of the name,
`u256` as two felts, low then high):

| Event | `keys` | `data` | Emitted by (main, before D-20) |
|---|---|---|---|
| `Sponsored` | `[selector("Sponsored"), tournament_id: u64]` | `[sponsor: ContractAddress, amount: felt252]` | `Daily.sponsor` (`hostable.cairo`) |
| `Claimed` | `[selector("Claimed"), tournament_id: u64]` | `[player_id: felt252, rank: u8, reward.low, reward.high]` | `Daily.claim`, rank 1 to 3 (`hostable.cairo`) |
| `Reclaimed` | `[selector("Reclaimed"), tournament_id: u64, sponsor: ContractAddress]` | `[amount.low, amount.high]` | `Daily.claim`, rank 0 (`lobby.cairo`) |

On Sepolia none of the three was ever emitted (`Daily` at `0x06a9...5ac8`, read on 2026-10-13 from block 0 to block
16,538,960; `leaderboard.md`, "As built: D-20"), so an indexer replaying Sepolia meets none of them.

### The day id in `GameSpawned`, `GameOver` and `GameView`

Same layout and values as before D-20, under the name `day_id`: the day id is `timestamp / 86400`
(`paved::day::day_id`, which was `TournamentImpl::compute_id`).

- `GameSpawned.day_id` (data, 2nd field): the day of the spawn for a Daily game, `0` for a Tutorial game.
- `GameOver.day_id` (3rd key): the day the game counted for, set when the game ends in the day it started; `0` for a
  game that ended after its day and for every Tutorial game.
- `GameView.day_id` (16th field) and `current_day()` carry it too.

The daily leaderboard groups on these keys (`indexer.md`, "What is derived") and keeps working: an indexer that
decodes by position is unaffected; one that decodes by name reads `day_id` from the D-20 classes on and
`tournament_id` before.

## Breaking change D-21

D-21, D-22 and P-49 (`docs/programme/DECISIONS.md`): the tutorial leaves the contracts; only a claim of its
achievement stays on chain, in the quest system of D-24. **Built by step D** (with D-24); the table is the ABI diff as
built (`contracts/abis/`). Inventory: `leaderboard.md`, "As built: D-21, the tutorial leaves the contracts". D-21 is a stated exception to the stability
promise, as D-18 and D-20 are.

| Item | Before (main) | After |
|---|---|---|
| `Tutorial` (`Tutorial.json`): `spawn() -> u32`, `discard(game_id)`, `surrender(game_id)`, `build(game_id)`, `IGameView`, `IOwnable`, `upgrade`, `set_lobby_class` | the scripted tutorial | **unused from the upgrade on, still deployed on Sepolia** (ruling 1); not deployed on a new network. Its source leaves the repository, and so does `contracts/abis/Tutorial.json` (in git at 38f1c959, for the history its events left). It stays callable on Sepolia with its current class (see "Open for the PM" below) |
| `Lobby.tutorial_discard(game_id)`, `tutorial_surrender(game_id)`, `tutorial_report()` (`lobby.cairo:34-39`) | | **removed** (and the whole class with D-24) |
| `Collection.tutorial() -> ContractAddress` | the Tutorial minter | **removed** (PM's addendum: the Tutorial NFT path). The slot stays, written by `set_minters` only and read by `token_uri` for Sepolia's Tutorial tokens |
| `Collection.set_minters(daily, tutorial)` | refuses a zero `tutorial` (`collection.cairo:324`) | accepts a zero `tutorial` (a new network has none; `deploy.sh` passes 0); with D-23 its first argument is `challenge` |
| `Daily` (Challenge), `Account` | | no entry point or view changes for D-21 |
| **New:** `Setup.claim_tutorial()` | | the player's claim of First Stone: idempotent (one flag per player), no check, no value. Emits `AchievementProgressed { #[key] player_id: felt252, #[key] task_id: u32 = 10, count: u32 = 1 }` from the `Setup` address, once per player (D-24 below) |

**Codes.** `mode` 3 (Tutorial) in `GameSpawned`, `GameOver` and `GameView`, and the token ids from `TUTORIAL_OFFSET`
(`0x100000000`) up, keep their meaning for what was emitted and minted before D-21, and are never given to anything
else (P-42, ruling 4). No other `mode` code changes meaning. A task 10 `AchievementProgressed` comes from `Tutorial`'s
address before D-21 and from `Setup` after.

**Open for the PM.** The Sepolia `Tutorial` keeps its class and its `lobby_class`, so it stays playable by anyone who
calls it, mints Tutorial tokens through `Collection` and emits task 10. Nothing in the contracts can switch it off
without upgrading it (its `set_lobby_class` refuses zero). Proposed: leave it (test network), and the indexer stops
following `Tutorial` from the upgrade block; an upgrade of `Tutorial` to a class that reverts everything is the
alternative if the PM wants it closed.

## Breaking change D-23

D-23 and P-50 (`docs/programme/DECISIONS.md`): `Daily` is renamed Challenge, and each game's seed comes from its token
id. **Built by D-23b**; the plan, the storage check and the seed are in `leaderboard.md`, "D-23: Daily becomes
Challenge (planned)", and "As built (D-23b)" below gives the ABI diff. A stated exception to the stability promise, as
D-18 is. The selectors of the entry points and of the events do not change (a selector is the function's or the
event's own name), only the contract, interface, impl, enum and file names do.

| Kind | Old | New |
|---|---|---|
| Contract | `Daily` (`paved::systems::daily::Daily`) | `Challenge` (`paved::systems::challenge::Challenge`) |
| ABI file | `contracts/abis/Daily.json` | `contracts/abis/Challenge.json` |
| Interface | `IDaily` | `IChallenge` |
| Interface | `IDailyQuests` | leaves for `Setup` (D-24) |
| Impl names in the ABI | `DailyImpl`, `DailyQuestsImpl` | `ChallengeImpl` (the quests impl leaves) |
| Event enum | `paved::systems::daily::Daily::Event` | `paved::systems::challenge::Challenge::Event`; its variants and their keys are unchanged |
| Enum `Mode` (in `Lobby.json`, the `spawn` argument) | `Daily` | `Challenge`: u8 code 1 and Serde index 1 unchanged; `Lobby` itself ends with D-24 |
| `mode` code 1 in `GameSpawned`, `GameOver`, `GameView` | "Daily" | "Challenge": same value, same meaning (the paid mode) |
| Collection view | `daily() -> ContractAddress` | `challenge() -> ContractAddress` |
| Collection argument | `set_minters(daily, tutorial)` | `set_minters(challenge, tutorial)` |
| Errors | `'Daily: account is zero'`, `'Daily: token is zero'`, `'Daily: lobby class is zero'` | `'Challenge: ...'`; the third goes with `lobby_class` (D-24) |
| Errors (quest definitions) | `'Daily: quest not on UTC day'`, `'Daily: task total is zero'`, `'Daily: task id repeated'` | the `Setup` contract's own (D-24) |
| Deployment key | `contracts.Daily` in `contracts/deployments/<network>.json` | `contracts.Challenge` |
| Views, events, structs of `paved::views` and `paved::events` | | none holds "Daily": unchanged names |

**`spawn`.** `Challenge.spawn(stake: u8, referrer: ContractAddress, min_out: u256) -> u32`: the signature of
`Daily.spawn` (`systems/daily.cairo:14-16`), unchanged. What changes is the game it creates: its seed is
Poseidon(salt, the Challenge contract's address, token id) instead of the day's seed (as built, with the PM's
addition of 2026-10-14), so `GameView.seed` (same field, same type) differs for every game,
and two games of one day no longer draw the same deck. The day id stays in `GameSpawned.day_id`,
`GameOver.day_id`, `GameView.day_id` and `current_day()` (renamed by D-20).

**What the indexer and the client must rename** (read only here): the key `contracts.Daily` (META:
`packages/indexer/src/deployment.ts:53`; CLIENT: `packages/chain/src/deployment.ts:45`), the ABI import
`contracts/abis/Daily.json` (`packages/chain/src/abis.ts:2`) and the contract names in `ContractName`
(`abis.ts:13`, `:41`), the calls addressed to `"Daily"` (`views.ts:185-193`, `economy/writer.ts:281`, `:390`), the
mode label (`views.ts:24`, `app-web/src/pages/Player.tsx:156`), and `Collection.daily()` if read. The key changes in
the Sepolia upgrade of D-19 to D-24; proposed: both read `Challenge` with a fallback to `Daily` before it.

### As built (D-23b)

`contracts/abis/Daily.json` is replaced by `Challenge.json` (`scripts/abis.sh`). Against `Daily.json` of main
(d62c6a37), the whole diff is:

| Item | `Daily.json` | `Challenge.json` |
|---|---|---|
| impls | `DailyImpl`, `DailySetupImpl`, `DailyViewImpl` | `ChallengeImpl`, `ChallengeSetupImpl`, `ChallengeViewImpl` |
| interfaces | `paved::systems::daily::IDaily`, `paved::systems::daily::IDailySetup`, `paved::views::IDailyView` | `paved::systems::challenge::IChallenge`, `paved::systems::challenge::IChallengeSetup`, `paved::views::IChallengeView` |
| event enum | `paved::systems::daily::Daily::Event` | `paved::systems::challenge::Challenge::Event` |
| event struct | `paved::systems::daily::SetupSet` | `paved::systems::challenge::SetupSet` (variant `SetupSet`: same selector and layout) |
| `PlayerCreated` | the struct `paved::events::PlayerCreated` and its variant | **removed** (below) |

Every function, its arguments and outputs, every other event and every struct is unchanged. `Collection.json`: the
view `daily()` is `challenge()` (a new selector), and the first argument of `set_minters` is named `challenge` (same
selector). No other ABI changes.

- **`Mode`**: `Mode::Challenge`, code 1 (`types/mode.cairo`); the felt is `'CHALLENGE'`; codes 2 and 3 still read as
  `None` (`paved::types::mode::tests::test_reserved_u8_into_mode`).
- **Errors**: `'Challenge: token is zero'`, `'Challenge: setup is zero'`, `'Challenge: economy not set'`,
  `'Challenge: collection not set'`.
- **Storage**: no field is renamed and no address moves. `Collection`'s field stays `daily`, at `sn_keccak("daily")`,
  and `challenge()` reads it (`tests::collection::test_collection_pins_the_challenge_minter_at_daily`,
  `tests::e2e::upgrades::test_upgrade_layout_pins_setup_and_economy_by_name`).
- **The seed**: `TokenSeed` (`seed.cairo`), Poseidon(salt, contract address, token id), the token id being the game
  id, the contract `Challenge`'s own address and the salt 0: a Challenge game's initial seed is Poseidon(0,
  `Challenge`'s address, game id), so each deployment has its own decks (PM, 2026-10-14; `TokenSeed { contract }`,
  set to `get_contract_address()` at spawn). Three inputs where the day seed had two: Poseidon pads the inputs by
  their count, so the two forms meet only through a Poseidon collision. `DailySeed` and `Mode::seed` are gone; the day id
  (`day_id`, `current_day()`, the economy's day) is unchanged. `GameView.seed` is still the current seed (moved on by
  the first draw at spawn).
- **`PlayerCreated`**: removed from `paved::events::Event`, so from `Challenge.json`. No game contract ever emitted it
  (`Account` did, until D-25 E). Removed once META's indexer (#349) stopped reading it from the ABI: the indexer knows
  the name as a past event and skips it.
- **Deployment key**: `scripts/deploy.sh` (devnet and the fresh path) writes `contracts.Challenge`, and
  `contracts/deployments/devnet.json` is regenerated so. `sepolia.json` keeps `contracts.Daily` until the fresh
  Sepolia deployment (F, P-53): the interim client and the pinned `--repoint` and `--d18` (06c024d) read it.

## Breaking change D-24

D-24 and P-51 (`docs/programme/DECISIONS.md`): `Lobby`'s cold paths go back into Challenge, and the quests and
achievements move to a new contract, **`Setup`** (the D-24 system, named Setup by D-25). **Built by step D**; the tables are the
ABI diff as built. Inventory and design: `leaderboard.md`, "As built: D-24, Lobby's cold paths and a quest system". A stated exception to the stability promise.

### What leaves Challenge (`Daily`) and `Lobby`

| Item | Before (main) | After |
|---|---|---|
| `IDailyQuests`: `define_quest(quest_id, schedule, tasks, conditions)`, `retire_quest(quest_id)`, `define_achievement(achievement_id, window, tasks, points)`, `retire_achievement(achievement_id)` (`systems/daily.cairo:28-46`) | on `Daily`, owner-only | **moved to `Setup`**, same signatures |
| `ILobbyClass.set_lobby_class(class_hash)`, event `LobbyClassSet { class_hash }` (`daily.cairo:265-275`, `:153`) | on `Daily` and `Tutorial` | **removed** from Challenge |
| Constructor of `Daily` | `(owner, account_address, token_address, lobby_class)` (`daily.cairo:159-165`) | `(owner, account_address, token_address, setup_address)` for a new deploy, `setup_address` non-zero (`'Challenge: setup is zero'`). Sepolia gets one fresh deployment (P-53), where the constructor sets it. A future in-place upgrade (D-17; mainnet later) sends `upgrade` and `set_setup` in one owner multicall, after `Setup` is deployed and allowlists `Daily`; until `set_setup` runs, a game over still ends and is recorded, with no progress reported |
| **New:** `IDailySetup.set_setup(setup: ContractAddress)`, `setup() -> ContractAddress`, event `SetupSet { setup }` | | the `Setup` a game over reports to: the owner sets it (never zero), anyone reads it |
| The quiver events in Challenge's ABI (`QuestDefined`, `QuestProgressed`, `QuestRetired`, `QuestCompleted`, `QuestClaimed`, `QuestReporterSet`, the `Achievement*` ones) | declared and emitted by `Daily` | **leave Challenge's ABI**: `Daily` keeps their storage, dead, without declaring the components; emitted by `Setup` only |
| Errors of the cold paths | `'Lobby: economy not set'`, `'Lobby: collection not set'` | `'Challenge: economy not set'`, `'Challenge: collection not set'`; `'ERC20: pay failed'` unchanged |
| `spawn`, `discard`, `surrender`, `build` | wrappers of a library call (`spawn`, `discard`, `surrender`), `build` in `Daily` | same signatures; the code runs in Challenge |
| The `Lobby` class (`Lobby.json`): `ILobby` (`spawn`, `claim`, `sponsor`, `discard`, `surrender`, `tutorial_*`, `report`, the four definitions), event `Reclaimed` | declared, never deployed, run by library call | **ends**: no Lobby class or contract until the multiplayer mode is planned (the name is reserved for it, P-51 (2)) |

### `Setup`: the ABI (as built)

| Entry point or view | Who | What |
|---|---|---|
| `constructor(owner: ContractAddress)` | deployer | |
| `report(player_id: felt252, quests: Span<TaskProgress>, achievements: Span<TaskProgress>)` | an allowlisted reporter (Challenge) | one call per game over; `TaskProgress { task_id: u32, count: u32 }` (quiver); emits one `QuestProgressed` per quest entry and one `AchievementProgressed` per achievement entry. Reverts `'Quest: not reporter'` for any other caller |
| `set_reporter(reporter: ContractAddress, allowed: bool)` | owner | emits `QuestReporterSet` and `AchievementReporterSet` |
| `claim_tutorial()` | any player | idempotent; the first call emits `AchievementProgressed { player_id: caller, task_id: 10, count: 1 }` |
| `define_quest`, `retire_quest`, `define_achievement`, `retire_achievement` | owner | as on `Daily` before, same signatures and checks; the messages are `'Setup: quest not on UTC day'`, `'Setup: task total is zero'`, `'Setup: task id repeated'` |
| `is_reporter(reporter: ContractAddress) -> bool`, `tutorial_claimed(player_id: felt252) -> bool` | anyone | views (the client shows whether First Stone was claimed) |
| `IOwnable` (`owner`, `pending_owner`, `transfer_ownership`, `accept_ownership`), `upgrade(new_class_hash)` | owner | as the other contracts (P-42) |

Events of `Setup`, with quiver 0.2.0's layouts (unchanged from those `Daily` emits today): `QuestDefined { #[key]
quest_id, schedule, tasks, conditions }`, `QuestProgressed { #[key] player_id, #[key] task_id, count }`, `QuestRetired
{ #[key] quest_id }`, `AchievementDefined { #[key] achievement_id, window, tasks, points }`, `AchievementProgressed
{ #[key] player_id, #[key] task_id, count }`, `AchievementRetired { #[key] achievement_id }`, `QuestReporterSet
{ #[key] reporter, allowed }`, `AchievementReporterSet { #[key] reporter, allowed }`, and `QuestCompleted { #[key]
player_id, #[key] quest_id, interval_id }` and `QuestClaimed` (the same layout), which `Setup.json` declares and Paved's
quests (event mode) never emit: declared, not emitted (`indexer.md`, "Not indexed in v1" and its `IGNORED` list;
`leaderboard.md:859`); plus `Upgraded` and the ownership
events. The indexer follows them from `Setup`'s deployment block; the ones `Daily` and `Tutorial` emitted before stay
history (not migrated, P-51 (5)).

## Breaking change D-25 (E)

D-25, P-52 and P-53 (`docs/programme/DECISIONS.md`), step E: `Account` leaves the systems, a player's identity is
the wallet address, and `Setup` holds the wiring (P-53 ruling 2: the single registry, read through one view per call).
**Built by step E**; the tables are the ABI diff as built (`contracts/abis/`). A stated exception to the stability
promise. Sepolia gets one fresh deployment (P-53, step F), so no deployed contract is upgraded across this change.

### `Account` (`Account.json`): removed

| Item | Before (main, aff59e06) | After |
|---|---|---|
| `IAccount.create(name: felt252, master: ContractAddress)`, `player(id: felt252) -> Player { id, name, master }` | registration and its view | **removed**: no registration; a player is any address (`get_caller_address()` as a felt, which it already was) |
| `IAccount.set_economy`, `economy()`, `set_collection`, `collection()`, events `EconomySet { economy }`, `CollectionSet { collection }` | the wiring, owner, once, non-zero | **moved to `Setup`** (below), same events, same names and fields |
| `IOwnable`, `upgrade`, the constructor `(owner)` | | removed with the contract |
| `Account.json` | in `contracts/abis/`, written by `scripts/abis.sh` | **removed** (history: `git show aff59e06:contracts/abis/Account.json`). The mock `MockAccount` (`contracts/src/mocks/account.cairo`) serves one test and has no ABI file: no tool needs one |

### `Daily` (`Daily.json`)

| Item | Before (main) | After |
|---|---|---|
| Constructor | `(owner, account_address, token_address, setup_address)` | **`(owner, token_address, setup_address)`**: `account_address` and `'Daily: account is zero'` are gone |
| `spawn(stake, referrer, min_out)` | the caller had to be registered in `Account` (`'Player: Does not exist'`); the referrer counted if registered and not the payer | same signature. **Any account may play.** The referrer counts if it is **a non-zero address other than the payer, `Economy`, `Challenge`, the Vault and the router** (any of those, or zero: no referral, the spawn goes on; the last two are checked by `Economy.purchase` since P-58, and the router is read at each purchase, so `set_router` moves it). The wiring is read from `Setup` in one call |
| `spawn` with no wiring | `'Daily: economy not set'`, `'Daily: collection not set'` (read from `Account`) | the same two errors, read from `Setup.wiring()`. A zero `setup` slot (an in-place upgrade before `set_setup`) reverts `'Challenge: setup is zero'` and leaves no game |
| A game over (`build`, `discard`, `surrender` that ends the game) | reported to `Setup` if `setup` is set, then `Economy.record` (economy read from `Account`) | reported to `Setup`, then `Economy.record` with the economy read from `Setup.wiring()` (a game over checks only the economy; a spawn checks both). With a zero `setup` slot the move **reverts** (`'Challenge: setup is zero'`): the economy is out of reach, so the game stays live until the owner sets the `Setup` (step D ended it unreported) |
| Event `PlayerCreated { #[key] player_id, name, master }` | in `Daily.json` (the shared `paved::events::Event`), emitted by `Account` only | **emitted by nothing deployed**: a past event (below). It stays declared in `Daily.json`, as it always was (never emitted by a game contract), because the indexer's tests read it from there; it leaves the ABI with META's indexer change |
| `GameSpawned`, `Built`, `Discarded`, `Scored`, `GameOver`, `SetupSet` | | unchanged; `player_id` is the address felt, as before |

### `Setup` (`Setup.json`): the wiring

| Entry point or view | Who | What |
|---|---|---|
| `set_economy(economy: ContractAddress)` | owner | once, non-zero: `'Setup: economy already set'`, `'Setup: economy is zero'`; emits `EconomySet { economy }` |
| `set_collection(collection: ContractAddress)` | owner | once, non-zero: `'Setup: collection already set'`, `'Setup: collection is zero'`; emits `CollectionSet { collection }` |
| `wiring() -> Wiring { economy: ContractAddress, collection: ContractAddress }` | anyone | both addresses in one call, each zero until set; `Daily` reads it at spawn and at game over |

`EconomySet` and `CollectionSet` keep `Account`'s names and fields, so their selectors and layouts are those an indexer
already decodes; only the emitter changes (`Setup`'s address). Everything else of `Setup` is as in "Breaking change
D-24".

### Past events: `PlayerCreated`

Emitted by `Account.create` before step E, from `Account`'s address only, and by nothing deployed after it. An indexer
replaying history keeps knowing it and skips it, as for the D-20 prize events.

| Event | `keys` | `data` | Emitted by (main, before E) |
|---|---|---|---|
| `PlayerCreated` | `[selector("PlayerCreated"), player_id: felt252]` | `[name: felt252, master: felt252]` | `Account.create` (`components/manageable.cairo`) |

On Sepolia it was emitted by the deployed `Account` of 06c024d; the fresh deployment (step F) has no `Account`, so an
indexer of the new deployment meets none. Names come from the Controller (the Cartridge username), off chain.

## Breaking change D-31: the margin paid in USDC, claimable by the vPAVED holders (as Nums' Vault)

Design: `docs/architecture/vault-share.md`, addendum 2. The P-56 section below holds but for what this one changes.

### `Vault` (`Vault.json`)

Constructor `(owner, paved, usdc, exit_fee)`: `usdc` is the reward token (not zero, `'Vault: zero address'`). No dead
shares: the owner's deposit after the deployment is the first, at 1:1.

| Entry point | Who | What |
|---|---|---|
| `pay(amount: u256)` | anyone (approve USDC first); `Economy` at every purchase and sale | pulls `amount` USDC and shares it among the holders of now by a per-share index; with no share, it waits (`reward_waiting`) for the next payment; 0 does nothing; never paused. Emits `Paid` |
| `claim() -> u256` | a holder | pays the caller all its claimable USDC. `'Vault: nothing to claim'`, `'Vault: paused'`, `'Vault: closed'`. Emits `Claimed` |
| `collect(holder) -> u256` | owner | pays a contract holder's claimable USDC to the owner; `'Vault: holder is an account'` when `holder` answers `supports_interface(ISRC6_ID)` true (a holder without SRC5 makes the call revert), `'Vault: zero address'`, `'Vault: nothing to claim'`. Emits `Collected` |
| `pause()`, `unpause()` | owner | stop or restart deposits, mints, withdraws, redeems and claims (`'Vault: paused'`, `'Vault: not paused'`). Emit `Paused`, `Unpaused` |
| `close()`, `open()` | owner | stop or restart withdraws, redeems and claims; deposits go on (`'Vault: closed'`, `'Vault: open'`). Emit `Closed`, `Opened` |
| `claimable_of(account)`, `claimed_of(account)`, `earned_of(account)` | view | USDC base units: claimable now; paid out of the position so far (claims and collects); their sum |
| `reward_token()`, `reward_index()`, `total_paid()`, `total_claimed()`, `reward_waiting()`, `is_paused()`, `is_open()` | view | the reward's state |

A transfer, a mint or a burn of vPAVED settles both sides first, so shares carry no USDC: what they earned stays with
the account that held them. Events of the Vault's address, new: `Paid { #[key] payer, amount, index }`,
`Claimed { #[key] account, amount }`, `Collected { #[key] holder, recipient, amount }`, `Paused`, `Unpaused`,
`Opened`, `Closed` (each `{ account }`).

### `Economy` (`Economy.json`)

| | P-56 | D-31 |
|---|---|---|
| `purchase`, `sell` | one swap of the burn quote and the Vault's part, the PAVED split by input | one swap of the burn quote only, filled whole, all of its PAVED burned; then all of `Economy`'s USDC (the margin, any USDC sent to it, the router's strays) approved to the Vault and paid with `Vault.pay`. `min_out` bounds the burn quote's swap: the client takes it from `quote_swap(burn_quote)` |
| `Quote.min_out_hint` | 99 % of `price - referral` at the guard's rate | 99 % of `burn_quote` at the guard's rate |
| Events `Purchased`, `Sold` | `vault_paved` the PAVED sent to the Vault | the same layout (19 and 15 data felts); `vault_paved` always 0; `margin` the USDC paid to the Vault |

## Breaking change P-56 (V1b): vPAVED, the margin as PAVED, the split

P-56 (`docs/architecture/vault-share.md`, addendum; `economy.md` section 4, "As built: V1b"). Sepolia starts from zero
(D-27), so no client or indexer meets the old layouts and the new ones in one history.

### `Vault` (`Vault.json`): vPAVED

The Vault is now an ERC4626 share over PAVED, "Vault PAVED" / `vPAVED`, 18 decimals. Its constructor is
`(owner, paved, exit_fee)` (`vault.cairo:182-184`; the ABI names the argument `exit_fee`, in basis points), and the deploy passes 500.

| Entry point or view | Who | What |
|---|---|---|
| `deposit(assets, receiver) -> shares` | anyone (approve PAVED first) | mints `assets x (S + 1) / (A + 1)` shares, rounded down; `'Vault: zero shares'` when that is 0 |
| `mint(shares, receiver) -> assets` | anyone | pulls `shares x (A + 1) / (S + 1)` PAVED, rounded up |
| `withdraw(assets, receiver, owner) -> shares` | the owner of the shares, or an approved spender | sends exactly `assets`; burns the shares of `assets` plus the exit fee (`assets x fee`), rounded up |
| `redeem(shares, receiver, owner) -> assets` | the same | burns exactly `shares`; sends their PAVED less the fee (`v x fee / (1 + fee)`), rounded down |
| `asset`, `total_assets`, `convert_to_shares`, `convert_to_assets`, `max_deposit`, `max_mint`, `max_withdraw`, `max_redeem`, `preview_*` | anyone | OpenZeppelin's ERC4626 views; the previews include the fee, `max_withdraw` is `preview_redeem(balance)` |
| `name`, `symbol`, `decimals`, `total_supply`, `balance_of`, `allowance`, `transfer`, `transfer_from`, `approve`, `totalSupply`, `balanceOf`, `transferFrom` | anyone | the share, a plain ERC20 |
| `get_votes`, `get_past_votes`, `get_past_total_supply`, `delegates`, `delegate`, `delegate_by_sig`, `clock`, `CLOCK_MODE`, `nonces` | anyone | votes on vPAVED: units count once delegated (the client's "delegate to myself"); a timestamp clock; `delegate_by_sig` signs the SNIP-12 `Delegation` against `'vPAVED'`, version `'1'` |
| `exit_fee() -> u16` | anyone | bps of the PAVED that leaves (500 at launch) |
| `set_exit_fee(fee: u16)` | owner | 0 to 1,000: `'Vault: fee too high'`; emits `ExitFeeSet { previous, fee }` |
| `owner`, `pending_owner`, `transfer_ownership`, `accept_ownership`, `upgrade(class_hash)` | owner | the two-step owner of every owned contract; `upgrade` is OpenZeppelin's |

**Gone**: `stake`, `unstake`, `claim`, `pending`, `staked`, `total_staked`, `acc`, `accounted` and `tokens`, with the
events `Staked`, `Unstaked`, `Claimed` and `Distributed`. They map as follows:

| Former | Now |
|---|---|
| `stake(amount)` | `deposit(amount, caller)` |
| `unstake(amount)` | `redeem` (shares) or `withdraw` (PAVED) |
| `staked(account)` | `balance_of(account)` in vPAVED, worth `convert_to_assets(balance)` PAVED |
| `total_staked()` | `total_supply()`, which counts the 1,000 dead shares the Vault holds |
| `tokens()` | `asset()`. There is no USDC any more |
| `pending` and `claim` | none: the staker's income is the rate |

**Events** of the Vault's address:

- `Deposit { #[key] sender, #[key] owner, assets, shares }`;
- `Withdraw { #[key] sender, #[key] receiver, #[key] owner, assets, shares }`;
- `Transfer { #[key] from, #[key] to, value }` and `Approval { #[key] owner, #[key] spender, value }`;
- `DelegateChanged { #[key] delegator, #[key] from_delegate, #[key] to_delegate }` and
  `DelegateVotesChanged { #[key] delegate, previous_votes, new_votes }`;
- `ExitFeeSet { previous, fee }`;
- `OwnershipTransferStarted`, `OwnershipTransferred` and `Upgraded`.

The earlier note above, that the Vault's `Claimed` stays, holds for history only: no new Vault emits it.

### `Economy` (`Economy.json`)

| Item | Before | Since P-56 |
|---|---|---|
| `purchase` | the burn quote swapped, the margin and any unswapped USDC sent to the Vault in USDC | one swap of the burn quote and the Vault's part, filled whole (`'Economy: partial fill'` otherwise); the PAVED split by input, the burn's part burned, the Vault's part sent to the Vault as PAVED. `min_out` bounds the whole swap: the client takes it from `quote_swap(price - referral)`. **Since P-58**: reverts `'Economy: wrong delta'` when the router's PAVED leg is not paid out to `Economy` (checked before `min_out`; the rule of `quote_swap`), and a referrer that is the payer, the Vault, the router, `Economy` or the game is ignored (`Purchased.referrer` and `referral` read 0; the share stays in the Vault's part). No signature changes |
| `Config` | `burn_bps, sigma_bps, slope_bps, cap, target` | the same, then **`referral_bps: u16`** appended (Serde order); `configure` refuses `'Economy: referral out of bounds'` (above 1,000) and `'Economy: referral above vault'` |
| `split_bps() -> (u16, u16, u16)` | none | new view: `(burn, vault, referral)` in force, the Vault's part `10,000 - burn` |
| `Quote.min_out_hint` | 99 % of the burn quote at the guard's rate | 99 % of `price - referral` (a referred purchase's whole swap) at the guard's rate |
| `Quote.burn_quote`, `referral`, `margin` | from the constants | from the configuration (7,368 bps and 500 bps at launch); `margin` is the Vault's part without a referrer |
| Event `Purchased` | 17 data felts | **19**: `vault_paved: u256` appended (the PAVED sent to the Vault). `margin` keeps its meaning: the USDC of the Vault's part that went into the swap |
| Event `EconomyConfigured` | `burn_bps, sigma_bps, slope_bps, cap, target` | `referral_bps` appended |

The indexer decodes `Purchased` strictly (17 data felts) and `EconomyConfigured`: both move with this change (INDEXER
follows on this branch).

## The events of `Challenge`, current

What `Challenge` emits today, from `contracts/abis/Challenge.json` and the code (main at 0298cc7c, whose contracts are those
of a28f1e8d). The history sections above stack the changes in the order they were made; this is the list as it stands. Keys
are listed in order after the selector (`sn_keccak` of the event's name); a field not named a key is data, in the order
written. `native-storage.md`'s event table is history and is not this list.

| Event | Keys | Data | Emitted by | Source |
|---|---|---|---|---|
| `GameSpawned` | `game_id`, `player_id` | `mode`, `day_id`, `start_time`, `price` (the unit price, a felt) | `spawn` | `events.cairo:22-32`; `components/hostable.cairo:101-113` |
| `Built` | `game_id` | `player_id`, `tile_id`, `plan`, `orientation`, `x`, `y` | `build` | `events.cairo:34-44` |
| `Discarded` | `game_id` | `player_id`, `tile_id`, `plan`, `points` | `discard` | `events.cairo:46-54` |
| `Scored` | `game_id` | `player_id`, `category`, `size`, `points` | a move that closes a structure | `events.cairo:56-64` |
| `GameOver` | `game_id`, `player_id`, `day_id` | `mode`, `score`, `start_time`, `end_time` | the move that ends a game (`build`, `discard`, `surrender`) | `events.cairo:66-78` |
| `SetupSet` | none | `setup` | `set_setup` (not the constructor) | `systems/challenge.cairo:35-38` |
| `GuardianSet` | none | `guardian` | `set_guardian`, every call | `challenge.cairo:59-62` |
| `SpawnPaused` | none | `by` | `pause_spawn`, when it pauses | `challenge.cairo:64-68` |
| `SpawnUnpaused` | none | none | `unpause_spawn`, when it unpauses | `challenge.cairo:70-72` |
| `Queued` | `game_id` | `tile_id`, `plan` | a spawn (three) and a move that draws (one), #645 | `events.cairo`; `events::emit_queued` |
| `VrfProviderSet` | none | `provider` | `set_vrf_provider` | `components/drawable.cairo` |
| `OwnershipTransferStarted` | none | `previous_owner`, `new_owner` | `transfer_ownership` | `components/ownable.cairo:42-46` |
| `OwnershipTransferred` | none | `previous_owner`, `new_owner` | `accept_ownership`, and the constructor | `components/ownable.cairo:48-52` |
| `Upgraded` | none | `class_hash` | `upgrade` | OpenZeppelin's `UpgradeableComponent` (`Challenge.json`) |

The first five are the `paved::events::Event` enum (`events.cairo:14-20`), flattened into the ABI of `Challenge`. `Built` carries no `role` and no `spot`
since D-18, and `GameSpawned` and `GameOver` carry `day_id`, not `tournament_id`, since D-20. `PlayerCreated`,
`Sponsored`, `Claimed`, `Reclaimed` and `LobbyClassSet` are past events: no deployed `Challenge` emits them.

## What the constructors emit at deployment

A deployment writes events before any owner act. An indexer must not read them as owner acts.

| Contract | Events of the constructor, in order | Source |
|---|---|---|
| `Challenge` | `OwnershipTransferred { previous_owner: 0, new_owner: owner }`. No `SetupSet`: the constructor writes the `setup` slot without an event | `systems/challenge.cairo:215-217`; `ownable.cairo:100-105` |
| `Setup` | `OwnershipTransferred { previous_owner: 0, new_owner: owner }` | `systems/setup.cairo:226-228` |
| `Collection` | `OwnershipTransferred { previous_owner: 0, new_owner: owner }` | `systems/collection.cairo:292-295` |
| `Economy` | `OwnershipTransferred { previous_owner: 0, new_owner: owner }`, then `PoolSet { pool_key, sqrt_ratio_limit }`, then `EconomyConfigured { burn_bps, sigma_bps, slope_bps, cap, target, referral_bps }` | `systems/economy.cairo:618`, `:623-624` |
| `Vault` | `OwnershipTransferred { previous_owner: 0, new_owner: owner }`, then `ExitFeeSet { previous: 0, fee }`, with `fee` 500 at launch (the deploy passes it as the third constructor argument) | `systems/vault.cairo:190-191`, `:281-287`; `scripts/deploy.sh`, `EXIT_FEE` |
| `PavedToken` | `Transfer { from: 0, to: recipient, value: 1,000,000 PAVED }` (the initial supply). No ownership: it has no owner | `systems/token.cairo:108-109` |
| `Faucet` | `Transfer { from: 0, to: <the deploying account>, value: 10,000 USDC }`, only when the transaction has an account (the premint) | `systems/faucet.cairo:107-110` |

The U-1 bullet above ("`OwnershipTransferred`, emitted once by each constructor") is true of every owned contract, not
only `Economy` and `Collection`. `ExitFeeSet` is the one owner-setter event that is also written at deployment, with
`previous` 0: it is not a change of the fee.

## Current surface: `Economy`, `PavedToken`, `Faucet`

The P-56 sections above give `Economy` as a diff. This is the surface as it stands (`contracts/abis/Economy.json`,
`PavedToken.json`, `Faucet.json`; `systems/economy.cairo`, `token.cairo`, `faucet.cairo`).

### `Economy`

Constructor `(owner, paved, usdc, vault, router, pool_key: PoolKey, sqrt_ratio_limit: u256, config: Config, mean: u64,
rate: u256)` (`economy.cairo:598-628`). It reverts `'Economy: zero address'` for a zero `owner`, `paved`, `usdc`,
`vault` or `router`, `'Economy: zero rate'` for a zero `rate`, `'Economy: rate overflow'` for a `rate` above `u128`, and
the errors of `configure` and `set_pool` for a `config` or `pool_key` they refuse. `PoolKey` is `{ token0, token1, fee:
u128, tick_spacing: u128, extension }` (`economy/ekubo.cairo:25-31`).

Entry points, with their callers:

| Entry point | Who | What | Reverts |
|---|---|---|---|
| `purchase(game_id: u32, player: ContractAddress, day: u64, stake: u8, price: u256, referrer: ContractAddress, min_out: u256) -> u128` | the game (`set_game`), that is `Challenge` | `Challenge` has already moved the price to `Economy`. Pays the referrer, swaps the rest in one whole fill, burns the burn's PAVED, sends the Vault's PAVED to the Vault, freezes the game's terms. Returns `R`. Emits `Purchased` | `'Economy: not the game'`, `'Economy: wrong stake'` (not 1 to 10), `'Economy: wrong price'` (not `stake x 2,000,000`), `'Economy: wrong day'` (not `block_timestamp / 86400`), `'Economy: zero address'` (zero `player`), `'Economy: already purchased'`, `'Economy: price not paid'`, and from the swap `'Economy: transfer failed'`, `'Economy: amount too large'`, `'Economy: partial fill'`, `'Economy: wrong delta'`, `'Economy: swap below min_out'`, `'Economy: rate overflow'` |
| `record(game_id: u32, score: u32)` | the game | records a purchased game's score, once; before the game's expiry it enters the mean of its purchase day. Emits `Recorded` | `'Economy: not the game'`, `'Economy: unknown game'`, `'Economy: already recorded'` |
| `settle(game_ids: Span<u32>) -> u256` | anyone | pays every recorded game of the list from `(day + 2) x 86400` (`day` the game's purchase day), minting PAVED to its player; a game already settled is skipped. Closes the day on its first settlement. Returns the PAVED minted. Emits `DayClosed` (the first time for a day) and `Settled` | `'Economy: unknown game'`, `'Economy: not recorded'`, `'Economy: day cannot close yet'` |
| `configure(config: Config)` | owner | sets the curve and the split for later purchases, within the bounds of `upgrade-owner.md`, section 1. Emits `EconomyConfigured` | `'Economy: burn out of bounds'`, `'Economy: sigma out of bounds'`, `'Economy: slope out of bounds'`, `'Economy: cap out of bounds'`, `'Economy: target out of bounds'`, `'Economy: referral out of bounds'`, `'Economy: referral above vault'` |
| `set_pool(pool_key: PoolKey, sqrt_ratio_limit: u256)` | owner | sets the PAVED/USDC pool and the swap's price bound. Emits `PoolSet` | `'Economy: wrong pool'` (tokens other than PAVED and USDC, in Ekubo's order) |
| `set_game(game: ContractAddress)` | owner, once | sets the game allowed to `purchase` and `record`. Emits `GameSet` | `'Economy: game already set'`, `'Economy: zero address'` |
| `set_router(router: ContractAddress)` | owner | repoints every swap and quote. Emits `RouterSet` | `'Economy: zero address'` |
| `upgrade(new_class_hash)` | owner | OpenZeppelin's; emits `Upgraded` | |
| `owner`, `pending_owner`, `transfer_ownership`, `accept_ownership` | as the other owned contracts | `OwnableComponent` | `'Ownable: caller is not owner'` (every owner entry point above, for any other caller), `'Ownable: caller not pending'`, `'Ownable: new owner is zero'` |

The 20 constants of the `errors` module (`economy.cairo:277-298`) are all in the table. The seven errors of `configure`
are string literals in `validate` (`economy.cairo:100-121`); a `time` that does not fit in 40 bits reverts `'Economy: time
overflow'`, a literal in `TermsStorePacking::pack`.

Views:

| View | Returns | Notes |
|---|---|---|
| `quote(stake: u8) -> Quote` | `Quote { price: u256, burn_quote: u256, referral: u256, margin: u256, min_out_hint: u256, factor: u32, mean: u64, threshold: u64, slope: u32, cap: u8 }` | `'Economy: wrong stake'` outside 1 to 10; `referral` is what a referrer would get; `min_out_hint` is an estimate, never to be sent as `min_out` |
| `quote_swap(usdc_in: u256) -> u256` | the PAVED the purchase's swap pays now, fee included | `'Economy: amount too large'`, `'Economy: partial fill'`, `'Economy: wrong delta'` |
| `day(day: u64) -> DayView` | `DayView { prior: u64, sum: u128, weight: u32, mean: u64, closed: bool }` | `sum`, `weight` and `mean` read 0 until the day closes |
| `terms(game_id: u32) -> TermsView` | `TermsView { player, time: u64, day: u64, stake: u8, reference: u128, sigma_bps: i16, slope_bps: u32, cap: u8, score: u32, recorded: bool, expired: bool, settled: bool, reward: u128 }` | zero for a game never purchased |
| `config() -> Config` | `Config { burn_bps: u16, sigma_bps: i16, slope_bps: u32, cap: u8, target: u128, referral_bps: u16 }` | |
| `split_bps() -> (u16, u16, u16)` | `(burn, vault, referral)` in force | the Vault's part is `10,000 - burn`; the referral comes out of it |
| `ema() -> (Ema, u64)` | `Ema { sum: u128, weight: u32 }` and its mean | points x 1,000 |
| `rate() -> u256` | the price guard's swap rate | PAVED base units per USDC base unit, x 1e18 |
| `pool() -> (PoolKey, u256)` | the pool key and the swap's price bound | |
| `router() -> ContractAddress` | the router in force | the client reads it before every send (`packages/chain/src/economy/views.ts:159`) |
| `addresses() -> Addresses` | `Addresses { paved, usdc, vault, router, game }` | `game` is zero until `set_game` |

Events (`economy.cairo:495-590`; keys after the selector, then data in order, `u256` as two felts, low then high):

| Event | Keys | Data |
|---|---|---|
| `Purchased` | `game_id`, `player_id` | `day`, `stake`, `price`, `referrer`, `referral`, `burned_quote`, `burned`, `margin`, `supply`, `factor`, `reference`, `vault_paved` (19 felts) |
| `Recorded` | `game_id` | `score`, `expired` |
| `DayClosed` | `day` | `mean`, `weight`, `prior`, `ema_after` |
| `Settled` | `game_id`, `player_id` | `day`, `score`, `threshold`, `reward` |
| `EconomyConfigured` | none | `burn_bps`, `sigma_bps`, `slope_bps`, `cap`, `target`, `referral_bps` |
| `PoolSet` | none | `pool_key` (`token0`, `token1`, `fee`, `tick_spacing`, `extension`), `sqrt_ratio_limit` |
| `GameSet` | none | `game` |
| `RouterSet` | none | `previous`, `router` |
| `OwnershipTransferStarted`, `OwnershipTransferred` | none | `previous_owner`, `new_owner` |
| `Upgraded` | none | `class_hash` |

`EconomyConfigured` and `PoolSet` are also written by the constructor (above). `Economy` holds no PAVED between
transactions; USDC that the router returns from `clear`, or that anyone sends to `Economy`, waits there and joins the
margin of the next purchase (`economy.cairo:12-13`, `purchase`).

### `PavedToken`

An OpenZeppelin ERC20 ("Paved Token", `PAVED`, 18 decimals) with a one-time minter. Constructor `(recipient, admin)`:
mints 1,000,000 PAVED to `recipient`; reverts `'PavedToken: zero recipient'` or, for a zero `admin`, `'PavedToken: not
admin'` (`token.cairo:102-111`).

| Entry point or view | Who | What | Reverts |
|---|---|---|---|
| `set_minter(minter: ContractAddress)` | the admin, once | sets the only minter and clears the admin. Emits `MinterSet` | `'PavedToken: not admin'` (any other caller, and every caller once the admin is cleared), `'PavedToken: zero minter'` |
| `mint(recipient: ContractAddress, amount: u256)` | the minter (`Economy`) | mints | `'PavedToken: not minter'` (also while the minter is zero) |
| `burn(amount: u256)` | anyone | burns `amount` of the caller's own balance | OpenZeppelin's balance error |
| `minter() -> ContractAddress` | anyone | zero until set | |
| `admin() -> ContractAddress` | anyone | zero once the minter is set | |
| `name`, `symbol`, `decimals`, `total_supply`, `balance_of`, `allowance`, `transfer`, `transfer_from`, `approve`, and the camel-case `totalSupply`, `balanceOf`, `transferFrom` | anyone | OpenZeppelin's ERC20 mixin | |

Events: `MinterSet { #[key] minter }`, and OpenZeppelin's `Transfer { #[key] from, #[key] to, value }` and `Approval {
#[key] owner, #[key] spender, value }`. There is no owner, no upgrade and no other setter (`token.cairo:3-7`).

### `Faucet`

A stand-in for USDC on devnet and Sepolia, never on mainnet: an OpenZeppelin ERC20 ("USD Coin (mock)", `USDC`, 6
decimals) with a bounded `mint`. The constructor takes no argument, reverts `'Faucet: not on mainnet'` on `SN_MAIN`,
and premints 10,000 USDC (`PREMINT`) to the account that sends the deploy transaction, outside the caps below and not
counted in `minted` (`faucet.cairo:100-111`).

| Entry point or view | Who | What | Reverts |
|---|---|---|---|
| `mint(recipient: ContractAddress, amount: u256)` | anyone | mints `amount` to `recipient`, at most 10,000 USDC (`10_000_000_000`) per call and 20,000 USDC (`20_000_000_000`) per recipient over all calls | `'Faucet: over the call cap'`, `'Faucet: over the address cap'` |
| `minted(account: ContractAddress) -> u256` | anyone | what `account` has received from `mint` so far (the premint excluded) | |
| the ERC20 mixin | anyone | as `PavedToken`'s, with 6 decimals | |

The only events are OpenZeppelin's `Transfer` and `Approval`; the faucet has none of its own
(`faucet.cairo:91-96`). The client matches the two cap strings (`packages/chain/src/writer.ts:55-56`; it calls `Faucet.mint` at `:188-193`).

## One constant sets the price of a stake unit

The price of one stake unit has one definition: `CHALLENGE_PRICE`, 2,000,000 (`constants.cairo:15`, a `u128`). Two readers
use it:

- `Mode::price` (`types/mode.cairo:30-35`) returns it as a `felt252`. It is what `Challenge.spawn` pulls from the player
  (`stake x unit`, `challenge.cairo` `purchase`), what `entry_price()` returns (`views.cairo:212-214`) and what
  `GameSpawned.price` carries.
- `economy::BASE_PRICE` (`economy.cairo:40`, a `u256`) is built from it, `u256 { low: constants::CHALLENGE_PRICE, high: 0 }`,
  and is what `Economy.purchase` checks: it reverts `'Economy: wrong price'` unless `price == stake x BASE_PRICE`.

`BASE_PRICE` is not a second literal, so `Challenge` and `Economy` cannot disagree: the single definition is enforced by the
compiler (there is no other definition of the price in the Cairo code; `scripts/deploy.sh`'s smoke still writes the literal `2000000` in several places, to mint, to approve and to check the amount a stake-1 spawn moved, outside the contracts), and `test_economy_entry_price_is_the_stake_unit`
(`tests/e2e/economy.cairo:54-58`) pins that the two readers give the same amount. The value, the rules and the storage did not
change (it was two equal literals before; the old note is #414's audit). `CHALLENGE_PRICE` changed type, `felt252` to `u128`;
no ABI shows it.

## `Collection.set_minters` emits `MintersSet`

`set_minters(challenge, tutorial)` writes the two minter slots and emits `MintersSet { challenge, tutorial }` on every
successful call (`collection.cairo`; the call is one-shot, so once per deployment), in the style of `Setup.set_economy` and
`Setup.set_collection` (`EconomySet`, `CollectionSet`). A refused call (not the owner, a second call, a zero `challenge`, equal
minters) reverts and emits nothing.

| | |
|---|---|
| Event | `paved::systems::collection::Collection::MintersSet` |
| Selector (`keys[0]`) | `0x02632a922cf815e41989d3cf4de3982c06135cb9800aae1009c741731db43102` (`sn_keccak("MintersSet")`) |
| Keys | the selector only (no `#[key]` field) |
| Data | `[challenge, tutorial]`, two `ContractAddress`; `tutorial` is zero on a network with no Tutorial (D-21) |

`Collection`'s events are now `Transfer { #[key] from, #[key] to, #[key] token_id }` (at mint only), `MintersSet`, the two
ownership events and `Upgraded` (`Collection.json`). A consumer that halts on an unknown selector must know `MintersSet`.

## Cobbles v1, part 1: `Setup` and `Challenge`

Built in this branch from `docs/architecture/cobbles-v1.md` (P-61), part 1: the ledger, the cobble claims, the free-game credits and
the free spawn. Packs (part 2) and skins (part 3) come in their own pull requests. Cobbles and credits are a balance per account in
`Setup`, with no transfer: no entry point moves them between accounts or acts for another address.

### `Setup` (`paved::systems::setup::ISetupCobbles`, impl `SetupCobblesImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `set_quest_cobbles(quest_id: u32, cobbles: u8)` | owner | sets the cobbles of a defined, live quest, 5 to 15 (0 removes them); copies its schedule and task; the quest joins its kind's list (at most 15) | `'Setup: invalid id'` (not 1 to 63), `'Setup: invalid cobbles'`, `'Quest: does not exist'`, `'Setup: retired'`, `'Setup: not one task'`, `'Setup: task not counted'` (not task 1 to 4), `'Setup: total too high'` (above 65,535 on task 1, 2 or 4; since part 2), `'Setup: quest has conditions'` (a prerequisite; since part 2), `'Setup: invalid schedule'` (neither daily nor weekly, or an end), `'Setup: list full'` |
| `set_achievement_cobbles(achievement_id: u32, cobbles: u8)` | owner | the same for an achievement, 10 to 90 (0 removes them) | `'Setup: invalid id'`, `'Setup: invalid cobbles'`, `'Achievement: does not exist'`, `'Setup: retired'`, `'Setup: not one task'`, `'Setup: task not counted'` (not task 1, 4, 5, 6, 7 or 10: On the Podium, task 8, has none), `'Setup: total too high'` (above 65,535), `'Setup: achievement windowed'` |
| `claim_quest(quest_id: u32, period: u64)` | the player, for itself | credits the quest's cobbles once for `period`, its day number (daily) or week number (weekly), when the period's sum of its task reaches its total | `'Setup: no cobbles'`, `'Setup: not live'`, `'Setup: not completed'`, `'Setup: claimed'` |
| `claim_achievement(achievement_id: u32)` | the player, for itself | credits the achievement's cobbles once, when its lifetime count reaches its total (First Stone: `claim_tutorial` done) | `'Setup: no cobbles'`, `'Setup: not completed'`, `'Setup: claimed'` |
| `claim_daily_credit(day: u64)` | the player, for itself | one free-game credit, once per day, when every daily quest with cobbles live that day is completed | `'Setup: credit claimed'`, `'Setup: not completed'`, `'Setup: no live quest'` |
| `claim_weekly_credit(week: u64)` | the player, for itself | the same for the weekly quests and the week | the same |
| `spend_credit(player_id: felt252, game_id: u32)` | an allowlisted reporter (`Challenge`) | one credit less, for the free game `game_id` | `'Quest: not reporter'`, `'Setup: no credit'` |

Views (anyone):

| View | Returns |
|---|---|
| `account(player_id) -> Account` | `cobbles: u64`, `credits: u16`, the lifetime counts `games`, `forests`, `wonders`, `big`, `high` (`u16`, saturating), `achievements_claimed: u64` (bit `i`: achievement `i` claimed) |
| `day_progress(player_id, day) -> Progress` | the sums of the paid game overs that ended in that day: `games`, `structures`, `forests` (`u16`), `points` (`u32`), saturating; `claimed: u64` (bit `i`: quest `i` claimed for the day), `credit: bool` |
| `week_progress(player_id, week) -> Progress` | the same for the week |
| `quest_cobbles(quest_id) -> QuestCobbles` | `cobbles`, `kind` (1 daily, 2 weekly), `task`, `total`, `start`, `interval`; all 0 for a quest with no cobbles |
| `achievement_cobbles(achievement_id) -> AchievementCobbles` | `cobbles`, `task`, `total` |

**The calendar.** A day is `t / 86,400` (Paved's day id). A week runs Monday to Sunday UTC: week `w` starts at
`345,600 + w x 604,800`, week 0 on Monday 1970-01-05. `t` is the block time of the game over: a game counts for the day and the
week it ends in. Past periods stay claimable with no deadline.

**`report`** (same ABI) now also writes the ledger: the quest entries to the day and the week, the achievement entries to the
account. A free game's report has no quest entries. **`retire_quest`** and **`retire_achievement`** (same ABI) also clear the
cobbles, emitting `QuestCobblesSet` or `AchievementCobblesSet` with `cobbles: 0`.

Events of `Setup` (flat variants: the selector is the name):

| Event | Keys | Data |
|---|---|---|
| `QuestCobblesSet` | `quest_id: u32` | `cobbles: u8`, `kind: u8` (1 daily, 2 weekly) |
| `AchievementCobblesSet` | `achievement_id: u32` | `cobbles: u8` |
| `CobblesClaimed` | `player_id: felt252` | `kind: u8` (1 quest, 2 achievement), `id: u32`, `period: u64` (0 for an achievement), `cobbles: u8`, `balance: u64` |
| `CreditClaimed` | `player_id: felt252` | `kind: u8` (1 daily, 2 weekly), `period: u64`, `credits: u16` |
| `CreditSpent` | `player_id: felt252` | `game_id: u32`, `credits: u16` |

`balance` and `credits` are the player's after the event, so the indexer can check its sums against the chain.

**The reporter's residual trust.** Any allowlisted reporter can credit progress, and `spend_credit` does not check `game_id`.
The indexer halts if `spend_credit` is called by a reporter other than `Challenge.spawn_free` (CLIENT's note): only an owner
act, allowlisting another reporter, could cause it.

### `Challenge.spawn_free() -> u32`

The caller's free game, on one of its credits: no USDC, no stake, no `Economy` call. It reverts `'Challenge: spawn paused'`
while `spawn` is paused, `'Challenge: collection not set'` without a collection, and `'Setup: no credit'` without a credit;
a reverted call leaves no game and no token. The game is minted to the caller as a paid one is.

**The free mark is `GameSpawned.price == 0`.** A paid game's price is never 0 (stake 1 to 10).

**A free game's end.** It ends like any game, on its last `build`, its last `discard`, or a `surrender` (the only move an
expired game takes, 24 h after its start), and each emits **`GameOver`** with the fields of a paid game's (`game_id`,
`player_id`, `day_id`, `mode`, `score`, `start_time`, `end_time`; `day_id` and `end_time` 0 when it ends after its day). Then
`Setup` gets its achievement entries only (`AchievementProgressed`, no `QuestProgressed`), and `Economy` is not called: a free
game has no `Purchased`, `Recorded` or `Settled`, and `Economy.settle` refuses it (`'Economy: unknown game'`). So a free game's
final score and end come from `GameOver`, and the daily leaderboard, which ranks it like any Challenge game (P-61), must rank
from `GameOver` (or join it) for free games. `Recorded.expired` has no free-game counterpart: an expired free game ends by a
surrender, whose `GameOver` has `day_id` 0, and pays nothing, as every free game (no PAVED, no burn). Tested in
`contracts/src/tests/e2e/cobbles.cairo` (`test_cobbles_free_game_over_*`, one per way it ends).

## Cobbles v1, part 2: packs (`Setup`) and `sell` (`Economy`)

Built from `docs/architecture/cobbles-v1.md` (P-61), part 2. A pack is a number of cobbles for a USDC price, set by `Setup`'s
owner and bought by the player for itself. Its price takes the game's split through the game's own code in `Economy`: swapped to
PAVED, 70 % burned, 25 % to the Vault, 5 % to the LP, with the game's referral (5 % of the price out of the Vault's part).

### `Setup` (`paved::systems::setup::ISetupPacks`, impl `SetupPacksImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `set_pack(pack_id: u8, cobbles: u32, price: u128, active: bool)` | owner | sets a pack; `price` in USDC base units (6 decimals); `active` false stops its sales | `'Setup: invalid pack'` (an id outside 1 to 8, zero cobbles or a zero price), `'Ownable: caller is not owner'` |
| `buy_pack(pack_id: u8, referrer: ContractAddress, min_out: u256)` | the player, for itself | credits the pack's cobbles, moves its price from the caller to `Economy` (`transferFrom`: approve `Setup` on USDC first), then `Economy.sell` | `'Setup: pack not on sale'`, `'Setup: economy not set'`, `'Setup: payment failed'`, the token's own error without allowance or balance, `Economy.sell`'s errors (`'Economy: swap below min_out'`, `'Economy: partial fill'`, `'Economy: not the seller'`) |
| `pack(pack_id: u8) -> Pack` (view) | anyone | `cobbles: u32`, `price: u128`, `active: bool`; all 0 for a pack never set | |

The USDC is the one `Economy.addresses().usdc` names. `min_out`: the client takes `Economy.quote_swap(amount)` less 1 %, where
`amount` is the price less the referral when a referrer counts (the game's rule). The referrer is ignored, with no revert, when
it is the buyer, `Setup`, `Economy`, `Challenge`, the Vault, the router or zero.

Events of `Setup` (flat variants: the selector is the name):

| Event | Keys | Data |
|---|---|---|
| `PackSet` | `pack_id: u8` | `cobbles: u32`, `price: u128`, `active: bool` |
| `PackBought` | `player_id: felt252` | `pack_id: u8`, `cobbles: u32`, `price: u128`, `referrer: ContractAddress` (the one that counted, or zero), `balance: u64` |

### `Economy` (`IEconomy`, new entry points)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `sell(player: ContractAddress, price: u256, referrer: ContractAddress, min_out: u256) -> ContractAddress` | the seller (`Setup`) | splits a price already on `Economy` as `purchase` does, through the same code, with no game; returns the referrer that counted, or zero | `'Economy: not the seller'`, `'Economy: zero address'`, `'Economy: wrong price'` (zero), `'Economy: price too small'` (a price whose burn quote rounds to 0: under 2 base units at the decided split), `'Economy: price not paid'`, `'Economy: swap below min_out'`, `'Economy: partial fill'` |
| `set_seller(seller: ContractAddress)` | owner, once | the seller | `'Economy: seller already set'`, `'Economy: zero address'` |
| `seller() -> ContractAddress` (view) | anyone | the seller, zero until set | |

`purchase` keeps its ABI and its effects on a game; its referral rule also ignores the seller.

Events of `Economy` (each variant named as its struct, whose name is the selector):

| Event | Keys | Data |
|---|---|---|
| `SellerSet` | | `seller: ContractAddress` |
| `Sold` | `player_id: felt252` | `price: u256`, `referrer: ContractAddress`, `referral: u256`, `burned_quote: u256`, `burned: u256`, `margin: u256`, `supply: u256`, `vault_paved: u256` |

**For the indexer.** `PackBought` (on `Setup`) and `Sold` (on `Economy`) come in the same transaction, `Sold` first: join them on
the transaction hash (and `player_id`). `Sold` carries the referral as `Purchased` does, so a referrer's totals sum `Purchased`
and `Sold`.

## Cobbles v1, part 3: skins (`Setup`)

Built from `docs/architecture/cobbles-v1.md` (P-61), part 3. A skin is a tile plan (the `Plan` codes 1 to 19) in a theme (1 to
255; theme 0 is the default, free and owned by everyone). The owner prices it in cobbles, the player buys it once for itself,
and sets which owned skin is active for each plan. Cobbles are spent here and nowhere else.

### `Setup` (`paved::systems::setup::ISetupSkins`, impl `SetupSkinsImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `set_skin_price(theme: u8, plan: u8, cobbles: u8)` | owner | prices a skin: `theme` 1 to 255, `plan` 1 to 19, `cobbles` 50 to 100, or 0 to withdraw it from sale (what is owned stays owned) | `'Setup: invalid skin'` (theme 0, plan 0 or above 19), `'Setup: invalid cobbles'`, `'Ownable: caller is not owner'` |
| `buy_skin(theme: u8, plan: u8)` | the player, for itself | spends the skin's price and sets its bit in the caller's skins of the theme, in one transaction; does not activate it | `'Setup: skin not for sale'` (price 0: never set, withdrawn, or an id out of range), `'Setup: skin owned'`, `'Setup: not enough cobbles'` |
| `set_skins(changes: Span<(u8, u8)>)` | the player, for itself | sets the active theme of each `(plan, theme)`: theme 0 always, any other only if the caller owns that skin; one write for the batch, the last change of a plan wins | `'Setup: invalid skin'` (a plan outside 1 to 19), `'Setup: skin not owned'` (the whole batch reverts) |
| `skin_price(theme: u8, plan: u8) -> u8` (view) | anyone | the price in cobbles; 0: not for sale | |
| `skins(player_id: felt252, theme: u8) -> u32` (view) | anyone | the skins a player owns in a theme: bit `p` is the skin of plan `p` (bit 0 is unused) | |
| `active_skins(player_id: felt252) -> Array<u8>` (view) | anyone | 19 theme ids, plan 1 first; 0 the default theme | |

Events of `Setup` (flat variants: the selector is the name):

| Event | Keys | Data |
|---|---|---|
| `SkinPriced` | `theme: u8`, `plan: u8` | `cobbles: u8` |
| `SkinBought` | `player_id: felt252` | `theme: u8`, `plan: u8`, `cobbles: u8` (the price), `balance: u64` (the cobbles after) |
| `SkinsActivated` | `player_id: felt252` | `active: felt252` (the packed word: the theme of plan `p` in byte `p - 1`, 152 bits) |

**For the indexer and the client.**

- Store `SkinPriced` as the price of `(theme, plan)` (0: not for sale), `SkinBought` as the bit `plan` of the player's owned word of
  `theme` (and `balance` as the player's cobbles), and `SkinsActivated` as the player's whole active set: it replaces the
  previous word, so the stored set is the last event's. Unpack it as 19 bytes, plan `p` at bits `[8 (p - 1), 8 p)`; byte 0 is
  the default theme. The views `skin_price`, `skins` and `active_skins` give the same values.
- The board renders each player's tiles with that player's active skin of the tile's plan (theme 0: the default art). Which
  variant of a plan's art a tile shows is the client's choice, deterministic per tile, with nothing on chain.
- Theme 1 is Forest; the fresh deployment prices its 19 plans (`FRESH_SKIN_THEMES` in `deploy.sh`). A theme with no `SkinPriced`
  sells nothing.

## XP-LEVEL: the player's XP and level (`Setup`)

Built from `docs/architecture/xp-level.md` (#641; v2, #1185). The XP is a count per account, in `Account`'s purse with the
cobbles since #1185 (`Purse { cobbles, xp }`, `xp` at bits `[64, 96)`; in `Missions`' record under #1182), stopped at `XP_CAP` (19,000, the floor of `LEVEL_CAP` 20); the level is computed from it (`level_of`), never
stored. Only allowlisted reporters credit XP: `credit_story` (`Story`, `STAR_XP` 5 per star paid) and `grant` (the `Spoils` port
of a game over: an attack, `attack_xp(stars)` 0, 5, 10, 20). A Challenge game over and a defence give none.

### `Account` (`paved::systems::account::IAccountLevel`, impl `AccountLevelImpl`; `paved::ports::spoils::ISpoils`, impl `AccountSpoilsImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `grant(player_id: felt252, spoils: felt252) -> u64` | a reporter of `Account` | the spoils of one game over, packed low to high: `xp` [0, 32), `chest` [32, 40), `source` [40, 48), `league` [48, 56), `cobbles` [56, 88). Adds `xp` (0 to `MAX_GRANT_XP`, 100), stopped at `XP_CAP`, and `cobbles` to the player's purse in one write, emits `XpGained` when `xp` is not 0, and returns the cobbles after it; a grant of nothing writes and emits nothing. `source` 2 Story (`Missions.credit_story`) or 3 an attack. The chest is refused until #1187 | `'Quest: not reporter'`, `'Setup: invalid xp source'` (not 2 or 3), `'Setup: invalid xp'` (above 100), `'Setup: spoils unsupported'` (a chest), `'Spoils: invalid'` (bits at 88 or above) |
| `player_level(player_id: felt252) -> PlayerLevel` (view) | anyone | `{ xp: u32, level: u16, floor: u32, next: u32 }`: the XP, its level (1 at 0 XP), the XP at which the level starts and the next one starts (the floor itself at `LEVEL_CAP`) | |

`purse(player_id) -> Purse` returns `xp: u32` after `cobbles`; `Missions.record` has no `xp` any more (#1185). The curve: level `L` starts at `LEVEL_STEP x L (L - 1) / 2`
XP, `LEVEL_STEP` 100 (`level_floor`); the pure functions `level_of(xp: u32) -> u16`, `level_floor(level: u16) -> u64` and
`attack_xp(stars: u8) -> u32` are public in `paved::systems::account` for any system that holds an XP value. `credit_xp` (v1, PvP)
is gone: `grant` replaces it.

Events of `Account` (`LevelComponent`, flat variant: the selector is the name):

| Event | Keys | Data |
|---|---|---|
| `XpGained` | `player_id: felt252` | `source: u8` (2 Story stars, 3 a PvP attack; 1 and 4 were v1's), `xp: u32` (kept: a grant over the cap is cut, 0 at the cap), `total: u32`, `level: u16` (the player's after it) |

**For the indexer and the client.**

- One `XpGained` per credit, emitted by `Account`: one per `credit_story` call (all its stars together, through `grant`), one
  per `grant` of some XP. A game over
  reported by `report` gives no XP and emits none.
- `total` is the running XP: each event's `total` is the previous one's plus its `xp`. The last event of a player is its XP and level.
- `Account` read from storage written before XP-LEVEL reads `xp` 0: no migration.


## Breaking change #1182 (Contracts v2 A4): `Setup` split into `Account` and `Missions`, the skins to `Avatar`

`Setup` is gone. Its features are the same components in three contracts (`docs/architecture/contracts-v2.md`, "A4"); the
sections above that name `Setup` read with this table. A fresh deployment writes `contracts.Account` and `contracts.Missions`
in the deployment file instead of `contracts.Setup` (`scripts/deploy.sh`). Error messages are unchanged (`'Setup: ...'`,
`'Quest: not reporter'`), whichever contract reverts.

| Was (`Setup`) | Is | Notes |
|---|---|---|
| `ISetup` (definitions, `set_reporter`, `report`, `claim_tutorial`, `is_reporter`, `tutorial_claimed`) | `Missions`, `IMissions` | `set_economy`, `set_collection` and `wiring` left: see `Challenge` below. New: `set_purse(purse)` (once, the owner, never zero; `PurseSet`) and `purse()` |
| `ISetupCobbles` | `Missions`, `IMissionsCobbles` | `account(player_id) -> Account` is replaced by `record(player_id) -> Record { credits, games, forests, wonders, big, high, achievements_claimed, xp }`; the cobbles are `Account.purse` |
| `ISetupStory`, `ISetupLeague`, `ISetupRewards` | `Missions`, `IMissionsStory`, `IMissionsLeague`, `IMissionsRewards` | same entry points |
| `ISetupLevel` | `Account`, `IAccountLevel` | same entry points (`credit_xp` replaced by `ISpoils::grant` in #1185); the XP was read from `Missions` (`IExperience`) until #1185 moved it into `Account`'s purse |
| `ISetupPacks` | `Account`, `IAccountPacks` | the player approves `Account` on USDC before `buy_pack`; `Economy.seller()` is `Account` |
| `ISetupSpend` (`set_spender`, `is_spender`, `spend_cobbles`) | `Account`: `IAccount` (`set_spender`, `is_spender`), `IPurse` (`spend_cobbles`) | |
| `account(player_id)` (cobbles, xp) | `Account`, `IAccount::purse(player_id) -> Purse { cobbles: u64 }`; the XP is `Missions.record(player_id).xp` | |
| (new) | `Account`, `IAccount` (`set_reporter`, `is_reporter`, `set_economy`, `economy`; `set_missions`, `missions` and `MissionsSet` until #1185) and `IPurse::credit(player_id, cobbles: u32) -> u64` | the purse's reporters may credit (`Missions`); a spender may only spend |
| `ISetupSkins` | `Avatar`, `IAvatarSkins` | `set_skin_tier` and `skin_tier` are removed (the plan removes the tiers with `Rewards`). A skin's price is spent on `Account` (`Avatar` a spender there) |
| `Challenge`: `IChallengeSetup` (`set_setup`, `setup`, `SetupSet`) | `Challenge`: `IChallengeWiring` (`set_missions`, `missions`, `set_economy`, `set_collection`, `wiring() -> Wiring`; `MissionsSet`, `EconomySet`, `CollectionSet`) | the wiring `Setup.wiring()` returned is `Challenge`'s own, read in its storage; `'Challenge: setup is zero'` is `'Challenge: missions is zero'` |
| `Story.set_setup`, `setup` | `Story.set_missions`, `missions` (`MissionsSet`) | |
| `Avatar.set_setup`, `setup` | `Avatar.set_purse`, `purse` (`PurseSet`) | |
| `Matchmaker.set_setup`, `setup` | `Matchmaker.set_missions`, `missions`, and `set_purse`, `purse` | constructor `(owner, missions, purse, vrf_provider)` |
| `Village.set_setup`, `setup` | `Village.set_purse`, `purse` | |
| `Rewards.set_setup`, `setup` | `Rewards.set_missions`, `missions` | |

**Events: who emits what.** Each feature's events are now its component's (`#[flat]`: the selector is still the name, the keys
and data are unchanged), emitted by the contract that hosts it:

| Emitted by | Events |
|---|---|
| `Missions` | quiver's `QuestDefined`, `QuestProgressed`, ..., `AchievementProgressed`, ...; `QuestCobblesSet`, `AchievementCobblesSet`, `CobblesClaimed`, `CreditClaimed`, `CreditSpent`, `XpGained`, `PurseSet`, `RewardsSet` |
| `Account` | `CobblesSpent`, `SpenderSet`, `ReporterSet`, `PackSet`, `PackBought`, `EconomySet`, `MissionsSet` |
| `Avatar` | `SkinPriced`, `SkinBought`, `SkinsActivated` (and a skin's `CobblesSpent` from `Account`, reason `'SKIN'`) |

**For the indexer and the client.**

- A claim's `CobblesClaimed` comes from `Missions`, with `balance` the cobbles after it as `Account` returned them. Every
  `XpGained` comes from `Missions` (a game over, Story stars, the XP of PvP credited through `Account`). `credit_story`'s
  `XpGained` is now emitted before its `CobblesClaimed` (each event still carries the balance or total after it).
- A player's cobbles: `Account.purse`; its XP, credits, lifetime counts and claimed achievements: `Missions.record`; its
  level: `Account.player_level`.
- A deployment file written before #1182 names `Setup` and neither `Account` nor `Missions`: the client then treats them as not
  configured (it sends them nothing), and only a fresh deployment serves the entry points above.
- A skin purchase emits `SkinBought` (`Avatar`) and `CobblesSpent` (`Account`); `SkinTierSet` no longer exists.

## The estate (#1186, Contracts v2 B2): the inventory, the Town Hall and the layout slots (`Account`)

Built from `docs/architecture/village-v2.md`. Not deployed yet. Every entry point acts for its caller (`player_id` the caller's
address) and calls no other contract.

### `Account` (`paved::systems::account::IAccountEstate`, impl `AccountEstateImpl`; `paved::ports::estate::IEstate`, impl `EstateImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `found()` | any account, once | the Town Hall at level 1; the 8 plans of the starter layout `Poseidon('STARTER', address) % 64` added to the inventory | `'Estate: founded'` |
| `upgrade_town_hall(confirmed_price: u32)` | any account | the Town Hall one level up at the price the page showed (40 to 1,200 Cobbles), the player level asked by the next level reached | `'Estate: not founded'`, `'Estate: max level'`, `'Estate: level too low'`, `'Estate: price changed'`, `'Setup: not enough cobbles'`, in that order |
| `buy_layout_slot(slot: u8, confirmed_price: u32)` | any account | layout slot 1 (100 Cobbles) or 2 (250), in any order | `'Estate: not founded'`, `'Estate: not a slot'`, `'Estate: slot open'`, `'Estate: price changed'`, `'Setup: not enough cobbles'`, in that order |
| `estate(player_id: felt252) -> Estate` (view) | anyone | `{ level: u8 (0: not founded), slots: u8 (the tiles a layout may hold, the Town Hall counted as one), bought: u8 (bit i: slot i open), inventory: Span<felt252> }` | |

The inventory's pages: plan `p` is the counter of 12 bits at field `f = (p - 1) % 20` of the page `(p - 1) / 20`, at bit
`12 x (f % 10) + 128 x (f / 10)` of the felt (fields 0 to 9 in the low `u128` half, 10 to 19 in the high one); 19 plans are one
page. **`purse(player_id) -> Purse` changes shape**: `Purse { cobbles: u64, xp: u32, estate: u8 }`, `estate` the
Town Hall's byte (its level in the low 4 bits, the slots bought above them); a client that decodes `Purse` by its ABI must take
the new ABI (`@paved/chain` does).

Events of `Account` (`HallComponent`, flat variants: the selector is the name), beside the purse's `CobblesSpent` (reasons
`'TOWN_HALL'` and `'LAYOUT_SLOT'`, spender `Account`):

| Event | Keys | Data |
|---|---|---|
| `Founded` | `player_id: felt252` | `starter: u8` (the starter layout, 0 to 63) |
| `TownHallUpgraded` | `player_id: felt252` | `level: u8`, `slots: u8` (the village's slots at it) |
| `LayoutSlotBought` | `player_id: felt252` | `slot: u8` |

The indexer knows the three by name and skips them (`IGNORED`); it applies the `CobblesSpent` emitted with them.

## The chests (#1187, Contracts v2 B3): granted with the spoils, opened, claimed (`Account`); `Rewards` removed

Built from `docs/architecture/village-rewards.md`. Not deployed yet. `open_chest` and `claim_chest` act for their caller
(`player_id` the caller's address); opening calls the VRF's provider and nothing else, claiming calls nothing.

### `Account` (`paved::systems::account::IAccountChests`, impl `AccountChestsImpl`; `paved::ports::spoils::ISpoils`, impl `AccountSpoilsImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `ISpoils::grant(player_id, spoils)` | a reporter of `Account` | as #1185, and now the chest: `chest` 1 basic, 2 rare, 3 epic (0 none) and `league` of the packed spoils queue a chest (origin PvP for the source `XP_ATTACK`, Story for `XP_STORY`); a PvP chest after the day's 3, or any chest past 8 pending, is dropped with `ChestDropped` | as #1185; `'Chest: invalid rank'` above 3 (the former `'Setup: spoils unsupported'` is gone) |
| `open_chest()` | any account | its oldest pending chest opened (never a chest of its choice, so a revealed draw cannot be moved to another chest): one VRF draw, `draw_salt('CHEST', player, opened)`, gives its distinct plans (as many as its rank) and its Cobbles (10, or 0), credited at once | `'Chest: chest open'`, `'Chest: no chest'`, the VRF's (`'VRF: no provider'`, `'VRF: one draw per tx'`, `'VRF: not first consume'`) |
| `claim_chest(choice: u8)` | any account | the plan `choice` (0 first) of its open chest into its inventory; the chest closed | `'Chest: none open'`, `'Chest: invalid choice'` |
| `chests(player_id: felt252) -> Chests` (view) | anyone | `Chests { pending: u64, count: u8, day: u32, today: u8, rank: u8, plans: u32, cobbles: u8, opened: u32 }`: the queue (a byte an entry, the oldest low: rank [0, 2), league [2, 7), origin [7]), the PvP chests granted today, the open chest (its plans a byte each, the first low; 0 none) and the openings so far | |
| `set_vrf_provider(provider)` | the owner | the provider of the openings | `'Ownable: caller is not owner'`, `'VRF: provider is zero'` |
| `vrf_provider() -> ContractAddress` (view, `IDrawable`) | anyone | | |

The client opens with `[request_random(Account, Source::Salt(vrfSalt('CHEST', player, chests.opened))), open_chest()]`. No VRF provider is set on `Account` by its constructor or by today's `scripts/deploy.sh`: the owner's `set_vrf_provider` must come before the first opening.

Events of `Account` (`ChestComponent`, flat variants; `DrawableComponent`'s `VrfProviderSet`):

| Event | Keys | Data |
|---|---|---|
| `ChestGranted` | `player_id: felt252` | `rank: u8`, `league: u8`, `origin: u8` (0 PvP, 1 Story), `index: u8` (its place in the queue at the grant; later openings move it down) |
| `ChestDropped` | `player_id: felt252` | `rank: u8`, `origin: u8`, `reason: u8` (1 the day's cap, 2 a full queue) |
| `ChestOpened` | `player_id: felt252` | `rank: u8`, `origin: u8`, `plans: u32`, `cobbles: u8` (credited to the purse) |
| `ChestClaimed` | `player_id: felt252` | `plan: u8`, `copies: u16` (held after it) |

The indexer knows the four by name and skips them (`IGNORED`).

**Removed**: the `Rewards` contract and its ABI (`contracts/abis/Rewards.json`; `@paved/chain` keeps a frozen copy for the
v1 village's client, `packages/chain/src/legacy/rewards-v1.abi.json`), and `Missions`' `IMissionsRewards` (`set_rewards`,
`rewards`, `credit_reward`) with its event `RewardsSet`. A game over no longer grants a v1 reward. `CobblesClaimed`'s kind
6 (a v1 reward taken as Cobbles) is retired.

## The daily tile shop (#1188, Contracts v2 B4) (`Account`)

Built from `docs/architecture/village-rewards.md`, section 11. Not deployed yet. `buy_tile` acts for its caller (`player_id`
the caller's address) and calls no other contract.

### `Account` (`paved::systems::account::IAccountShop`, impl `AccountShopImpl`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `buy_tile(day: u32, slot: u8, confirmed_price: u32)` | any account | offer `slot` (0 to 2) of today's shop (`day` = `time / 86,400`) at the price the page showed (10, 20 or 50 Cobbles by rarity): one copy of its plan into the inventory; each offer once a day | `'Shop: closed'`, `'Shop: not a slot'`, `'Shop: price changed'`, `'Shop: bought'`, `'Setup: not enough cobbles'`, in that order |
| `shop_offers(day: u32) -> u32` (view) | anyone | the plans of `day`'s 3 offers, a byte each, slot 0 in the low byte (game-core's `shopOffers`) | |

**`purse(player_id) -> Purse` changes shape again**: `Purse { cobbles: u64, xp: u32, estate: u8, shop: u32 }`, `shop` the day of
the player's last purchase times 8 plus the bitmap of that day's offers bought (bit `i` slot `i`); a client that decodes
`Purse` by its ABI must take the new ABI (`@paved/chain` does).

Events of `Account` (`ShopComponent`, a flat variant), beside the purse's `CobblesSpent` (reason `'SHOP_TILE'`, spender
`Account`):

| Event | Keys | Data |
|---|---|---|
| `TileBought` | `player_id: felt252` | `day: u32`, `slot: u8`, `plan: u8`, `price: u32` |

The indexer knows it by name and skips it (`IGNORED`); it applies the `CobblesSpent` emitted with it.

## The village v2 (#1189, Contracts v2 B5): layouts round the Town Hall (`Village`); the v1 village removed

Built from `docs/architecture/village-v2.md`, sections 6 to 12. Not deployed yet. `save_layout` and `activate_layout` act for
their caller (`player_id` the caller's address). A save reads `Account`'s estate (`IEstate::estate`, one call) and lays the
layout on the `Engine` class (one library call); an activation calls nothing.

### `Village` (`paved::systems::village::IVillage`, impl `VillageImpl`; `IVillageAdmin`, `IEngineHost`)

| Entry point | Who | What | Errors |
|---|---|---|---|
| `constructor(owner, estate, engine_class)` | deployment | `estate`: the `Account` a layout is checked against; `engine_class`: the class of `Engine` | `'Village: address is zero'`, `'Engine: class is zero'`, `'Engine: wrong class'` |
| `save_layout(slot: u8, tiles: Span<felt252>) -> u32` | any account | its layout saved into `slot` (0 to 2), its score returned. `tiles`: the tiles packed nine a felt (25 bits each: plan [0, 8), orientation [8, 11), x + 64 [11, 18), y + 64 [18, 25), cells relative to the Town Hall's south-west cell; five in the low `u128` half, four in the high one), in the canonical order (a breadth-first walk from the Town Hall's four cells, neighbours north, east, south, west: game-core's `buildOrder`). Saving the active slot changes what attackers face at once | `'Village: not a slot'`, `'Village: bad packing'`, `'Village: not founded'`, `'Village: slot locked'`, `'Village: too many tiles'`, `'Village: invalid plan'`, `'Village: invalid orientation'`, `'Village: town hall cell'`, `'Village: duplicate cell'`, `'Village: not held'`, `'Village: not connected'`, `'Tile: cannot place'`, `'Village: out of order'` (the order: section 8 of the note) |
| `activate_layout(slot: u8)` | any account | `slot` made its active layout | `'Village: not a slot'`, `'Village: slot empty'` |
| `layout(player_id: felt252, slot: u8) -> Layout` (view) | anyone | `Layout { slot: u8, tiles: u8, slots: u8 (the Town Hall's at the save; 0: none saved), score: u32, packed: Span<felt252> }` | |
| `active_layout(player_id: felt252) -> Layout` (view) | anyone | the active slot's layout: what an attack faces | |
| `set_estate(estate)`, `estate()` | the owner; anyone | the `Account` read | `'Ownable: caller is not owner'`, `'Village: address is zero'` |
| `set_engine_class(class_hash)`, `engine_class()` | the owner; anyone | as `Story`'s (#1211) | as `Story`'s |

Events of `Village` (`LayoutComponent`, flat variants; `EngineHostComponent`'s `EngineClassSet`):

| Event | Keys | Data |
|---|---|---|
| `LayoutSaved` | `player_id: felt252` | `slot: u8`, `tiles: u8`, `slots: u8`, `score: u32`, `active: bool` (the slot is the active one), `packed: Span<felt252>` |
| `LayoutActivated` | `player_id: felt252` | `slot: u8` |
| `EstateSet` | | `estate: ContractAddress` |

The founding is `Account.found()` then `Village.save_layout(0, starter)` in one multicall (the starter layout the address
picks, `rules/starters.ts`). No deployment and no indexer reads `Village` yet.

**Removed**: v1's `found`, `buy_parcel`, `demolish`, `place`, `village`, `cells`, `tiles`, `is_owned`, `parcel_of`,
`parcel_price`, `parcel_level`, `next_demolition`, `set_purse`, `purse`, `set_max_cells`, `max_cells`, `set_placer`,
`is_placer`, and their events (`VillageFounded`, `ParcelBought`, `TilePlaced`, `TileDemolished`, `PurseSet`, `MaxCellsSet`,
`PlacerSet`). `Arena`'s `Attack` loses `parcels` (bits [48, 56) of its slot are free), and its moves no longer check a
territory (`'Arena: outside territory'` is gone): the board is the defender's Town Hall, the deck its active layout's plans.
`@paved/chain` keeps frozen copies of the v1 `Village` and `Arena` ABIs (`packages/chain/src/legacy/`) for the v1 client.

## The attack v2 (#1190, Contracts v2 B6): round the Town Hall (`Arena`); the end through `Matchmaker` to `Account` and `Missions`

The design is `docs/architecture/pvp-attacks.md`. `Arena` plays each move on the `Engine` class (#1180) and makes no call on a
move; its rules are `AttacksComponent`'s (`paved::attack`).

| Entry point | Who | What | Errors |
|---|---|---|---|
| `constructor(owner, matchmaker, village, story, provider, engine_class)` | deployment | the wiring, the VRF provider, the class of `Engine` | `'Arena: address is zero'`, `'Engine: class is zero'`, `'Engine: wrong class'` |
| `start(defender) -> u32` | any account | its attack on `defender`, the opponent it drew in `Matchmaker`: the snapshot (one view of `Village` or `Story`), then `Matchmaker.start_attack`; the deck ordered by the start's VRF word (the client puts `request_random(Arena, Salt(vrfSalt('ATTACK', attacker, id)))` first, `id` the attack's number); a defender with no layout saved, or an NPC with no level, is skipped (`AttackSkipped`, the match cancelled). Returns the attack's number | `'Arena: attack open'`, `'Matchmaker: nothing drawn'`, `'Matchmaker: not the drawn'`, `'Matchmaker: attack started'` |
| `play(discard: bool, orientation: u8, x: u32, y: u32) -> u8` | the attacker | the tile in hand discarded or built (the engine's checks); no VRF request. The last move ends the attack; returns its stars, 0 before | `'Arena: no attack'`, `'Tile: already exists'`, `'Tile: no neighbors'`, `'Tile: cannot place'`, `'Engine: invalid orientation'`, `'Engine: invalid position'` |
| `surrender()` | the attacker | ends its open attack at 0 stars, its score kept | `'Arena: no attack'` |
| `attack(attacker) -> Attack` (view) | anyone | `Attack { id: u32, status: u8 (0 none, 1 open, 2 finished, 3 surrendered, 4 skipped), defender, npc: bool, target: u32, game: u32, size: u8, played: u8, started_at: u64, score: u32, stars: u8 }` | |
| `queue(attacker) -> Array<u8>` (view) | anyone | the plans in view: the tile in hand and the next two (empty: no attack open) | |
| `npc_level(npc_id) -> NpcLevel`, `set_npc_level`, `set_wiring`, `wiring`, `set_vrf_provider`, `set_engine_class`, `engine_class` | anyone; the owner | as v1, and as `Story`'s engine class | `'Ownable: caller is not owner'`, `'Arena: invalid npc'`, `'Arena: address is zero'` |

Events of `Arena` (flat variants): `AttackOpened`, `AttackFinished`, `AttackSkipped` unchanged; `AttackPlayed` (key `attacker`;
`id: u32`, `index: u8`, `plan: u8`, `discard: bool`, `orientation: u8`, `x: u32`, `y: u32`, `score: u32`, the running score);
`TileDrawn` (key `attacker`; `id: u32`, `draw: u8`, `plan: u8`): a tile entering the view, three at the start, one a move.

`Matchmaker`: `start_attack(attacker, defender, playable: bool) -> Match` (an operator: `defender` the drawn opponent, the
attack started, or the match cancelled when not `playable`) replaces `start_attack(attacker) -> (ContractAddress, u8)` and
`cancel_match`; `settle(attacker, stars)` keeps its signature and calls `Account.grant` (the `Spoils` of the stars; none at 0
stars) and `Missions.report_outcome` (the `Herald`). `Matchmaker` must be a reporter of `Account`.

`Missions`: `report_outcome(player_id, outcome: felt252, rival_id: felt252)` (`IHerald`, a reporter only: `outcome` is the
tally in the low half, then `mode` [0, 8), `stars` [8, 16), `flags` [16, 24), `league` [24, 32), `rival_league` [32, 40) in the
high half; mode 1 an attack; flags 1 won, 2 three stars, 32 uncounted (groups only); `league` and `rival_league` the new peak
of the player and of `rival_id` when each entered a league group, 0 none; another mode `'Herald: invalid mode'`) replaces
`report_pvp(player_id, stars)`; `Matchmaker.settle` no longer calls `report_league` (kept for other reporters).

**Removed**: `Arena.expire`, `Arena.deck`, `Arena.moves` (the moves are the `AttackPlayed` events), `Matchmaker.cancel_match`,
`Missions.report_pvp`. `@paved/chain` keeps the frozen v1 `Arena` ABI (`packages/chain/src/legacy/`) for the v1 client.

## Breaking change #1211 (Contracts v2 A7): `Challenge` and `Story` on the `Engine` class

`Challenge` and `Story` run their moves through `Engine`, a declared class reached by library call
(`docs/architecture/class-headroom.md`, "As built: `Story` and `Challenge` on `Engine`"). The entry points a player calls
and their events are unchanged: the engine's code runs as the host, so `GameSpawned`, `Built`, `Discarded`, `Queued`,
`Scored`, `GameOver` and the rest are emitted from the host's address with the same keys and data.

| Change | `Challenge` | `Story` |
|---|---|---|
| Constructor | `(owner, token, missions, engine_class)` | `(owner, missions, engine_class)` |
| New, `paved::engine::IEngineHost` | `set_engine_class(class_hash)` (owner), `engine_class() -> ClassHash` | the same |
| New event | `EngineClassSet { class_hash }` (data only), at the constructor and each `set_engine_class` | the same |

- `set_engine_class` reverts `'Ownable: caller is not owner'` for anyone but the owner, `'Engine: class is zero'` on zero,
  `'Engine: wrong class'` on a class whose `version` is not the engine's, and fails on a class without `version`.
- With the slot at zero (an in-place upgrade before the owner's call), `spawn`, `spawn_free`, `build`, `discard`,
  `surrender` and `submit_run` revert `'Engine: class not set'`; the views answer.
- `scripts/deploy.sh` declares `Engine` first (it is not deployed: the deployment file has no `contracts.Engine`; the
  record keeps `classes.Engine`), and the indexer knows `EngineClassSet` by name and reads nothing from it.

## Change #1191 (Contracts v2 B7): milestones, the tutorial, the bonus, the `Herald`'s Challenge mode

Additions; nothing is removed. The rules and the measures are in `docs/architecture/quests.md`, "As built: milestones and the
tutorial on chain".

| Contract | New | Notes |
|---|---|---|
| `Missions`, `IMissionsMilestones` | `list_quest(quest_id)` (owner), `claim_milestone(kind, period, step)`, `claim_tutorial_step(step)`, `tutorial(player_id) -> Tutorial { claimed: u8, reached: u8 }`, `milestones(player_id, kind, period) -> MilestonePeriod { period: u64, done: u8, claimed: u8 }` (the kind's one slot; a period it no longer holds reads as nothing done), `set_challenge_off(off)` (owner), `challenge_off()`, `set_village(village)` (owner, once), `village()` | refusals: `'Missions: no milestone'`, `'Missions: milestone claimed'`, `'Missions: not reached'`; `'Tutorial: no step'`, `'Tutorial: step claimed'`, `'Tutorial: step locked'`, `'Tutorial: step not done'`; `'Missions: village already set'`, `'Missions: village is zero'`, `'Missions: village not set'` |
| `Missions`, `IHerald::report_outcome` | mode 2, a Challenge game over: the tally of `paved::quests::encode` in `outcome`'s low half | `Challenge`'s game over now calls it in place of `report` |
| `Missions`, `claim_daily_credit`, `claim_weekly_credit` | with `challenge_off`: the week pays 60 Cobbles (`BonusClaimed`) in place of a credit and counts the PvP weeklies; the day is refused `'Setup: no live quest'` | unchanged otherwise |
| `Account`, `IFacts` | `facts(player_id) -> u32` (bit 2 a chest opened, bit 4 a tile bought, the level from bit 8) | a view |
| `Village`, `IFacts` | `facts(player_id) -> u32`: 1 once the player has saved a layout with a tile, kept when it is emptied later | a view |

New events of `Missions`, known by name to the indexer and read by no table yet: `QuestListed { quest_id, kind }`,
`MilestoneClaimed { player_id, kind, period, step, cobbles, balance }`, `TutorialStepClaimed { player_id, step, cobbles,
balance }`, `BonusClaimed { player_id, period, cobbles, balance }`, `ChallengeOffSet { off }`, `VillageSet { village }`.

