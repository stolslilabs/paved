# PvP attacks v2: the attack round the Town Hall (#1190, Contracts v2 B6)

The attack of PvP v2 on chain, as game-core rules it (`packages/game-core/src/rules/attack.ts`, owner decisions of
2026-10-24 in #732 and #735): an unbounded board round the defender's Town Hall, a deck of ceil(1.15 x S) tiles, the tile
in hand and the next two in view, stars at 80 / 90 / 100 % of the village's score, then XP and a chest. It replaces the v1
attack of #643 (this note's earlier text, in git history before #1190): the defender's placed tiles drawn one by one by
the VRF, a cheap fit check per move, and a replay of the whole attack by its last move.

Part of the Contracts v2 plan (#1178, `contracts-v2.md`): the rules in components and pure modules, a port for each thing
`Arena` needs from another feature, no rule in a system file; the gas rules of section 4 of the plan. Built on #1180 (A2,
the `Engine` class), #1189 (B5, the layouts), #1185 (B1, the XP) and #1187 (B3, the chests).

## 1. Summary

| Call | Calls to other contracts (the VRF apart) | What it does |
|---|---:|---|
| `Arena.start(defender)` | 2 | one read of the defender's snapshot (`Village.active_layout`, or `Story.level` for an NPC), then one `Matchmaker.start_attack` (the drawn match checked, the shield, the hold, the start, or the match cancelled); one VRF word gives the whole deck; the board is laid by one library call to `Engine` |
| `Arena.play(discard, orientation, x, y)` | 0 | the tile in hand built or discarded by one library call to `Engine` on the attack's game (placement, assessment, the running score); the next tile enters the view |
| the end (the last `play`, or `surrender`) | 1 from `Arena`, 2 from `Matchmaker` | the stars from the score against the snapshot's; `Matchmaker.settle(attacker, stars)` moves the crowns and the shield, then one `Account.grant` (`Spoils`: the stars' XP, the chest, the league) and one `Missions.report_outcome` (`Herald`: the attack, its stars, the win, the three stars, the league groups reached) |

- **No replay.** Each move runs on chain on the engine, so the running score is the attack's score (section 7).
- **The deck from one VRF word**, extended by Poseidon, as game-core's `attackDeck`: the order is fixed at the start.
- **No storage list walked**: the moves are events (`AttackPlayed`), not storage (the v1 `RecordableComponent` goes).

## 2. The pieces

| Piece | File | Holds |
|---|---|---|
| `paved::attack::rules` (pure) | `contracts/src/attack/rules.cairo` | the deck's size, the deck from a random, the stars, the spoils of the stars (game-core's `rules/attack.ts`, `rules/xp.ts`, `rules/chests.ts`) |
| `paved::attack::packing` (pure) | `contracts/src/attack/packing.cairo` | the attack's slot, one felt |
| `AttacksComponent` | `contracts/src/components/attacks.cairo` | the attacks, the NPC levels, the wiring; `start`, `play`, `surrender`, the end |
| `DeckableComponent` (rewritten) | `contracts/src/components/deckable.cairo` | an attack's deck in draw order, a byte a plan, 31 a page; the tiles in view |
| `DrawableComponent`, `EngineHostComponent`, `OwnableComponent` (as they are) | | the VRF, the `Engine` class, the owner |
| `Arena` | `contracts/src/systems/arena.cairo` | the assembly only (`check-system-files.sh` checks it: its LEGACY line goes) |

Ports of `AttacksComponent`:

| Port | File | Implementation in `Arena` |
|---|---|---|
| `Matchup` (new): `start(attacker, defender, playable) -> Match`, `settle(attacker, stars) -> Settlement` | `ports/matchup.cairo` | remote, `Matchmaker` |
| `Snapshot` (new): `layout(player) -> Layout`, `level(campaign, level) -> StoryLevel` | `ports/snapshot.cairo` | remote, `Village` and `Story` |
| `Replay` (#1211): the board laid, a move played | `ports/replay.cairo` | local, the `Engine` class |
| `Draw` (#1211) | `ports/draw.cairo` | local, `DrawableComponent` |
| `Access` (#1181) | `ports/access.cairo` | local, the owner |

`Matchmaker` stays a system written before the rule (its LEGACY line stays, "not yet planned"); it calls the two remote
ports of the end directly: `Spoils` (`ports/spoils.cairo`, #1185) and `Herald` (new, `ports/herald.cairo`, owned by
`Missions`).

## 3. The start: two calls

v1 made five calls and more (`current_match`, `Village` twice, `tiles`, `start_attack`). v2 makes two, in this order:

1. **The snapshot**, one read: the client names the defender it drew (`Arena.start(defender)`, the `OpponentDrawn` of
   `search` or `next`); a player's active layout is `Village.active_layout(defender)` (its tiles, score and slots in one
   view, #1189), an NPC's level is `Story.level(campaign, level)` from `Arena`'s own map of NPC levels.
2. **`Matchmaker.start_attack(attacker, defender, playable)`**, the one entry point: it checks that `defender` is the
   drawn opponent (`'Matchmaker: not the drawn'`, so a client cannot name another village), and either starts the
   attack (the expired shields released, the attacker's shield dropped, the defender's shield, the hold of the 0-star
   cost) or, when `playable` is false, cancels the match (the next `search` is free). It returns the match (opponent,
   offer, cost, started). `current_match` and `cancel_match` leave the path; `cancel_match` goes.

**Playable**: a player's active layout with slots (a layout saved: even the Town Hall alone has a deck, of extras only),
or an NPC with a Story level. A defender that is not playable is skipped as in v1 (`AttackSkipped`, the VRF word drawn
and spent).

**The snapshot is copied** into the attack: the deck (its plans), the target (the layout's score), the board (the Town
Hall). The defender edits its layouts freely meanwhile, with no lock.

**The board** is laid by one library call to `Engine` (`replay` with no move, on a new kept game): the Town Hall's four
cells (`village::rules::town_hall_board`, the south-west cell tile 1, the three others placed), or an NPC level's starter
and placed tiles. Its game id is kept in the attack.

## 4. The deck

game-core's `attackDeck(plans, slots, random)`, the same in Cairo (`attack::rules::deck`):

- the size is `max(ceil(115 x S / 100), plans)`, S the snapshot's slots;
- the defender's plans in the layout's order, then extras up to the size, extra `i` the base deck's card
  `Poseidon(random, 'EXTRA', i) % 72` (`basePlanOf`);
- shuffled by Fisher-Yates from the end: for `i` from `size - 1` down to 1, `j = Poseidon(random, 'ORDER', i) % (i + 1)`,
  swap `i` and `j`.

`random` is the start's one VRF word (`draw_salt('ATTACK', attacker, id)`). The deck is written once, 31 plans a felt (two
writes for the largest, ceil(1.15 x 27) = 32). An NPC's deck is its level's plans, shuffled the same way with S = 0 (no
extras): game-core's `attackDeck(level.plans, 0, random)`.

**The queue of three** (`challenge-vrf.md`'s view): the attacker sees the tile in hand and the next two. The start emits
`TileDrawn` for the first three, each move for the one that enters the view, so the client reads the queue from the
receipts; the `queue` view gives it too. The order is fixed by the start: unlike the Challenge, a move draws nothing.
Its consequence: the deck is in public storage from the start (it was already derivable from the VRF word in game-core's
design), so a reader of the chain knows the whole order. The three in view are the UI's. This is game-core's rule; it is
stated here so the owner sees it.

## 5. A move: no call

`play(discard, orientation, x, y)` reads the attack's slot (the game, the deck's size and the moves played) and the page
of the tile in hand, then makes **one library call** to `Engine` (`replay` of one move on the attack's kept game: the
checks of a move, `checked` and `fits`, the placement, the assessment, the discard penalty). There is no territory: the
board is unbounded round the Town Hall, and v1's `Village.parcel_of` and fit-only check go. The engine's library call is
not a call between contracts (the plan's budget counts it as A2's accepted cost, D-32). The running score is in the
engine's game and in the attack's slot. `AttackPlayed` carries the move; `TileDrawn` the tile entering the view.

## 6. The end

The last move (the deck played out) or `surrender`:

1. **Stars** (`attack::rules::stars`, game-core's `attackStars`): 0 for a score of 0, else the marks reached among 80, 90
   and 100 % of the snapshot's target (`score x 100 >= p x target`). A surrender ends at 0 stars, its running score
   kept for the log (as the client's mock shows it).
2. **One call to `Matchmaker.settle(attacker, stars)`**: the hold given back, the seasons rolled, the crowns moved, the
   leagues climbed, the match ended (as v1). Then, from `Matchmaker`:
   - **one `Account.grant`** (`Spoils`): XP 0 / 5 / 10 / 20 by the stars (`level::curve::attack_xp`), the chest of the
     stars (`chests::rules::pvp_rank`: none, basic, rare, epic), source `XP_ATTACK`, and the attacker's league after the
     settlement (the chest's chance of Cobbles). A 0-star attack has no spoils: no call.
   - **one `Missions.report_outcome`** (`Herald`): the mode (attack), the stars and the flags (won, three stars) in
     one felt; `Missions` counts the PvP tasks and the day's and week's PvP ledger (v1's `report_pvp`, which goes).
3. **A league group reached rides on the `Herald`'s call**: the outcome carries the attacker's new peak and the defender's
   (`league`, `rival_league`, 0 when no village entered a group the season had not reached) and the defender's id, and
   `Missions` counts them in the same call (v1 called `report_league` once per village). Only the issue's exception keeps
   its own call: a season's close pays its league credit (`credit_league`). An NPC attack, which counts for no task while
   `MISSIONS_COUNT_NPC` is false, calls `Missions` only when the attacker entered a group (`FLAG_UNCOUNTED`).

An attack on an NPC village moves the attacker's crowns only, and reports nothing to `Account` or `Missions` while
`MISSIONS_COUNT_NPC` is false (v1's rule: an NPC attack gave no reward). The call counts of the acceptance are those of
an attack on a player.

## 7. Replay or running score (the issue's point 5): the running score

v1 checked each move cheaply (a free cell, the fit) and replayed the whole attack in its last move, the replay being the
only place the score was computed. v2 runs every move on the engine, so the score after the last move is already the
score a replay would give: the same code, on the same board, in the same order, in transactions that cannot be skipped
or reordered (each reads and writes the attack's slot). A replay would compute it a second time, doubling the attack's
engine gas for no new check. **Decided: no replay; the running score is trusted.** The moves stay in the events, so an
indexer or the client can replay an attack off chain (game-core's `QueuedAttack.replay`).

## 8. Storage

New names only where a layout changes (`upgrades.md`): v1's `attacks` changed its layout, so its slot is `attack_slots`; a fresh
deployment is the plan's default (#1178 open point 4).

| Variable | Key | Value |
|---|---|---|
| `attack_slots` | attacker | the last attack, one felt (`attack::packing`): `id` [0, 32) · `status` [32, 40) · `npc` [40, 48) · `target` [48, 80) · `game` [80, 112) · `size` [112, 120) · `played` [120, 128) in the low half; `started_at` [0, 64) · `score` [64, 96) · `stars` [96, 104) in the high half |
| `attack_defenders` | attacker | the defender |
| `npc_levels` | NPC id | `campaign` [0, 8) · `level` [8, 16) |
| `matchmaker`, `village`, `story` | | the wiring |
| `deck_plans` | `(attacker, id, page)` | 31 plans a felt, a byte each, the first in the low byte |
| `engine_class` | | the `Engine` class |

A move reads the attack's slot and one page, and writes the attack's slot (with the engine's game state): no list is
walked, no move is stored.

## 9. Open points (each with the default built)

1. **`Arena` and `Village` in one class** (it would remove the snapshot's call at the start). Default: two classes. On
   `Engine`, `Arena` and `Village` are each a few tens of thousands of felts at most; the merged class's CASM is
   estimated as the sum of their feature code (section 10 gives the measures), well under 73,728. The call saved is one
   view at the start of an attack (about 115,000 L2 gas in release, `contracts-v2.md` section 2), once per attack.
2. **X and the thresholds** (#732's open point 1). Default: X = 15 % and 80 / 90 / 100 %, constants of
   `attack::rules` (`DECK_PERCENT`, `STAR_PERCENTS`), as game-core's `ATTACK_DECK_PERCENT` and `ATTACK_STAR_PERCENTS`.
3. **NPC attacks and the spoils.** Default: as v1, no XP, no chest, no mission for an NPC attack (`MISSIONS_COUNT_NPC`).

## 10. Differences with game-core, reported (not settled in the contract)

- **The slots of the deck** are those stored with the active layout at its save (#1189's note, section 11), not the
  defender's Town Hall now: game-core reads "the defender's unlocked slots". They differ only when a defender upgraded its
  Town Hall since its last save; reading the current ones would cost a call to `Account` at the start.
- **The NPC deck**: game-core has no rule for an NPC village's attack beyond the board (`AttackRun`'s `placed`); the
  contract plays the level's plans shuffled by `attackDeck(plans, 0, random)`, the board its starter and placed tiles,
  the target its Story target.

## 11. As built (2026-12-03)

**Calls**, counted in `paved::tests::arena` (each callee mocked once at an address with no contract, so a second call, or a
call to anything else there, fails): `start` 2 (`Village.active_layout` or `Story.level`, then `Matchmaker.start_attack`;
the VRF provider apart), each `play` 0, the end 1 from `Arena` (`settle`) and 2 from `Matchmaker` on a win (`Account.grant`,
`Missions.report_outcome`), 1 at 0 stars (no spoils), and the same when a village enters a league group in the season
(`test_matchmaker_end_calls_2_when_a_league_group_is_reached`: Alice 390 to 422, Bob 390 to 410 by a defence).
`test_arena_calls_start_2_play_0_end_1`, `test_matchmaker_end_calls_2`.

**Sizes** (release CASM, `scripts/class-sizes.sh`, main `632c9b63a` against this change; the line is 73,728):

| Class | Main | This change |
|---|---:|---:|
| `Arena` | 65,994 | 18,065 |
| `Matchmaker` | 35,613 | 36,512 |
| `Missions` | 36,766 | 37,222 |

Open point 1, `Arena` and `Village` in one class: the two classes are 18,065 and 10,827 on `Engine`; merged they would share
the owner, the upgrade, the engine's host and the dispatchers (a few thousand felts), so about 25,000 to 29,000, far under the
line. The default (two classes) is kept: the call it saves is one view per attack's start.

**Gas** (L2 gas of the call alone, test profile, snforge 0.64.0; `contracts/tests/gas.cairo`, ceilings at measured + 5 %),
against v1's (`paved::tests::arena` at `632c9b63a`, its committed ceilings' measures):

| Call | v1 | v2 | |
|---|---:|---:|---|
| `start`, a layout of 26 tiles | 13,182,634 | 26,127,222 (z68) | the deck of 32 ordered (37 Poseidons) and written, the board laid by `Engine` on a kept game |
| a move | 4,281,619 | 7,729,529 (z69) | the engine's whole move (placement, assessment) instead of a fit check and a VRF draw |
| the end (the last move) | 245,468,090 | 15,654,996 (z70) | no replay; `settle` with the spoils and the report |
| `surrender` | 3,281,829 | 3,118,820 (z71) | |
| a whole attack of 26 moves | about 366,000,000 | about 235,000,000 | start + 25 moves + the end |

`Matchmaker.settle` (z20) 4,996,496 -> 6,198,616 and across a season's end (z32) 6,140,608 -> 7,624,132: the spoils' call to
`Account` (XP and chest in one grant); `report_outcome` (z40) 1,121,339, under the ceiling `report_pvp` had.

**Parity**: `contracts/fixtures/attack.json` (`packages/game-core/scripts/attack-fixture.ts`): 21 decks from a random word
(the starters at level 1, the Town Hall alone at levels 1 to 10, NPC decks with no slots), 144 star cases round the
thresholds, and 6 attacks played round the Town Hall (the running score after each move, the stars at 0 to 3). game-core's
`__tests__/attack-parity.test.ts` and `paved::tests::arena` (`test_parity_*`, the attacks played on `Arena` itself) read it;
both pass. No difference with game-core beyond section 10's.

**Removed**: `RecordableComponent` (the moves are `AttackPlayed` events), `paved::matchmaker::stars` (the stars are
`attack::rules::stars`), `Arena.expire` (it always reverted: no timeout), `Matchmaker.cancel_match` (in `start_attack`),
`Missions.report_pvp` (`report_outcome`). The `Herald`'s entry point is `report_outcome`: `Missions` already has a
`report` (the quests' report of `Challenge`).
