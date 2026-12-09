# Quests and achievements (P7, design)

> Removed contracts (#1200): `Setup`, `Daily`, `Tutorial` and `Lobby` no longer exist (`Setup` was split into `Account` and `Missions` (A4, #1182), `Daily` is `Challenge` since D-23, `Tutorial` left in D-21 (the tutorial is off chain), `Lobby`, a class declared and never deployed, left in D-24). Where this document names them, it describes those contracts as they were; the deployed set is `contracts-v2.md`, section 23.

Design of Paved's daily quests and achievements, built on Grim World's `quiver_quest` and `quiver_achievement`.
Documents only: no code and no dependency is added by this PR. The list in the next section is **accepted (P-22, 2026-10-07)**, with the design choices below; the rest of the
document says how it will be built.

Rules that bind this design (`docs/programme/DECISIONS.md` O-1, `docs/programme/OPERATIONS.md`): quiver comes **by
pinned published version on scarbs.xyz only, never git or path**; what Paved needs from quiver goes to the Overseer
as a request to Grim World, never as a PR to quiver; golden games stay identical; every gameplay test carries a gas
budget; toolchain Scarb 2.20.1 / snforge 0.64.0.

Sources read: `contracts/src/components/playable.cairo`, `tutoriable.cairo`, `hostable.cairo`, `systems/daily.cairo`,
`events.cairo`, `leaderboard.cairo`, `models/game.cairo`, `store.cairo`, `structure/assessment.cairo`,
`structure/forest.cairo`, `constants.cairo`, `docs/measures/baseline.md`, `docs/architecture/leaderboard.md`,
`docs/architecture/indexer.md`; quiver (read only, clone `/home/claude/projects/quiver`, and the published packages
as Scarb downloaded them): the two READMEs, `CHANGELOG.md`, `GAS.md`, `Scarb.toml`; Nums and Glitchbomb (read only,
`contracts/src/elements/{quests,achievements,tasks}`, `components/playable.cairo`).

## Planned: D-20 to D-25

The design below is as built for P7. Five decisions of 2026-10-13 change where it runs and who reports
(`docs/programme/DECISIONS.md`; inventories in `leaderboard.md`, "D-20" to "D-24"); the rules of the quests and the
achievements, their tasks and their targets do not change:

- **D-20 (built)**: On the Podium is credited from the indexer's daily leaderboard, no longer from the `tournament`
  view (below, "On the Podium"). The on-chain ranking is gone (PM's ruling 1, 2026-10-13): the contract no longer
  reports task 9 (`WIN`); a Champion, if wanted, is credited by the indexer (below, task 9; `leaderboard.md`, "As built:
  D-20").
- **D-21 (built, below "As built: D-21 and D-24")**: the tutorial leaves the contracts. First Stone (achievement 1, task 10) is credited by a claim the player
  calls, `claim_tutorial()`, idempotent, with **no on-chain check** that the tutorial was played (P-49 (2)). Every
  wording below where `Tutorial` or `TutoriableComponent` reports task 10 at its game over is obsolete from D-21 on.
- **D-23**: `Daily` becomes Challenge. The quests stay daily (they reset each UTC day) and keep their rules; "Daily
  game" in their descriptions reads "Challenge game", and a title that names the mode follows it (Daily Run). Titles
  and descriptions are not on chain (`define_quest` takes ids, tasks and a schedule).
- **D-24, D-25 (built, below "As built: D-21 and D-24")**: the quests and achievements live in a separate contract, **Setup** (the D-24 system, named by
  D-25), with the quiver components and the owner-only definitions; this is the "separate `Quests` contract"
  alternative of "How Paved integrates quiver" below, now chosen. **Challenge reports**, once per game over, as an
  allowlisted reporter (`report(player_id, quests, achievements)`); **Training never reports** (it is off chain, D-22);
  the tutorial claim is on Setup. Design: `leaderboard.md`, "D-24".

## What Nums and Glitchbomb do

Both are Dojo games using the Arcade `quest` and `achievement` components, with the same shape.

- **Tasks are the unit.** A task is an identifier plus a description (`Task::Filler`, `Task::Grinder`, ...). A quest
  or an achievement is a target on one task (or a few). Tiers are separate definitions on one task (Nums:
  `GrinderOne/Two/Three` on the task `Grinder` at 100 / 500 / more games; `PlacerOne..Three`, `PowerOne..Three`).
- **Daily quests** have `duration = interval = ONE_DAY` (Glitchbomb), or a day inside a 3-day interval (Nums), and no
  reward, but a meta quest: Nums' `DailyFinisher` ("complete all the daily quests", target 3) is the only one that
  rewards (`reward() -> true`, a game). Glitchbomb grants reward games from the quest callback.
- **Achievements** carry `points` (15 to 60 in Glitchbomb), a title, a description, an icon and a group; `points` is
  display only.
- **Progress is reported on every action** (`quest.progress(..., Task::Filler, 1)` in Nums' `set`, one call per
  placed number). That is affordable on Dojo's cost model. It is not on Paved's: see "Cost" below. Paved reports
  **once per game**.

## The list (accepted, P-22, 2026-10-07)

Everything below is derived from what the contracts already compute: the score, the `Scored` events (category, size,
points), the game-over data (`score`, `built`, `discarded`, tournament rank returned by `Leaderboard::submit`), and
the mode. Nothing needs a new rule of the game. **Targets are first guesses**, to be calibrated (see "Risks").

### Tasks

A task id is a non-zero `u32` that the package treats as opaque. The game owns these constants
(`contracts/src/constants.cairo`, at implementation).

| Id | Task | One unit is |
|---|---|---|
| 1 | `GAME_FINISHED` | A Daily game over (any, ranked in its tournament or not) |
| 2 | `STRUCTURE_SCORED` | A `Scored` event of a road or a city: one per structure, on the move that closes it |
| 3 | `POINTS` | A point of a finished game's score (reported once, the game's final score) |
| 4 | `FOREST_SCORED` | A `Scored` event of a forest: one per forest, on the move that closes it (D-18: no longer one per character), emitted even with 0 points (`Scored` with points 0, one `count_forest`) |
| 5 | `WONDER_SCORED` | A `Scored` event of a wonder: one per structure, on the move that closes it |
| 6 | `BIG_STRUCTURE` | A road or a city scored with size of at least `BIG_SIZE` (8, to calibrate) |
| 7 | `HIGH_SCORE` | A finished Daily game with a score of at least `HIGH_SCORE` (4,000, to calibrate) |
| 8 | `PODIUM` | A place in the top 3 of a closed day's tournament (from D-20: of the indexer's daily leaderboard). **Not reported by the contract** (see "On the Podium" below) |
| 9 | `WIN` | A finished Daily game that took rank 1. **Not reported by the contract since D-20** (no on-chain ranking); defined, never reused; an indexer-credited Champion would use it |
| 10 | `TUTORIAL_FINISHED` | A Tutorial game over (obsolete from D-21: the player's `claim_tutorial()`, unchecked) |

Tutorial games count for task 10 only: the tutorial is free, so it must not feed dailies, which are tied to the paid
Daily.

### Daily quests (4 in v1, 1 defined)

**Four dailies a day, not seven (the PM's ruling of 2026-10-14).** With v2a's three rotating dailies
beside these four, a day showed seven, against Nums' three and Glitchbomb's five. The fresh deployment defines **Daily Run (id 1)
only** of the table below; quests 2 to 4 are **not defined** and their ids stay unused (see "Four dailies a day" under v2a). The
table stays as the accepted v1 list (P-22) and the record of the three tasks and targets the rotation now carries.

Schedule of each: `start` a multiple of 86,400 (so a day rolls over at 00:00 UTC, exactly where Paved's tournament id
`timestamp / 86400` rolls over), `end = 0`, `duration = interval = 86,400`, no prerequisite. The count is per UTC day,
summed over the player's games that **end** that day (a game over after midnight counts for the day it ends in). Each
is reachable in one Daily game, so a player is not pushed to buy several entries.

| Id | Title | Description | Condition (task, target) | Reset | Reward |
|---|---|---|---|---|---|
| 1 | Daily Run | Finish today's Daily. | `GAME_FINISHED` 1 | each UTC day | none |
| 2 | Master Builder | Score six roads and cities in a day. | `STRUCTURE_SCORED` 6 | each UTC day | none |
| 3 | Into the Woods | Close a forest: it scores its closed roads and cities. | `FOREST_SCORED` 1 | each UTC day | none |
| 4 | Point Chaser | Collect 3,000 points in a day: the **sum of the scores of the day's finished Daily games**, not a single game. | `POINTS` 3,000, summed over the day's finished Daily games | each UTC day | none |

Not proposed for v1: a Nums-style finisher ("complete the four", +1 task reported from the claim hook). It needs
storage mode and a reward to mean anything (see "Quest mode").

### Achievements (9)

No window (`start = end = 0`); `points` is display only. The three `Settler` tiers are three achievements on the same
task, as the package intends.

| Id | Title | Description | Condition (task, target) | Points |
|---|---|---|---|---|
| 1 | First Stone | Finish the Tutorial (from D-21: claimed, not checked on chain). | `TUTORIAL_FINISHED` 1 | 10 |
| 2 | Settler I | Finish a Daily game. | `GAME_FINISHED` 1 | 10 |
| 3 | Settler II | Finish 10 Daily games. | `GAME_FINISHED` 10 | 20 |
| 4 | Settler III | Finish 50 Daily games. | `GAME_FINISHED` 50 | 40 |
| 5 | Grand Builder | Score a road or a city of 8 tiles or more. | `BIG_STRUCTURE` 1 | 20 |
| 6 | Forester | Score 10 forests. | `FOREST_SCORED` 10 | 20 |
| 7 | Pilgrimage | Score a wonder. | `WONDER_SCORED` 1 | 30 |
| 8 | High Roller | Finish a Daily game with 4,000 points or more. | `HIGH_SCORE` 1 | 30 |
| 9 | On the Podium | Take a place in the top 3 of a day's tournament. | `PODIUM` 1, reported by the indexer | 50 |

A tenth, `Champion` (`WIN` 5), is left out to keep the list at nine. Until D-20 task 9 was reported anyway (the rank
the game took at its game over), so that the ruling could add it without a contract change; since D-20 the contract
has no ranking and never reports it: a Champion would be credited by the indexer from its daily leaderboard of a
closed day, as On the Podium is.

### On the Podium (orchestrator's choice under P-22)

**From D-20 (P-48 (6), built).** The `tournament` view goes with the prize, so the indexer credits On the Podium
from **its own daily leaderboard**: after a day closes, the players of ranks 1 to 3 of that day's leaderboard, by
its existing ranking rule, D-P6-1 (`docs/architecture/indexer.md`, "What is derived" and "Decided here"): one row per
player, by best score descending, ties broken by the chain order of the `GameOver` event `(over_block, over_tx,
over_idx)`, earliest first, over the games whose `GameOver.day_id` (`tournament_id` before D-20) is that day. One difference with the
contract's ranking: the leaderboard ranks players, the contract ranked games, so a player can no longer hold two
podium places; the three places go to three different players. **What the contract still does for this quest:
nothing on chain.** It never reported task 8 (`constants.cairo`); it keeps emitting `GameOver` with the day in
`day_id`, which the leaderboard groups on. The paragraph below is the design as built before D-20.


The contract cannot know a final rank before the day ends: a later game can push a player out of the top 3. So
`PODIUM` is **reported by the indexer**, not by the game-over report: after the day ends, the indexer reads the
contract's `tournament` view of that day, at a served head whose timestamp is past the day's `end_time` (the same
read as the D-P6-5 cross-check, `docs/architecture/indexer.md`), and credits each player holding a rank 1 to 3.
It is exact (the view is the contract's own ranking), never early, and does not depend on the player doing anything.
Why not at `claim`: a player in the top 3 who never claims would never get the achievement. Consequence for the
contract: the game-over report carries tasks 1 to 7 and 9 only, at most 8 entries (since D-20, tasks 1 to 7: at most
4 + 5 entries, task 9 no longer reported); task 8 stays defined for the
achievement and is credited off the contract's report path (the indexer applies it as it applies windows).

### What the ruling decided

1. The list, its titles and its targets: accepted as in the tables above.
2. **Rewards: none in v1.** Achievement points are shown, never read by a rule; dailies give nothing. A reward
   (a free Daily entry, `PAVED`) belongs with P8, which owns the economy and its audit. Reverse: the PM wants a reward
   now; then quests move to storage mode (below) and the reward is granted from the claim hook.
3. Quest mode, achievements in event mode (the package has no other), and the integration shape (below).

## How Paved integrates quiver

### Which version, and from where

| | `quiver_quest` | `quiver_achievement` |
|---|---|---|
| Published on scarbs.xyz | yes: versions 0.1.0 and **0.2.0** | yes: versions 0.1.0 and **0.2.0** |
| Checksum of 0.2.0 (registry index) | `sha256:15f0a3710a47...` | `sha256:a66de3292e92...` |
| Cairo / `starknet` required | `cairo-version ^2.20.0`, `starknet ^2.20.0` | same |
| `snforge_std` | `^0.64.0`, dev only (not a consumer's dependency) | same |
| Edition of the published manifest | `2024_07` | `2024_07` |
| Licence | MIT | MIT |
| Other dependencies | none | none |

How this was checked, on 2026-10-07: the registry index of both packages
(`https://scarbs.xyz/api/v1/index/qu/iv/<name>.json`) lists the two versions each, and Scarb downloaded 0.2.0 of both
into its registry cache. **Provenance (confirmed by Grim World):** both
0.2.0 packages on scarbs.xyz are built from quiver commit `2e6bb77392335a5420b2ff331f072f66f265c16f`, tags
`quiver_quest-v0.2.0` and `quiver_achievement-v0.2.0`. quiver main's `STATUS.md` says published. An earlier reading
of this document said "unpublished": that came from a stale local clone, 19 commits behind its remote, and was wrong.

**Toolchain against Paved's.** Paved is Scarb 2.20.1 (Cairo 2.20.0) / snforge 0.64.0 exact, package edition `2023_11`
(`contracts/Scarb.toml`). quiver 0.2.0 is built with the same compiler and snforge (its ARC-10), and its published
manifest says edition `2024_07`; an edition is a property of a crate, so a `2023_11` consumer is allowed, and this
was tried rather than assumed. A scratch package, edition `2023_11`, `starknet = "2.20.1"`,
`quiver_quest = "=0.2.0"`, `quiver_achievement = "=0.2.0"`, importing both components, resolved and built with
Scarb 2.20.1 (`RAYON_NUM_THREADS=1`, capped at 8 GB): `Finished` in 4.35 s, peak 675 MB, no error. The same scratch
package refused to resolve under Scarb 2.19.4 (`required Cairo version ^2.20.0`), which is the reason the toolchain
bump (P3) came first. Nothing of the contracts was built against it: the real build and `snforge` come with the
implementation.

**Pin (O-1).** `quiver_quest` and `quiver_achievement` are pinned **exactly `=0.2.0`** in `contracts/Scarb.toml`, so a later
0.2.x is a deliberate PR; `contracts/Scarb.lock` is committed and records the checksums. No `git`, no `path`. A
breaking release is announced by Grim World to the Overseer (O-1).

### Shape: embedded in the game contracts, internal layer only

The recommended shape follows the usage example of both READMEs ("this consumer ... exposes only the views and calls
the internal layer from its own entrypoints, after its own checks"):

- `Daily` embeds `QuestComponent` and `AchievementComponent` (`#[flat]` events, like its other components),
  `AchievementViewImpl` and `QuestViewImpl` (views only), and the **internal impls**. It does **not** embed the
  external `QuestImpl` / `AchievementImpl`: no `progress` entrypoint exists for a client or another contract.
- (Obsolete from D-21.) `Tutorial` embeds the two components too, but only to emit task 10. Progress reads no definition (the achievement
  package says so: "reads no definition there"), so the definitions live in `Daily` only and `Tutorial` stores
  nothing for this.
- Tracking: `TrackAll` for both, because the indexer reads definitions from `AchievementDefined` / `QuestDefined`.
- A separate `Quests` contract that `Daily` and `Tutorial` call as registered reporters is the alternative. It keeps
  quiver out of the game classes and gives one registry and one event source, at the price of a cross-contract call on
  the game-over path, a reporter check (one storage read), a new deployed contract, a new ABI and a new line in
  `deployments/<network>.json`. It is the fallback if the class size or the review of the game classes asks for it.
  Recommendation: embedded, because it is the cheapest and cannot fail on a registry (see "Risks").

### Access control

The table is P7's; since D-24 the definitions are `Setup`'s owner's and `progress_many` runs in `Setup`, from an
allowlisted reporter's `report` (below, "As built: D-21 and D-24").


| Action | Who | How |
|---|---|---|
| `define`, `retire` (quests and achievements) | the `Daily` owner (`OwnableComponent`, already there) | New owner-only entrypoints `define_quest`, `define_achievement`, `retire_quest`, `retire_achievement` that check the owner and call the internal layer. A definition is created once and a retired one cannot be redefined (package rule). The wrappers (in `Lobby`) also refuse a task total of 0 (`'Daily: task total is zero'`) and a task id repeated within one definition (`'Daily: task id repeated'`) (P-30); the indexer excludes any such definition already on chain from its answers and counts it in `GET /v1/head` `checks.definitions_excluded`. |
| `progress`, `progress_many` | **the game flow only** | Called from `PlayableComponent` / `TutoriableComponent` through the internal layer. No external entrypoint, no reporter registry, so no client can emit progress. |
| `accept`, `abandon`, `claim` | nobody in v1 | Event-mode quests have no acceptance and no claim. In storage mode they would be `authorize_player(caller, player_id)` with the caller equal to the player's account. |

`player_id` is the account address as a felt (`get_caller_address().into()`), the same id the other events use, so the
indexer joins quest and achievement events with `GameOver` on one key.

### Quest mode: event for v1, storage later

`progress` takes a `Mode` per call.

| | `Mode::Event` (proposed for v1) | `Mode::Storage` |
|---|---|---|
| Reads and writes | none | the player's held list, and per held quest a progress and a record slot (created: 474,106 snforge / about 453,500 network per slot) |
| Events | `QuestProgressed { player_id, task_id, count }` per merged non-zero entry | `QuestCompleted` per completion, plus the hooks |
| Acceptance, claim, hooks | none: the indexer applies the daily window and the sum | yes: accept (at most 4 held), claim, `on_quest_complete`, `on_quest_claim` |
| Cost of the report at game over | see "Cost" | measured by quiver at `MAX_HELD` = 4: 3,244,843 (slots existing) to 6,460,843 (slots created) L2 gas, up to 1.37M per held quest; with a hook writing a slot, 8.34M |

Event mode fits a proposal with no reward: a daily quest is "done" when the indexer sums the day's `QuestProgressed`
to the target. Its cost is the cost of the achievements', with no per-player state. It does not stop a player from
"completing" a quest in the UI only: since nothing is claimed on chain, there is nothing to cheat. **Storage mode is
chosen the day a quest must grant something on chain** (P8): the cost is then 3.2M to 6.5M L2 gas on the closing move,
about +45 % to +90 % of today's worst move, which is a decision to take with the economy, not now.

Mixing modes on one quest is forbidden by the package ("progress in one mode is invisible to the other"), so the
choice is per quest and a quest defined for event mode that later needs a reward is retired and redefined under a new
id.

A daily quest in event mode needs its window enforced by the indexer, not the package: `QuestDefined` carries
`start`, `end`, `duration`, `interval`, and the indexer takes the event's block timestamp.

## Where progress is recorded in the game flow

### The shape: counters in the game, one report at game over

Reporting on every scoring move would add a call to moves that today cost 5.9 M to 7.3 M (the open simple move's
ceiling is 5,869,212, the worst case's 7,325,796: `contracts/tests/gas.cairo`). Paved instead **counts in the game and
reports once, when the game is over**:

- `Game` gains four small counters, kept in `GameState` (below): structures scored (task 2), forests scored (4),
  wonders scored (5), big structures scored (6).
- `assess` (`models/game.cairo`) today returns whether a structure scored; it is the place that sees every scoring
  (`assess_generic`, `assess_wonder`, `assess_forest` in `structure/`, each emitting `Scored`). Each of the three adds
  one to the right counter next to the `add_score` it already calls. No new storage access: the counters ride in the
  game state that every move already rewrites.
- At game over, one helper in `PlayableComponent`, next to `end_in_tournament` and called from the same three places
  (`discard`, `surrender`, `build`: today `if game.is_over() { end_in_tournament(...) }`), builds the report from the
  game and from the rank that `end_in_tournament` now keeps (`Leaderboard::submit` already returns it, 1 to 3 or 0,
  and the call site ignores it today), and makes **one `progress_many` per component** (quest, achievement), each with
  at most 8 entries (the package bound is 16 per call, one call per player per transaction). Since D-20 there is no
  rank: `end_in_tournament` is `end_in_day`, which ranks nothing, and the report holds no task 9.
- `TutoriableComponent` does the same at its own game over (last build, last discard; never surrender, P-28) with the single entry of task 10.

| Call site | File | Report |
|---|---|---|
| `build` game over | `components/playable.cairo` | tasks 1 to 7 and 9 from the game and the rank (since D-20: tasks 1 to 7 from the game, no rank) |
| `discard` game over | `components/playable.cairo` | same |
| `surrender` game over | `components/playable.cairo` | same |
| Tutorial game over (last build, last discard; never surrender, P-28); obsolete from D-21: `claim_tutorial()` on Setup | `components/tutoriable.cairo` | task 10 |

A game that is never finished reports nothing: that is by design (a daily is "finish today's game" first), and a
player who wants their partial scoring to count can `surrender`.

**Storage of the counters.** `GameState` is two felts: the seed, and one word with the 128-bit deck bitmap
(`tiles`) in its low half and, in its high half, `tile_count`, `score`, `discarded`, `built`, `over`, `held_tile`,
`characters` (dead since D-18, written 0) (88 of the 128 bits; `store.cairo` `set_game_state`). The felt252 bound leaves about 35 of the high bits,
and the four counters need about 23 (7 + 6 + 4 + 6, saturating). **No new slot, so no new 0.45M storage write**; the
layout of `GameState` changes (`docs/architecture/native-storage.md` is updated by the implementation), the public
views do not (they build their own structs, `public-interface.md`), and nothing is deployed on a public network, so
there is nothing to migrate. To confirm at implementation: the exact bit budget, and that a `Game` with four more
fields does not move the gas of the moves beyond measurement noise.

**Alternative without a layout change.** Make the call on each move whose `assess` returned a scoring, with the
tally of that move. No counters and no `GameState` change, but every scoring move pays a report (0.3 M to 0.5 M,
estimate) and a game reports as often as it scores. Not recommended; it is the fallback if the bit budget does not hold.

### What the report does not need from the contracts

Everything above is in the game state. A "streak" (days in a row) is not on the list: Nums has `Streak` achievements,
but a streak is the indexer's to compute from the daily `GAME_FINISHED` events and is left out of v1.

## Cost

**Gas guard (P-22).** If the measured cost on the closing move goes above **+1.5 M L2 gas**, the implementation
comes back to the project manager before merging.

**Estimates, not measures.** quiver measured its own calls through a dispatcher with snforge (`GAS.md` of 0.2.0):

| Call | L2 gas |
|---|---|
| `quest.progress`, event mode, 1 entry | 212,366 (baseline deployed) |
| `achievement.progress`, 1 entry | 213,636 |
| `progress_many` worst, 16 entries, 16 events (both packages) | 1,821,093 to 1,835,803 |
| Grim World's result transaction, 8 tasks in two calls | 838,408 |
| Per extra distinct entry | about 69,000 |

From these, for Paved:

| | Estimate | Basis |
|---|---|---|
| Every move that is not a game over | about 0: the counters are bits of a word that is already written; a few additions per scoring | no storage access added, no call |
| A game over | +0.4 M to +1.4 M L2 gas, on top of the closing move | two `progress_many` of up to 8 entries each, from 2 x ~0.21 M (1 entry) to 2 x ~0.65 M (8 entries); the internal layer skips the dispatcher and the reporter read the figures above include, so it is likely lower |
| Against the closing move today | +5 % to +19 % of the worst move's ceiling (7.33 M); the leaderboard update alone is 0.18 M to 0.52 M | `contracts/tests/gas.cairo` ceilings |
| Storage per player | none | event mode, nothing keyed by a player |
| Storage for the definitions | 4 quests + 9 achievements, one task each: one slot each (`define` 1 task: 722,550 / 701,944 network for an achievement) | one-off, admin, in a few transactions (the package caps a transaction near 25 single-task definitions under its 20 M rule) |
| Class size | to measure: two components in `Daily` and `Tutorial` | |

**How it will be measured** (the method of `docs/architecture/leaderboard.md` "Effect on gas"): a bench test that
ends a game with the report against the same game without it (whole-test snforge L2 gas, difference), for a game
over that scores, one that does not, and the Tutorial's; `contracts/tests/gas.cairo` scenarios a0 to j keep their
ceilings, and the figures of the non-final moves must not move beyond the noise of the existing ceilings (+5 %);
a new ceiling for the closing move with the report; the numbers recorded in `docs/measures/baseline.md`. Golden games
stay identical (the score does not change); they gain assertions on the emitted `AchievementProgressed` /
`QuestProgressed` events of the full-deck game and of the forest cases. Memory: measure first,
`prlimit --as=8589934592 -- /usr/bin/time -v snforge test <filter>`, as `AGENTS.md` says.

## Events the indexer reads

All are emitted by `Daily` (and task 10 by `Tutorial`); the indexer of `docs/architecture/indexer.md` adds them to
the events it already watches, filtered by emitter address.

| Event | Fields | Used for |
|---|---|---|
| `QuestDefined` | quest id, schedule (`start`, `end`, `duration`, `interval`), tasks, conditions | the board of the day, the target |
| `QuestProgressed` | `player_id`, `task_id`, `count` | the day's sum per player and quest |
| `AchievementDefined` | achievement id, window, tasks, `points` | the list, the targets |
| `AchievementProgressed` | `player_id`, `task_id`, `count` | the tiers reached |
| `QuestRetired`, `AchievementRetired` | id | stop counting |

Which fields are keys and which are data is the package's ABI; the indexer takes it from the regenerated
`contracts/abis/Daily.json`. The rule the indexer computes is the package's: sum the counts of a task whose block time
is in the window and before a retirement, saturate at the target, a tier once reached is kept. The indexer stays
display only and rebuildable from the chain.

Titles, descriptions, icons and the order of the list are **not on chain** (the packages store ids, tasks, targets,
windows, points): they live in the client or in the indexer's config, keyed by id.

## What Paved needs from quiver (list for the Overseer, to forward to Grim World)

Nothing blocks the proposal: both packages are published, build on Paved's toolchain, and cover the list in event
mode. Two requests, none a PR to quiver (the provenance one is answered, above):

1. **An API guarantee on the game-over path.** That `progress_many` through the internal layer, with at most 16
   entries, non-zero task ids and non-zero counts, **cannot revert** in event mode, for the life of 0.2.x. The
   READMEs state "progress never reverts for a quest-level reason" for storage mode and bound the entries; Paved
   wants it stated for event mode as a guarantee, because a revert there would stop a game from ending. **Open:
   until Grim World answers, the implementation guards the call itself** (Q-1).
2. **A note for later:** the achievement storage design ("per-task counters, one packed slot per (player, task)")
   announced "for a later version". Paved needs it only if a rule of a contract has to read an achievement (a P8
   reward gated by a title); it is not needed for this proposal.

## Risks

| # | Risk | Mitigation |
|---|---|---|
| Q-1 | **A revert in the report stops a game from ending** (and skips the leaderboard submit). | The internal layer checks no caller and no reporter; the only failures are the bounds (more than 16 entries, task id 0), which the code cannot reach (8 fixed entries, constant ids); zero counts are dropped, not refused. Order of the game-over path: `end_in_tournament` first, report after, so the ranking is written before anything of quiver runs. A test of the game over with every counter at its maximum. Guarantee asked of quiver (request 1, open). **Until Grim World answers whether event-mode `progress_many` can revert within its bounds, the implementation guards the call so that a game over never fails because of quests**: the entries are built from constants and counters clamped to their field widths, their number (at most 8 against the bound of 16), the non-zero task ids and the dropped zero counts are checked before the call, and a test ends a game with every counter at its maximum and with every count zero, and asserts the game over, the ranking and the `GameOver` event happen. The separate-contract shape is worse here: a failing external call needs a catchable failure, which is **to confirm on the network version** before choosing it. |
| Q-2 | **The closing move costs +0.4 M to +1.4 M** and the class grows. | Measured before merge with the method above; ceilings recorded; the alternative of reporting per scoring move is worse. If the cost is not accepted, achievements only (one call) halves it. |
| Q-3 | **`GameState` layout change** touches goldens and tests that build a `Game`. | Counters are not part of the score: goldens stay identical (never edited). Done in its own PR with the baseline gas of the non-final moves. Nothing is deployed on a public network. |
| Q-4 | **Targets are guesses.** 3,000 points a day, 4,000 for High Roller, `BIG_SIZE` 8, six structures: the only reference is the greedy bot of the full-deck golden (3,554 points over 38 tiles). | Calibrate before defining, from the golden bot, a few scripted games and the first devnet plays. A definition cannot be edited, only retired and replaced: calibrate before the definitions go to a shared network. |
| Q-5 | **Bots and a predictable daily seed** (R-4, D-3): a player can precompute the day's best game, so `HIGH_SCORE`, `PODIUM`, `WIN` and the point quest say little about skill. | No reward in v1, so nothing to farm. Revisit with the seed's own fix before P8 gives anything a value. |
| Q-6 | **Day boundary.** A game that starts one UTC day and ends the next ranks in no tournament (`tournament_id` 0) but still reports. | By design: quests count the day a game ends. A quest whose `start` is not a multiple of 86,400 would roll over at another hour: the package does not check it, so the definition script asserts it and a test checks it against `TournamentImpl::compute_id`. |
| Q-7 | **Event mode trusts the emitter.** Anyone could deploy a contract emitting a look-alike `AchievementProgressed`. | The indexer filters by the `Daily` and `Tutorial` addresses of `deployments/<network>.json`. |
| Q-8 | **A published breaking release** or a re-publish under the same version. | Exact pin and committed lock (checksum); O-1's announcement path; the first build in CI would fail on a changed checksum. |
| Q-9 | **Edition `2024_07` dependency of an `2023_11` package.** It builds today (scratch package, Scarb 2.20.1). | Re-run at implementation on the real package, and again at every toolchain bump. |
| Q-10 | **Definitions cannot be changed** once defined (a retired id cannot return). | Ids are never reused; titles and descriptions are off chain and can change; the ruling is final for the targets. |

## Implementation order (after the ruling)

1. Pin, build, embed (no counters yet): the two components in `Daily` and `Tutorial`, owner entrypoints, `define`
   script and a regenerated `contracts/abis`; tests of access and of the definitions. One PR.
2. Counters in `GameState`, the report at game over with the guard of Q-1 (inputs bounded and checked before the call,
   with its test), tests (events of the golden games), the gas bench and the
   ceilings. One PR; the figures replace the estimates of this document.
3. Indexer: the events above and the read API (quests of the day with progress, achievements and tiers), by the
   META track, then the client by the CLIENT track.

An audit is not planned for 1 and 2 (events only, no money, no player-writable state); one is planned if the ruling
moves quests to storage mode with a reward.

## As built (P7 contracts)

What the contracts PR (`feat: P7 quests and achievements on quiver 0.2.0 (contracts)`) does, and where it differs
from the design above. Figures are L2 gas, measured on Linux with `contracts/tests/gas.cairo` (the call alone,
`get_available_gas()` right before and after), pinned toolchain.

- **Dependencies.** `quiver_quest = "=0.2.0"` and `quiver_achievement = "=0.2.0"` in `contracts/Scarb.toml`, checksums in
  `contracts/Scarb.lock`. Both build under the `2023_11` edition of the package.
- **Where it runs (S1, `class-headroom.md`).** The quiver components, the report and the quest definitions are in the
  `Lobby` class. `Daily` and `Tutorial` declare the components (storage and events, so the ABI and the layout are
  the interface's) but embed no quiver code: `Daily.build` makes ONE library call, `Lobby.report(tally)`, only when
  the game ends; `Tutorial.build` likewise makes `Lobby.tutorial_report()`. `discard` and `surrender` already run in
  `Lobby` and report there, with no extra call. The owner-only `IDailyQuests` (`define_quest`, `retire_quest`,
  `define_achievement`, `retire_achievement`) are wrappers on `Daily` that call `Lobby`. **The owner check is in
  `Lobby`** (`assert_only_owner` on the `Ownable` storage of the caller, whose wrappers are the only way in, since
  `Lobby` is never deployed); `e2e::quests` tests that a non-owner reverts through `Daily`. A recurring quest must
  start on a multiple of 86,400 (`'Daily: quest not on UTC day'`, Q-6). `Tutorial` declares the achievement
  component only, to report task 10 (a quest component there would emit a `QuestProgressed` for a task no quest
  uses; accepted by the orchestrator). No quiver view is embedded anywhere (class size); definitions and progress
  are read from events.
- **Counters.** `Game` gains one field, `counts: u32`, holding `structures` (7 bits), `forests` (6), `wonders` (4) and
  `big` (6), saturating, read with `structures()`, `forests()`, `wonders()`, `big()`. It sits at bit 88 of the high
  half of the `GameState` word (23 bits, up to bit 111 of 123): no new slot. `Store::set_builder` keeps it.
- **Report.** `PlayableComponent` returns the tally as one `u128` at game over (0 when the game is not over, so a
  move that does not end the game pays nothing for it), after `end_in_tournament` (which now returns the rank) and
  after `GameOver`; `Lobby` makes one `progress_many` per component from `paved::quests`, with its own list: the
  quests get tasks 1 to 4 (at most 4 entries), the achievements tasks 1, 4, 5, 6, 7 and 9 (at most 6). Zero counts
  are dropped. Tutorial reports task 10 with one `progress`, never on a surrender (P-28). The design's single list of 8 entries is split because
  each entry is an event (about 70k).
- **No runtime guard (ruling P-23).** `progress_many` reverts in event mode only on more than 16 entries or a task id
  0; both are decided by the array built from constants. `paved::quests::tests` proves the bounds on every shape of
  report, for both lists (rank 0 to 3, scores around the thresholds, counters at 0, 1, 15 and at their maximum), and
  `e2e::quests` ends a game with every counter at its maximum and with every count zero and asserts the game over,
  the ranking and `GameOver`.
- **Definitions** are not made by the contracts' constructor: the accepted list is defined with the entrypoints above
  (`e2e::quests::define_accepted_list` is the list as calls). The script that does it on a network belongs with the
  deploy task.
- **Class sizes** (release; felts; `scripts/class-sizes.sh`; cap 81,920 Sierra and CASM, programme limit 90 %):

  | Class | Sierra S1 | CASM S1 | Sierra PR | CASM PR | Of the cap | Margin to 90 % |
  |---|---:|---:|---:|---:|---:|---:|
  | `Daily` | 31,129 | 69,062 | 32,507 | **72,424** | 88.4 % | 1,304 |
  | `Tutorial` | 30,361 | 66,059 | 30,642 | 66,689 | 81.4 % | 7,039 |
  | `Lobby` (declared only) | 21,226 | 47,299 | 26,759 | 58,636 | 71.6 % | 15,092 |
  | `Account` | 1,307 | 2,879 | 1,307 | 2,879 | 3.5 % | |
  | `Token` | 1,611 | 4,374 | 1,611 | 4,374 | 5.3 % | |

  `Daily` grows by 3,362 felts: the tally encoding in `build`, the call to `Lobby.report`, the four wrappers and the
  `counts` unpack. The plan of section 4 of `class-headroom.md` was at most 72,408 (16 felts less).
- **P-28.** First Stone is credited only when the Tutorial ends by placing or discarding its last tile, never by
  surrender. For P8: if a reward ever attaches to Daily Run or Settler, revisit whether a surrender counts. (Daily
  keeps counting any finished game, surrender included: it is paid.) Tests: `e2e::quests`
  `test_quests_tutorial_game_over_on_the_last_build_credits_task_10`, `..._last_discard_...` and
  `test_quests_tutorial_surrender_credits_no_task_10`; the Daily game over is tested on the last `build`, on the last
  `discard` and on `surrender`, each with its events after `GameOver`.
- **Event order.** At a game over the order is `GameOver`, the quest events, then the achievement events
  (`e2e::quests::test_quests_game_over_every_counter_at_maximum`, from `spy.get_events()`).

### Indexer (P7)

The indexer side is in `docs/architecture/indexer.md` ("Daily quests and achievements", "As built (P7 indexer ...)"): it
decodes the six events, applies the schedule, window, retirement and saturation rules above per player and per UTC day
(Point Chaser is the sum of the day's `POINTS` reports), credits On the Podium from the `tournament` view once the day has
closed (from D-20: from its own daily leaderboard, "On the Podium" above), and serves `GET /v1/definitions`, `GET /v1/players/{player_id}/quests?day=` and
`GET /v1/players/{player_id}/achievements`. Prerequisites (`conditions`) are served and not applied.

## As built: D-21 and D-24

Built by step D (brief `docs/briefs/d-setup-quests.md`), paths under `contracts/src/`. The rules, the tasks, the
accepted list and the tally's encoding (`quests.cairo`) are unchanged; what moved is where they run.

- **`Setup`** (`systems/setup.cairo`) holds quiver's `QuestComponent` and `AchievementComponent`: the internal layer
  only, event mode, `TrackAll`; `authorize_admin` is `Setup`'s owner (the external layers are not embedded, so it gates
  nothing today). `Ownable` and `Upgradeable` like the other systems (D-17).
- **Definitions**: `define_quest`, `retire_quest`, `define_achievement`, `retire_achievement` on `Setup`, owner-only,
  with the checks of P7 and P-30 (a recurring quest starts at 00:00 UTC, every task total positive, no task id twice).
  Their messages are now `'Setup: quest not on UTC day'`, `'Setup: task total is zero'` and `'Setup: task id
  repeated'` (were `'Daily: ...'`). No script of the repository defines the list: it is run by `Setup`'s owner (it was
  run against `Daily` by hand before).
- **Reporters**: `set_reporter(reporter, allowed)`, owner-only, writes both components' allowlists (quiver's
  `set_reporter`, which emits `QuestReporterSet` and `AchievementReporterSet`). `is_reporter(reporter)` reads it.
- **The report**: `report(player_id, quests, achievements)` reverts `'Quest: not reporter'` for any other caller, then
  runs `progress_many` on each component: one `QuestProgressed` and one `AchievementProgressed` per (merged) entry.
  `Setup` reads one allowlist, the quests' (`set_reporter` is the only writer of both and writes them together), to save
  a storage read on every game over.
- **Who reports for whom**: `Daily` only, at each game over (build, discard or surrender), one external call, for the
  caller of the move, who must be the game's player (`PlayableComponent`: `builder_of(caller)` then `assert_exists`,
  `'Builder: does not exist'` otherwise), with the entries of `quest_entries` and `achievement_entries` of the tally
  (at most 4 and 5). A move that does not end the game reports nothing. `Economy.record` follows, in `Daily`, as before.
- **The tutorial claim**: `claim_tutorial()`, by the player for itself: the first call sets
  `tutorial_claims[player]` and emits `AchievementProgressed { player_id, task_id: 10, count: 1 }` (First Stone); any
  later call returns with no effect, no revert and no event. `tutorial_claimed(player_id)` reads the flag. No check of
  the tutorial, no registration check, no value (P-49 (2)).
- **Events**: every quiver event is `Setup`'s from its deployment on; `Daily`'s ABI declares none of them any more (the
  components are no longer declared in `Daily`; their storage stays, dead, `upgrades.md`). Past events from `Daily` and
  `Tutorial` stay history (P-51 (5)).
- **Tests**: `tests::e2e::setup_system` (`Setup` alone), `tests::e2e::quests` (the definitions on `Setup`, the reports
  of a game over through the real contracts, the claim against the accepted list), `tests::e2e::cold_paths` (one report
  per game over, by build, discard and surrender, none otherwise, and a move by another player reverts before any).


## As built: v2a, definitions only

Brief `docs/briefs/quests-v2a-definitions.md` (track CORE; the PM's rulings of 2026-10-14 on `quests-v2.md`, class (A)).
**Definitions only**: no contract code changes, no class changes, no ABI change, no indexer change. The 19 definitions
are `Setup` owner calls (`define_quest`, `define_achievement`) that `scripts/deploy.sh`'s fresh path sends in the same
multicall as the v1 set, so the fresh Sepolia deployment ships them. **No reward on any of them** (the reward question
is the owner's, R0 by default, `quests-v2.md` 2.2). Every target is a first guess to calibrate (Q-4), like v1's.

**Task ids 11 to 18 are reserved** (`constants.cairo`, `TASK_RESERVED_FIRST` and `TASK_RESERVED_LAST`): no task takes
one, the contract reports none, and no v2a definition uses one. The ids the v2 proposals name for them are `ROAD_SCORED`,
`CITY_SCORED`, `HUGE_STRUCTURE`, `GAME_PAID`, `NO_DISCARD`, `STREAK_DAYS`, `STAKED_GAME`, `STAKE_UNITS`; only a later
ruling gives one a meaning. v2a uses tasks 1 to 7 only, all already reported (`quests.cairo`): tasks 2, 3 and 4 reach the
quests; 1, 4, 5, 6 and 7 reach the achievements.

### Rotating daily quests (9, ids 5 to 13)

Three families (roads and cities scored, forests scored, points), three targets each. Every quest lasts one UTC day in a
**3-day interval** (`duration` 86,400, `interval` 259,200, no `end`), and its `start` is an offset of 0, 1 or 2 whole days:
Setup checks only `start % 86400 == 0`. The quest live on a UTC day is the one whose offset is the **day number mod 3**
(`floor(time / 86400) mod 3`; 2026-10-14 is day 20,740, so offset 1: quests 6, 9 and 12), so each day shows one quest of
each family and the targets rotate: three live a day, beside Daily Run, four a day in all (see "Four dailies a day" below). Counts are per UTC day over the games that end
that day, as v1's.

| Id | Title (CLIENT's) | Task, target | Start offset | Live when day mod 3 is |
|---|---|---|---|---|
| 5 | Small Works | `STRUCTURE_SCORED` 4 | 0 | 0 |
| 6 | Public Works | `STRUCTURE_SCORED` 8 | 86,400 | 1 |
| 7 | Great Works | `STRUCTURE_SCORED` 12 | 172,800 | 2 |
| 8 | Woodland Walk | `FOREST_SCORED` 2 | 0 | 0 |
| 9 | Deep Woods | `FOREST_SCORED` 3 | 86,400 | 1 |
| 10 | Old Growth | `FOREST_SCORED` 4 | 172,800 | 2 |
| 11 | Warm-Up Score | `POINTS` 2,000 | 0 | 0 |
| 12 | Strong Day | `POINTS` 5,000 | 86,400 | 1 |
| 13 | Grand Day | `POINTS` 8,000 | 172,800 | 2 |

### Four dailies a day

The PM's ruling of 2026-10-14 (from CLIENT's finding on #424): **Daily Run (quest 1) always live, plus the three rotating
ones**, so four dailies a day. v1's quests 2 to 4 (Master Builder, Into the Woods, Point Chaser) are not defined.

**The rotation is unchanged: no fold needed.** Their tasks are already the three families of ids 5 to 13, so folding them in
adds no task. What the rotation loses is only the exact v1 targets (6 structures, 1 forest, 3,000 points); the nearest
rotating rows are 4 / 8 structures, 2 forests, 2,000 / 5,000 points. Each family still shows one quest a day, the live count
is 1 + 3 = 4, and every day's set is different from the day before's (3-day cycle). The alternative (a 4-day interval with
12 quests) was not taken: it would add three quests of the same three tasks and keep the weekly cycle off the day count.
Reversal: lengthening the rotation is a new set of definitions (a definition cannot be edited), so it needs new ids.

| Day number mod 3 | Daily Run | Roads and cities | Forests | Points |
|---|---|---|---|---|
| 0 | quest 1 | quest 5 (4) | quest 8 (2) | quest 11 (2,000) |
| 1 | quest 1 | quest 6 (8) | quest 9 (3) | quest 12 (5,000) |
| 2 | quest 1 | quest 7 (12) | quest 10 (4) | quest 13 (8,000) |

**Ids 2 to 4 stay unused, not reused.** A client text for 2 to 4 (Master Builder, Into the Woods, Point Chaser) then cannot
label a different quest, and a past indexer row or toast for those ids (none on a fresh deployment, but possible on the
earlier one) keeps its meaning. Ids are never reused anyway (Q-10). The slot tables in `deploy.sh` follow `FRESH_QUESTS`, so they
hold 13 entries, not 16.

**Every quest and achievement the fresh deployment defines** (29 definitions; the window is `duration` in `interval`, from `start`):

| Id | Kind | Task, target | Window |
|---|---|---|---|
| quest 1 | daily | `GAME_FINISHED` 1 | 86,400 in 86,400, start 0 (each UTC day) |
| quests 2, 3, 4 | **not defined** | | |
| quests 5, 6, 7 | rotating daily | `STRUCTURE_SCORED` 4 / 8 / 12 | 86,400 in 259,200, start 0 / 86,400 / 172,800 |
| quests 8, 9, 10 | rotating daily | `FOREST_SCORED` 2 / 3 / 4 | the same |
| quests 11, 12, 13 | rotating daily | `POINTS` 2,000 / 5,000 / 8,000 | the same |
| quest 14 | weekly | `FOREST_SCORED` 5 | 604,800 in 604,800, start 345,600 (Monday 00:00 UTC) |
| quest 15 | weekly | `STRUCTURE_SCORED` 30 | the same |
| quest 16 | weekly | `POINTS` 20,000 | the same |
| achievements 1 to 16 | no window (start = end = 0) | see the achievements table and "Higher tiers" | none |

### Weekly quests (3, ids 14 to 16)

`duration = interval = 604,800` and `start` 345,600, **Monday 1970-01-05 00:00 UTC**, so a week runs Monday to Sunday
UTC (the epoch is a Thursday, so a start of 0 would have put the week boundary on Thursdays). The count is the sum over
the games that end in the week.

| Id | Title (CLIENT's) | Task, target |
|---|---|---|
| 14 | Weekly Forester | `FOREST_SCORED` 5 |
| 15 | Weekly Builder | `STRUCTURE_SCORED` 30 |
| 16 | Weekly Points | `POINTS` 20,000 |

### Higher tiers (7 achievements, ids 10 to 16)

No window; `points` display only, from 40 to 80.

| Id | Title (CLIENT's) | Task, target | Points |
|---|---|---|---|
| 10 | Forester II | `FOREST_SCORED` 50 | 40 |
| 11 | Pilgrimage II | `WONDER_SCORED` 10 | 50 |
| 12 | Grand Builder II | `BIG_STRUCTURE` 10 | 40 |
| 13 | High Roller II | `HIGH_SCORE` 10 | 50 |
| 14 | High Roller III | `HIGH_SCORE` 25 | 80 |
| 15 | Settler IV | `GAME_FINISHED` 250 | 60 |
| 16 | Settler V | `GAME_FINISHED` 1,000 | 80 |

Titles and descriptions are not on chain (`quests-v2.md`, class (A)): the ones above are proposals for the client's
`quests-view.ts`; until it knows an id the screens show `Quest #<id>`.

### How the fresh deployment defines them

`scripts/deploy.sh`, `FRESH_QUESTS` and `FRESH_ACHIEVEMENTS` (13 quests: ids 1 and 5 to 16; achievements 1 to 16), one
multicall of the definitions Setup does not hold, recorded as `definitions_tx`.

- Each definition's storage slots (quiver 0.2.0: `Quest_definitions`, `Quest_tasks`, `Achievement_definitions`) are read
  before the multicall: a defined one is not sent again, so a rerun sends only what is missing and a complete record
  sends nothing.
- After the multicall, and again in the smoke, every slot is compared with the packing of its table entry (schedule,
  task, total, points, the `defined` bit), not only tested for non-zero: a definition that is there but is not the
  specified one stops the run, since quiver refuses to define an id twice and a definition cannot be edited. A retired
  definition (the owner's `retire_*`) still passes: retirement is live state.
- `--check-only` says which definitions a run covers; `scripts/test-deploy-url.sh` runs the step and the smoke against a
  fake node (`--check-fresh-definitions`, a test hook of the rehearsal).

## As built: milestones and the tutorial on chain (#1191, Contracts v2 B7)

`Missions` holds what the client's `rules/quests.ts` and `rules/tutorial.ts` decide: a day's and a week's milestones, the
tutorial's eight steps, and a week's bonus Cobbles when the deployment has no `Challenge`. Three components, each with its own
storage, events and ports, assembled in `Missions` (`contracts-v2.md`, section 1):

| Component | Storage | Ports it needs | What it does |
|---|---|---|---|
| `MissionsComponent` (`components/missions.cairo`) | the ledger, the lists, `live`, `challenge_off` | `Access`, `Purse`, `Spoils`, `Milestones`, `Tutorial` | the reports; it counts the quests a report completes |
| `MilestoneComponent` (`components/milestone.cairo`) | `periods` | `Purse`, `Tutorial` | the quests done of a period, the milestones' claims |
| `TutorialComponent` (`components/tutorial.cairo`) | `tutorials` | `Purse`, `Facts`, `Games` | the steps known completed, the steps' claims |

The ports `Milestones`, `Tutorial` and `Games` (`ports/milestones.cairo`, `ports/tutorial.cairo`) are local in `Missions`;
`Facts` (`ports/facts.cairo`) is remote (`Village`, `Account`). The pure rules are `contracts/src/missions/milestones.cairo` and
`tutorial.cairo`. Parity with game-core is one fixture read by both sides: `contracts/fixtures/missions.json` (the milestones,
the bonus, the steps, 168 milestone claims and 360 tutorial claims with their refusals), `paved::tests::milestones` and
`packages/game-core/__tests__/missions-parity.test.ts`. No difference was found.

### The quests done of a period: a tally kept by the reports

- **Listed quests.** A quest pays nothing itself since #869 and #976, so the owner lists it for its period with no cobbles:
  `list_quest(quest_id)` makes the same checks and the same copy as `set_quest_cobbles` (one task the ledger sums, a daily or
  weekly schedule, no condition) and puts the id in its kind's list, with `cobbles` 0 (`QuestListed`). `claim_quest` refuses
  it (`'Setup: no cobbles'`); `set_quest_cobbles(id, 0)` and `retire_quest` take it out of the list. A quest with cobbles is
  listed too and counts the same.
- **Counted at the report that completes it** (proposal 1). A quest is done in a period when the period's sum of its task
  reaches its total. A report already reads and writes the period's sums (`Progress` for tasks 1 to 4, `PvpProgress` for 19
  to 22); it compares them before and after with the period's live quests and adds the quests whose total it crossed to the
  period's tally (`MilestonePeriod.done`, through the `Milestones` port: one read and one write, only when one was crossed).
  A quest is counted once: a later report starts above its total.
- **The live quests of a period** (`live`, one reusable felt per kind that carries its period, `pack_live`: the period, then up
  to `MAX_LIVE` (5) entries of a task and a total) are computed from the kind's list by the period's first report that needs
  them, whoever makes it, and kept; every other report of that period reads that one felt, and a later period's first report
  that computes its own overwrites it (#1178's gas rule 3: no new key a period). A period with no live quest, or with more than `MAX_LIVE`, keeps
  nothing: each report reads the list, so every live quest counts for every player (never the first five for some). A
  listing's change clears the felt: the next report computes it again, and a quest completed before it was listed is not
  counted (game-core's indexer counts what it sees; reported, the owner lists before the period starts).
- quiver stays (event mode), as open point 1's default: its completion hook needs its storage mode, whose report cost is
  "Cost" above (3.24M to 6.46M L2 gas). Against main, this change costs a game over +192,753 L2 gas with no quest listed
  (the two lists read) and an attack's report +466,591 (the same, and the tutorial's slot written by a player's first
  attack); with quests live, z78 and z79 below.
- **`claim_milestone(kind, period, step)`**: `kind` 1 a day (`period` its day number), 2 a week (its week number, Monday 00:00
  UTC from `WEEK_START`). Day: 3 done 10 Cobbles, 5 done 15; week: 3 done 50, 5 done 100. The claim reads the kind's one
  slot (`MilestonePeriod`: `period`, `done` and `claimed`, a bit per step), keyed `(player_id, kind)` and reused. The slot
  is written only when a report counts a quest done or a claim pays, so a later period replaces it at the first report
  that completes a quest in that later period; a report that completes none (an attack of 0 stars, say) leaves it alone.
  A period's milestones are therefore claimable until the player completes a quest of the same kind in a later period,
  then refused (`'Missions: not reached'`, nothing done in a period the slot no longer holds). Refusals in game-core's
  order: `'Missions: no milestone'`, `'Missions: milestone claimed'`, `'Missions: not reached'`. One call, the purse. A
  day's milestone is the tutorial's step 7 (`Tutorial` port). `milestones(player_id, kind, period)` reads the slot (`MilestoneClaimed`).

### The tutorial

- **One slot per player** (`tutorials`, a `u16`): the steps claimed `[0, 8)` and the steps known completed `[8, 16)`.
- **Where each fact lives**: step 2 (a Challenge game finished) is the record's lifetime games (`Games` port, no call);
  steps 3 and 4 (an attack settled, won) are told by the attack's report and step 7 by the claim of a day's milestone
  (`Tutorial` port), each written once in a life. Step 1 (a layout saved with a tile) is `Village`'s: `LayoutComponent`
  keeps `saved`, written by the first save with a tile and never cleared, so a layout emptied later keeps the step
  (`IFacts::facts`, a view of one slot). Steps 5, 6 and 8 (a chest opened, a tile bought, level 3) are `Account`'s. The
  claim reads the facts it needs and does not know yet, and keeps them.
- **The facts by views, at the claim.** #1191, proposal 3: "To add no call to those transactions, the claim of such a step
  reads the fact where it lives (one view call at the claim, paid once in a player's life) rather than being told at each
  action." A claim reads each fact it needs and does not know yet by its holder's view, `IFacts::facts`: `Village`'s (step
  1's layout), `Account`'s (steps 5, 6 and 8), and keeps it. No call is added to `Village`'s or `Account`'s actions.
- **The opening rule is game-core's** (`rules/tutorial.ts`: "the next step opens when the one before is completed, not
  claimed, so a forgotten claim never blocks the player"; "an action done before its step opened counts";
  `tutorialStepRefusal`): step `n` is claimable once it is not claimed and steps 1 to `n` are completed, with no earlier
  step claimed (`test_tutorial_step_claimable_with_no_earlier_claim`).
- **Calls.** `Account` is the purse too: its view and the credit are two calls at one address, read once (#1178's gas rule
  8). A claim whose facts are known makes one call (the purse); one that needs one holder's facts, two. The first claim to
  need both holders' facts (a step from 5 on, before any claim has read the layout) makes three, once in a player's life
  (z89): parity with the opening rule takes precedence there over #1191's "a tutorial step's claim at most two"; a player
  who claims in order (the client's path) never makes it.
- **One write of the slot** (#1178's gas rule 1): the claim reads `tutorials` once, adds the facts read in memory, checks
  the step, and writes the slot once: before the purse's call, or after `Account`'s view and credit (the deployment's own
  purse, which makes no call, so nothing re-enters the claim first).
- **`claim_tutorial_step(step)`**: step `n` needs steps 1 to `n` completed, whenever their action was done (the next step opens
  on completion, not on the claim). Refusals in game-core's order: `'Tutorial: no step'`, `'Tutorial: step claimed'`,
  `'Tutorial: step locked'`, `'Tutorial: step not done'`. 10, 10, 15, 15, 20, 20, 30 and 50 Cobbles, 170 in all
  (`TutorialStepClaimed`). `tutorial(player_id)` returns the slot. The wiring: `set_village(village)` (once, the owner, never
  zero; `VillageSet`); `Missions` must be a reporter of `Account`, as for every claim.
- First Stone (`claim_tutorial`, task 10) is unchanged and apart.

### Without the Challenge

- `set_challenge_off(off)` (the owner; `ChallengeOffSet`) is the deployment's flag. With it, a week's credit pays the bonus
  Cobbles (`BONUS_COBBLES`, 60, open point 2's default; `BonusClaimed`) instead of a free-game credit, and counts the PvP
  weeklies; a day's credit is refused (`'Setup: no live quest'`: the day has no bonus since #869). Every other rule is the
  same with or without it, and the Challenge's quests still count when it is there. `paved::tests::milestones` deploys no
  `Challenge`.
- Reported, not settled (game-core's rules): the tutorial's step 2 is a Challenge game and its step 7 a day's milestone, whose
  dailies are the Challenge's, so without the Challenge a player cannot get past step 1.

### The `Herald`'s Challenge mode

- `Challenge`'s game over reports through `IHerald::report_outcome` with `MODE_CHALLENGE` (2): the tally of
  `paved::quests::encode` in the outcome's low half. `Missions` builds the entries `report` took (a free game's, its
  achievements only) and writes the same ledger. A game over makes one call (`Missions`) and the report makes none
  (`test_herald_reports_a_challenge_game_with_no_call` runs it on a `Missions` with no purse). `report`, the entries built by
  the caller, stays in the ABI for the tests and tools that use it; its removal is a mechanical follow-up (about 50 test
  calls).

### Measured (test profile, snforge 0.64.0; main `76aa8ada6` against this change)

| Scenario | Main | This change |
|---|---:|---:|
| A closing move in its day, its game over reported, no quest listed (g) | 3,835,733 | 4,028,486 |
| The same in a week (x) | 4,130,315 | 4,472,361 |
| An attack's report, the player's first (z40) | 1,121,339 | 1,587,930 |
| `Missions.report_outcome` of a Challenge game, 7 quests completed: live known (z78) / the day's first (z79) | | 2,858,491 / 4,554,117 |
| `claim_milestone`, a day (z72, the tutorial's slot written) / a week (z73) | | 970,935 / 818,436 |
| `claim_tutorial_step`, two calls (z74: `Account`'s view, the purse) / one call (z75) / three, once in a life (z89) | | 1,892,145 / 1,606,571 / 2,100,576 |
| `list_quest` (z76) | | 1,544,720 |
| A week's bonus with no `Challenge` (z77) | | 1,469,906 |
| `set_village` (z80), `set_challenge_off` (z82) | | 299,640, 270,640 |
| Views: `village` (z81), `challenge_off` (z83), `tutorial` (z84), `milestones` (z85) | | 128,970, 127,560, 154,673, 191,420 |
| `Account.facts` (z86), `Village.facts` (z88) | | 332,944, 137,110 |

Each has its ceiling in `contracts/tests/gas.cairo` (measured + 5 %).
