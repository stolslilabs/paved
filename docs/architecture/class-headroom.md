# Class headroom and the split of the game contracts (P-25, design)

> Removed contracts (#1200): `Setup`, `Rewards`, `Daily`, `Tutorial` and `Lobby` no longer exist (`Setup` was split into `Account` and `Missions` (A4, #1182), `Rewards` went into `Account` (B3, #1187), `Daily` is `Challenge` since D-23, `Tutorial` left in D-21 (the tutorial is off chain), `Lobby`, a class declared and never deployed, left in D-24). Where this document names them, it describes those contracts as they were; the deployed set is `contracts-v2.md`, section 23.

Ruling P-25 of the project manager: before the P8 design, a note on the headroom of every class (contents, size,
margin, how P8 fits), and "split a contract if needed rather than squeeze". This document measures where the bytes
go, measures the split options in prototypes, and recommends one split with its plan of pull requests.

Starknet caps a declared class at **81,920 Sierra felts and 81,920 CASM felts** (CASM is the bound that binds here;
bal7hazar/slingfall#12, O-41). The programme keeps every class at **at most 90 % of the cap, 73,728 felts** (R-9).

Sources read: `contracts/src/` (systems, components, structure, store, views, quests of #242),
`docs/architecture/{native-storage,structure-state,leaderboard,quests,public-interface}.md`,
`docs/programme/{OPERATIONS,PLAN}.md`, `contracts/deployments/README.md`, `scripts/{deploy,abis}.sh`,
`packages/chain/src/deployment.ts`, `packages/indexer/src/deployment.ts`, and PR #242 (P7, branch
`hp/paved-core/t-0074-p7-quests-and-achievements-contracts`, head `3f91639`).

## Summary

- **Today.** `Daily` is at 98.2 % of the cap on main and **111.8 % with P7** (#242 cannot be declared);
  `Tutorial` is at 91.9 % and 93.8 % with P7. Both embed the whole game engine; the move code alone (one copy of
  `build` with the structure state, placement, assessment and forests) is about **62,000 CASM felts**, 76 % of the
  cap. Whatever class runs a move holds that.
- **No split that puts a call on the move path meets the gas target.** A library call costs **+138,440 L2 gas per
  move** with release code (+5.4 % on the simple move a) and +213,740 with the test profile (+4.2 %). The bare
  syscall is 99,230 of it (test profile), above the 3 % of the simple move on its own in release.
- **Recommendation: option (e), "the move stays, the rest moves out".** `Daily` and `Tutorial` keep `build` and the
  views; everything that does not run on an ordinary move (spawn, claim, sponsor, discard, surrender, the quests
  and achievements report at game over, the quest definitions, and P8 later) goes into **one declared class,
  `Lobby`**, run through `library_call_syscall`. Storage, caller and events stay `Daily`'s and `Tutorial`'s.
  - Sizes, measured with P7: **Daily 72,408 CASM (88.4 %)**, **Tutorial 66,672 (81.4 %)**, **Lobby 58,747
    (71.7 %)**; P8 (estimate 10,000 felts at most) goes into `Lobby`: about 84 %.
  - Gas, measured: **simple moves a0, a, b, c, d unchanged** (+360 L2 gas in release, 0.0 %); a game over that is
    not an ordinary move pays one library call: closing moves g, h, i, k **+118,650** in release
    (k, the full quests report, 1,241,819 to 1,360,469, +9.6 %).
  - Public interface: the same four contracts and addresses, **every function, view and event of the ABIs
    unchanged** (measured by ABI diff); only the constructors of `Daily` and `Tutorial` gain one `ClassHash`
    argument. The player still approves `Daily` and calls `Daily.spawn`.
  - Goldens identical (all 21 golden tests pass on the prototype). The structure-state code is not touched: no
    correctness audit. A **security audit** is due: the token-paying and owner-only paths now run through a library
    call.
- **Weak point**: `Daily` keeps 1,320 felts below the 90 % line. P8 does not touch the move path, but any growth of
  the move code must be paid elsewhere. The fallback, measured: put the move behind a library call too (option a,
  +138,690 per move) or the forest scoring (8,413 felts) behind one (option c2, needs a correctness audit).

## How it was measured

All figures were measured on the VPS on 2026-10-07 with the pinned toolchain (scarb 2.20.1, snforge 0.64.0),
`RAYON_NUM_THREADS=1`, under `prlimit --as=8589934592 -- /usr/bin/time -v`. Peak RSS: 1.2 to 1.5 GB for a release
build, 4.5 to 5.1 GB for a gas run (`--max-threads 2`).

- **Bases.** main `0a1d7a6` and #242 head `3f91639` (P7), each exported with `git archive` to a scratch folder
  outside the worktree. Nothing of the prototypes is committed.
- **Class sizes.** `scarb --release build` with `casm = true` (what `scripts/deploy.sh` declares); Sierra =
  length of `sierra_program`, CASM = length of `bytecode` of the compiled class, as `scripts/class-sizes.sh`
  (main, #243) reads them. #243 only added `casm = true` to `Scarb.toml` after `0a1d7a6`; the contract
  sources measured are those of main today.
- **Where the bytes go.** The compiled class carries `bytecode_segment_lengths`, one segment per Sierra function in
  the order of `sierra_program_debug_info.user_func_names` (their counts and sums match the bytecode exactly, for
  every class measured). This gives the CASM size of every function that was not inlined; inlined code counts in
  its caller (so `PlayableComponent::build` holds much of the engine it inlines).
- **Gas.** The gas tests of `contracts/tests/gas.cairo` (`snforge test test_gas_`), which isolate the L2 gas of
  the last call of each scenario. Both profiles: the **test profile** (`snforge test`, the dev profile with
  `inlining-strategy = "avoid"`, the one the committed ceilings use) and **release** (`snforge test --release`,
  the code that is declared). A prototype that exceeds a committed ceiling fails that test after printing its
  figure; the figure is what is reported.
- **Prototypes.** Option (a) and option (e) were built for real (new class, constructor argument, library
  dispatchers, test setups declaring the class); options (b), (c) and the P8 size are derived from the
  per-function sizes, and say so.

## 1. What each class holds today

### Sizes

| Class | Sierra | CASM | Of the cap | Margin to 90 % |
|---|---:|---:|---:|---:|
| `Daily` (main) | 36,028 | 80,418 | 98.2 % | -6,690 |
| `Tutorial` (main) | 33,975 | 75,296 | 91.9 % | -1,568 |
| `Account` (main) | 1,307 | 2,879 | 3.5 % | 70,849 |
| `Token` (main, test and devnet only) | 1,611 | 4,374 | 5.3 % | 69,354 |
| `Daily` (#242, P7) | 44,814 | 91,570 | 111.8 % | -17,842 |
| `Tutorial` (#242, P7) | 34,835 | 76,859 | 93.8 % | -3,131 |

The first four figures are those of the brief, reproduced.

### Contents

| Class | Components | Entry points | Modules it compiles in |
|---|---|---|---|
| `Daily` | Hostable (spawn, claim, sponsor), Ownable (embedded ABI: owner, pending_owner, transfer_ownership, accept_ownership, upgrade), Payable (pay, refund), Playable (build, discard, surrender); with P7 quiver `QuestComponent` and `AchievementComponent` (internal layer) | `IDaily` (spawn, claim, sponsor, discard, surrender, build), `IGameView` (4 views), `ITournamentView` (3 views), with P7 `IDailyQuests` (4 owner-only) | the whole engine: `structure::{placement, state, assessment, forest, oriented, tables, record}`, `models::{game, builder, tile, tournament}`, `helpers::random_deck`, `types::deck`, `store`, `views`, `leaderboard`, with P7 `quests` |
| `Tutorial` | Hostable (spawn), Ownable, Tutoriable (build, discard, surrender); with P7 `AchievementComponent` | `ITutorial` (spawn, discard, surrender, build), `IGameView` | the same engine, its own copy |
| `Account` (historical: deleted in D-25 E, with `models::player`) | Ownable | register, player views | `models::player` |
| `Token` | ERC20 mock | ERC20 | `mocks` |

### Where the bytes go (CASM felts per module, release)

Measured from the segment lengths; each row is the sum of the functions of that module that were not inlined.

| Module | `Daily` main | `Tutorial` main | `Daily` P7 |
|---|---:|---:|---:|
| `structure::placement` | 13,285 | 13,285 | 13,285 |
| `components::playable` (Daily) / `tutoriable` (Tutorial): the move entry points, with the engine they inline | 12,810 | 14,516 | 12,957 |
| `structure::forest` (P4) | 8,312 | 8,312 | 8,413 |
| `store` | 7,279 | 7,125 | 7,415 |
| `structure::assessment` | 5,992 | 5,992 | 6,304 |
| `structure::state` | 5,209 | 5,209 | 5,209 |
| `structure::oriented` | 4,200 | 4,200 | 4,200 |
| `systems::<contract>` (ABI wrappers, constructor) | 3,881 | 2,452 | 5,458 |
| `models::game` | 3,409 | 3,409 | 3,456 |
| `components::hostable` | 2,560 | 2,165 | 2,563 |
| `views` | 2,296 | 1,928 | 2,306 |
| `core` (library code) | 1,838 | 1,788 | 2,816 |
| `helpers::random_deck` | 1,469 | 1,469 | 1,469 |
| `leaderboard` | 1,410 | - | 1,410 |
| `components::ownable` | 1,137 | 1,137 | 1,287 |
| `models::tournament` | 1,131 | - | 1,131 |
| `types::deck` | 890 | - | 890 |
| `structure::tables` | 737 | 737 | 737 |
| quiver (`quiver_quest`, `quiver_achievement`) | - | - | 6,491 |
| `quests` (P7 tally) | - | - | 1,071 |
| the rest (plan, math, payable, multiplier, record, spot, role, events, slots) | 2,573 | 1,572 | 2,702 |
| **Total** | **80,418** | **75,296** | **91,570** |

The biggest single functions in `Daily` (main): `PlayableComponent::build` 8,344, `PlayableComponent::discard`
3,972, three specialisations of `placement::place` (2,103, 1,455, 1,328), `GameImpl::assess` 1,794,
`assessment::recover` 1,724, `forest::assess_forest` 1,715, `HostableComponent::spawn` 1,590.

What this says:

- The engine is shared code, but each class has its own copy. Tables are cheap (737); placement, forests and the
  structure state are not.
- Discard is the second-biggest function: it inlines the draw and the game over.
- P7 adds 11,152 felts to `Daily`. 10,117 of them are outside the move: quiver (6,491), the report wrappers
  (+1,577 in `systems::daily`), the tally (1,071) and library code (+978). About 1,000 are in the engine
  (the game counters).

Variants built to locate the bytes, with their measured sizes (main unless noted):

| Variant | `Daily` | `Tutorial` | New class |
|---|---:|---:|---:|
| Engine class with `PlayableComponent` and `TutoriableComponent` side by side (two copies of the move) | 41,400 | 34,213 | Engine 80,039 (97.7 %) |
| Engine class with ONE move body (a `tutorial` flag) plus spawn, discard, surrender | 15,095 | 9,032 | Engine 76,335 (93.2 %) |
| Same, spawn stays in the callers | 41,400 | 34,213 | Engine 68,388 (83.5 %) |
| Same, only `build` in the engine | 47,296 | 41,026 | Engine 62,244 (76.0 %) |

The last row is the size of the move: about 62,000 felts, whichever class holds it.

## 2. Split options

The per-call cost of a library call, measured (test profile, on scenario a, as deltas of extra calls added to
`Daily.build` in the option (a) prototype):

| Part | L2 gas |
|---|---:|
| `library_call_syscall` to an empty entry point | 99,230 |
| reading the class hash from storage (`ClassHash` field of the caller) | 39,490 |
| the 6 move arguments (`game_id`, orientation, x, y, role, spot), serialised and deserialised | 48,470 |
| the rest of the real `build` call (entry wrapper of the engine) | 26,550 |
| **one library call carrying a move** | **213,740** |
| same in release (measured on a, a0, b, c, d) | 138,440 to 139,020 |

Packing the six arguments into one `u128` was measured too: worse, +255,040 instead of +213,740 (the unpacking
costs more than the decoding it saves). A class hash written as a constant would save the 39,490 read, but the
test build and the release build do not have the same class hash, so the tests would need a two-pass build;
even then the simple move would stay above +3 %.

The target of the brief is "a simple move costs at most +3 %": 3 % of a is 152,470 L2 gas in the test profile and
77,606 in release. **One library call on the move path is above it in both profiles.**

### (a) The game engine as one shared class, called by `Daily` and `Tutorial`

`Engine` is declared, never deployed. `Daily.build` and `Tutorial.build` make one library call to it; the
storage, the caller (`get_caller_address` is the player) and the events stay the caller's. Spawn, discard and
surrender stay in the callers (keeping them in the engine pushes it to 93.2 %).

Sizes, measured on #242 (P7): **Engine 62,925 (76.8 %), Daily 58,046 (70.9 %), Tutorial 42,225 (51.5 %)**. P8
would go into `Daily` (about 83 % with the 10,000 felts estimate).

Library calls per action: one per `build` (every move), none for the rest.

Gas, measured, before -> after (L2 gas):

| Scenario | Test profile, #242 | | Release, #242 | |
|---|---:|---:|---:|---:|
| a0 open simple move | 5,626,675 -> 5,847,775 | +3.9 % | 2,784,640 -> 2,923,330 | +5.0 % |
| a simple move | 5,112,995 -> 5,334,095 | +4.3 % | 2,601,100 -> 2,739,790 | +5.3 % |
| b move with a character | 6,087,384 -> 6,308,484 | +3.6 % | 2,988,859 -> 3,127,749 | +4.6 % |
| c close a large city | 6,160,411 -> 6,381,511 | +3.6 % | 3,088,163 -> 3,227,043 | +4.5 % |
| d worst case | 7,049,784 -> 7,270,884 | +3.1 % | 3,411,499 -> 3,550,769 | +4.1 % |
| e close a forest | 9,358,159 -> 9,579,259 | +2.4 % | 4,634,904 -> 4,773,784 | +3.0 % |
| f worst forest scan | 19,097,619 -> 19,318,719 | +1.2 % | 9,045,184 -> 9,184,254 | +1.5 % |
| g, h, i, k closing moves (surrender) | unchanged | 0 | unchanged | 0 |

On main the same split gives the same constant: +213,740 (test) and +138,440 to +139,020 (release) on every
build. A game that ends on a `build` pays the same one call as any build.

- **Public interface.** Addresses, functions, views and events unchanged; constructors gain `engine_class`
  (ABI diff, main). The approval and `spawn` are unchanged.
- **Access control.** The engine has no owner path; its entry points are reachable only through a deployed instance
  of `Engine`, which would only touch its own storage. `engine_class` is written once in the constructor.
- **Goldens.** The move code moves class and the Daily and Tutorial bodies become one (a `tutorial` flag: no reseed
  on build, parameters from the deck, no tournament). That is a rewrite of the move entry, so the goldens must
  prove it, and it calls for the **correctness audit**.
- **Deploy.** Declare `Engine`, pass its class hash to both constructors.
- **Verdict.** Best sizes, but every move pays +4 to +5 %: against the gas target.

### (b) `Daily` split into a game contract and a tournament, prize and quests contract

A second deployed contract `Tournament` holds the prize pool, the leaderboard, claim, sponsor, the quests and P8.
The game contract calls it at spawn (entry price) and at game over (submit, quests); claim goes to it directly.

Sizes, derived from the P7 per-function table (not built): the game contract keeps the move, discard (4,013),
surrender (517), the views and the wrappers. That is the `Daily` of option (e) plus discard and surrender:
**about 77,000 felts, 94 %**. `Tutorial` is untouched at 93.8 %. **It fails the size target for both game
contracts.** To pass, the move would still need option (a) or (e) underneath.

Gas: a `call_contract_syscall` at every game over and every spawn, with an authorisation check on the callee.
Simple moves are unchanged (derived: no call on that path).

- **Public interface.** One more address. `ITournamentView` and `claim`/`sponsor` move to it. The prize tokens and
  the approval move to the contract that holds the pool, so the player's approval target changes. `Claimed`,
  `Sponsored` and the quest events come from a second address. CLIENT and the indexer both change.
- **Access control.** New: the tournament contract must only accept submissions from the game contract (a stored
  allowed caller). That is a **security audit**, plus the token audit (it holds the pool).
- **Deploy.** One more deploy and a wiring transaction.
- **Verdict.** Worse on every axis.

### (c) Other splits

- **(c1) Tables or `oriented` as a library class.** `tables` is 737 felts and `oriented` 4,200. They are called
  many times per move (every area of the tile and of its neighbours), and each call is at least 138,440 in release.
  Rejected on the measured per-call cost.
- **(c2) Forest scoring as a library class.** `structure::forest` is 8,413 felts in P7 `Daily`. It only runs past
  a rare gate: a closed forest that holds a Woodsman or a Herdsman. It reads the in-memory structure state of the
  move (`Structures`, not yet flushed to storage), which would have to be flushed first or serialised across the
  call. That changes the structure-state algorithm (**correctness audit**). Kept as the fallback to buy about
  8,000 felts of room in `Daily` if the move code grows.
- **(c3) Tutorial slimmed to its own small engine.** The Tutorial deck is fixed (10 tiles, scripted parameters).
  An engine without forests or characters would be smaller (about 67,000 felts derived, without the 8,312 of
  forests). But it is a second engine to keep identical to the first, its golden must still hold, and `Daily` is
  not helped. Not needed once (e) is done: `Tutorial` lands at 81.4 %.
- **(c4) Release inlining set to `avoid`.** Smaller code, but the test profile, which uses it, costs twice the
  release gas on a simple move (5,082,345 against 2,586,870 on main). Rejected.
- **(c5) The views through the lobby too** (measured on top of (e)): `Daily` 71,677 (-731), `Tutorial` 65,870
  (-802), `Lobby` 63,884. Each view would then pay a library call. Not worth it.

### (e) The move stays, the rest moves out (recommended)

`Daily` and `Tutorial` keep the code that runs on every move (`build`, with the engine) and the views. Everything
else runs in **`Lobby`**, one declared class shared by both, through `library_call_syscall`. The components use
flat storage (`#[substorage(v0)]`), so `Lobby`'s code reads and writes the same variables in the caller's storage
as the caller's own code would.

| Entry point | Where it runs | Library calls |
|---|---|---|
| `Daily.build`, `Tutorial.build` (not the last tile) | the caller | 0 |
| `Daily.build`, `Tutorial.build` that ends the game | the caller, then `Lobby.report(tally)` / `Lobby.tutorial_report()` | 1 |
| `spawn` (both), `claim`, `sponsor`, `discard`, `surrender` | `Lobby` | 1 |
| `define_quest`, `retire_quest`, `define_achievement`, `retire_achievement` | `Lobby` (owner check inside) | 1 |
| all views, `Ownable` | the caller | 0 |
| P8: paid entry, settlement at game over | `Lobby` (in `spawn` and in the game-over call already made) | 0 more |

Sizes, measured on #242 (P7):

| Class | Sierra | CASM | Of the cap | Margin to 90 % |
|---|---:|---:|---:|---:|
| `Daily` | 32,471 | 72,408 | 88.4 % | 1,320 |
| `Tutorial` | 30,617 | 66,672 | 81.4 % | 7,056 |
| `Lobby` (declared only) | 26,860 | 58,747 | 71.7 % | 14,981 |

Gas, measured, before (#242) -> after (L2 gas):

| Scenario | Test profile | | Release | |
|---|---:|---:|---:|---:|
| a0 open simple move | 5,626,675 -> 5,625,485 | -0.0 % | 2,784,640 -> 2,785,000 | +0.0 % |
| a simple move | 5,112,995 -> 5,111,805 | -0.0 % | 2,601,100 -> 2,601,460 | +0.0 % |
| b move with a character | 6,087,384 -> 6,086,194 | -0.0 % | 2,988,859 -> 2,989,219 | +0.0 % |
| c close a large city | 6,160,411 -> 6,159,221 | -0.0 % | 3,088,163 -> 3,088,523 | +0.0 % |
| d worst case | 7,049,784 -> 7,048,594 | -0.0 % | 3,411,499 -> 3,411,859 | +0.0 % |
| e close a forest | 9,358,159 -> 9,356,969 | -0.0 % | 4,634,904 -> 4,635,264 | +0.0 % |
| f worst forest scan | 19,097,619 -> 19,096,429 | -0.0 % | 9,045,184 -> 9,045,544 | +0.0 % |
| g closing move, places in the top 3 | 1,912,269 -> 2,059,999 | +7.7 % | 1,109,829 -> 1,228,479 | +10.7 % |
| h closing move, not placed | 1,509,313 -> 1,656,843 | +9.8 % | 781,423 -> 900,073 | +15.2 % |
| i closing move after the tournament | 1,330,734 -> 1,478,264 | +11.1 % | 661,214 -> 779,864 | +17.9 % |
| **k closing move with the full quests report** | 2,240,149 -> 2,388,879 | +6.6 % | 1,241,819 -> 1,360,469 | **+9.6 %** |
| j tournament view | 370,628 -> 370,028 | -0.2 % | 303,728 -> 303,728 | 0 |

What is measured and what is derived:

- **Measured.** Every row above.
- **Derived.** The closing moves g, h, i, k of the gas suite end the game by `surrender`, which runs in `Lobby`:
  one call carrying `game_id`. A game that ends on its last `build` makes one call to `Lobby.report(tally)` after
  the move, carrying one `u128`. Its cost is derived as the same order, about +118,650 in release, not measured:
  the suite has no isolated build-closing scenario. The PR adds one (below).
- `spawn`, `claim`, `sponsor` and `discard` each pay one call; not measured here. No spawn or claim gas target
  exists.

**Effect on the CLIENT track.**

| Thing | After (e) |
|---|---|
| Contracts deployed (`contracts/deployments/devnet.json`, `contracts`) | Unchanged: `Account`, `Daily`, `Tutorial`, `Token`, same roles; the client calls `Daily` and `Tutorial` as today |
| New entry | `Lobby` is declared, not deployed: it has a class hash and no address. Recorded as a new top-level key `"classes": { "Lobby": "0x.." }`, not under `contracts` (which means an address). `packages/chain/src/deployment.ts` and `packages/indexer/src/deployment.ts` read only the named addresses, so they ignore it |
| ABIs (`contracts/abis/*.json`) | `Daily.json` and `Tutorial.json`: only the `constructor` entry changes (gains `lobby_class: ClassHash`). Every function, view, struct, enum and event is identical: ABI diff of the release classes, #242 -> prototype, 75 and 47 entries before and after. No new ABI file: the client never calls `Lobby` (`scripts/abis.sh` keeps its list) |
| Public views | Unchanged, and still computed in `Daily` and `Tutorial` (no call, no gas change: j measured) |
| Events | Unchanged. They are emitted by `Lobby`'s code during a library call, so their `from_address` is still `Daily` or `Tutorial`; same keys, data and order (the e2e event tests pass on the prototype) |
| Approve and spawn | Unchanged. `entry_price().token` is approved for the **`Daily` address**, then `Daily.spawn`. `Lobby.spawn` runs as `Daily`: its `transferFrom(player, Daily, price)` is made by `Daily`, and the tokens land on `Daily`. `claim` pays out of `Daily`'s balance as today |
| Indexer | Reads events from the same two addresses, `Daily` and `Tutorial`; nothing to change |
| What a player pays | Ordinary moves: no change. A game over, a discard, a surrender, a spawn, a claim: one library call more (about 119,000 L2 gas in release where measured) |

- **Access control.** Owner-only quest definitions keep their check, now in `Lobby`'s code
  (`assert_only_owner` on the caller's `Ownable` storage). `get_caller_address()` in a library call is the player
  or the owner who called `Daily`, so the player checks of discard and surrender are unchanged. `lobby_class` is
  written once by the constructor and has no setter. `Lobby`'s own entry points are reachable only on a deployed
  instance of the class, which would touch only that instance's storage: the deploy script only declares it.
  Changing the lobby later goes through the existing owner `upgrade` of `Daily`, with a new class that sets the new
  hash. A setter would be new access control (audit).
- **Goldens.** Identical: `build`, the structure state and the draw are not touched. Discard and surrender are the
  same component code in another class. Measured: the 21 golden tests pass on the prototype (1 ignored by its
  attribute). The e2e suite also passes (120 of 127) except for harness work the PR must do: 4 constructor tests pass the
  old calldata, and 3 tests exceed their gas budgets by the one call.
- **Deploy.** `scripts/deploy.sh` declares `Lobby` before `Daily` and `Tutorial`, passes its class hash as the last
  constructor argument of both, and writes `classes.Lobby` into `devnet.json`. `scripts/class-sizes.sh` measures
  every class of the build, so it covers `Lobby` with no change. The smoke check is unchanged: it plays the Tutorial through the same entry points.
- **Audits (OPERATIONS).** No correctness audit: the structure-state algorithm is unchanged. A **security audit**
  is due: the paths that hold and pay tokens (spawn, claim, sponsor) and the owner-only paths now run through a
  library call, and that pattern is new in the repository. Points to check: caller and contract address under the
  library call, the immutability of `lobby_class`, that no `Lobby` entry point can be reached as `Daily` other than
  through `Daily`'s own wrappers, and that the flat storage variables match.
- **Room for P8.** P8 (`docs/programme/PLAN.md`: paid game, a moving mean shifted by profitability, the stake lost
  below a threshold) acts at spawn and at game over, both already in `Lobby`. The game-over call already carries
  the tally, whose low 32 bits are the score (`quests::encode`). An estimate, not a measure, of P8's code: the
  rolling mean in fixed point, a threshold check, a stored stake per game, one transfer and events. At most
  10,000 felts, judging by the 11,152 that P7 added with quiver. `Lobby` would then be at about 84 %. The move path
  and `Daily` do not grow with P8.

## 3. Recommendation

**Option (e).** It is the only option measured that meets all three targets at once:

| Target | (a) engine class | (b) two contracts | (e) lobby class |
|---|---|---|---|
| Every class <= 90 % with P7 and P8 | yes (76.8 / 70.9 / 51.5 %) | no (about 94 %, derived) | yes (88.4 / 81.4 / 71.7 %, Lobby about 84 % with P8) |
| Simple move at most +3 % | no (+4.3 % test, +5.3 % release on a) | yes (derived) | yes (+0.0 % measured) |
| Least change to the public interface | constructors only | new address, approval target, views and events move | constructors only |
| Audit | correctness (move rewritten) | security (new caller check, pool moves) | security (token and owner paths through a library call) |

Its cost: every game over, discard, surrender, spawn and claim pays one library call (+118,650 L2 gas in release,
measured on the closing moves; +9.6 % on the closing move with the full quests report). Its risk: `Daily` keeps
only 1,320 felts below 90 %. That is enough for P8, which goes into `Lobby`, but not for growth of the move code.
`scripts/class-sizes.sh` in CI flags a class above 90 % as
"tight" and fails above the cap. Its own header warns that the sequencer compiles CASM with its own compiler
version, which is one more reason not to spend the 1,320. The measured way out is (a) on top of (e), or (c2).

What reverses this choice: the PM rules that +3 % on a simple move may be exceeded (then (a) gives more room in
`Daily`); or the move code has to grow by more than 1,320 felts (then (a) or (c2)); or a security audit refuses
the library-call pattern for the token paths (then (b), with its interface changes).

## 4. Pull requests

Not stacked: each one branches from main and targets main (rule of the programme).

**PR S1. Lobby class (this split), on main, before #242 merges.**
- Goal. `Lobby` declared class with spawn, claim, sponsor, discard and surrender for both modes. `Daily` and
  `Tutorial` keep `build` and the views, and take `lobby_class` in their constructors. No P7 in it.
- Allowlist.
  - Code: `contracts/src/systems/{lobby,daily,tutorial}.cairo` (lobby new), `contracts/src/lib.cairo`.
  - Test setups and harness: `contracts/src/tests/setup.cairo`, `contracts/tests/setup.cairo`, and the
    constructor and budget lines of `contracts/src/tests/e2e/{access,views}.cairo`.
  - Gas tests: `contracts/tests/gas.cairo`, with new ceilings for g, h, i, the cause stated (one library call),
    and a new scenario l, "game over on the last `build`", isolated.
  - Deploy and generated files: `scripts/deploy.sh`, `contracts/deployments/{README.md,devnet.json}`
    (regenerated, `classes.Lobby`), `contracts/abis/{Daily,Tutorial}.json` (regenerated: constructors only).
  - Docs: `docs/measures/baseline.md` (sizes and gas), `docs/architecture/native-storage.md` (a "Classes"
    section), `docs/architecture/public-interface.md` ("Changes since publication": constructors).
- Acceptance.
  - Every class at most 90 % in release.
  - Goldens identical.
  - a0, a, b, c, d, e, f within +0.1 % of main in both profiles.
  - ABI diff: constructors only.
  - `scripts/deploy.sh devnet` passes its smoke check on a fresh devnet.
  - The e2e and access tests pass, plus a test that `Lobby`'s owner-only entry points revert for a non-owner
    through `Daily`.
- Audit: security (token and owner paths through a library call). Review as usual.

**#242 (P7) after S1.** It merges main and moves its additions to where (e) puts them:
- the quiver components, the `report` and the quest definitions go into `Lobby`;
- `Daily.build` and `Tutorial.build` call `Lobby.report(tally)` / `Lobby.tutorial_report()` only at game over.

Acceptance as #242 plus the sizes of section 2 (e) (Daily at most 72,408, measured on the prototype) and k within
+0.2 % of the prototype's 2,388,879 (test profile). No new audit beyond #242's, unless S1's audit asks for one.

**P8.** Its code goes into `Lobby` (spawn and the game-over call). Its design names `Lobby`'s margin as its budget,
and `Daily`'s 1,320 felts as untouchable.

If #242 must merge before S1, the same split is done inside #242 instead (the prototype of section 2 (e) is that
diff), with the same acceptance and the security audit.

## As built (S1)

S1 is on main as the PR "refactor: S1 Lobby library class" (ruling P-26), on main `627a7b3` (no P7). Measured on
the VPS, scarb 2.20.1 / snforge 0.64.0, `RAYON_NUM_THREADS=1`, under `prlimit --as=8589934592`, snforge
`--max-threads 2` (peak RSS 1.1 to 1.2 GB for the release build, 4.5 GB for a gas run).

**Sizes** (`scripts/class-sizes.sh`, release):

| Class | Sierra main | CASM main | Sierra S1 | CASM S1 | Of the cap | Margin to 90 % |
|---|---:|---:|---:|---:|---:|---:|
| `Daily` | 36,028 | 80,418 | 31,129 | 69,062 | 84.3 % | 4,666 |
| `Tutorial` | 33,975 | 75,296 | 30,361 | 66,059 | 80.6 % | 7,669 |
| `Lobby` (declared only) | - | - | 21,226 | 47,299 | 57.7 % | 26,429 |
| `Account` | 1,307 | 2,879 | 1,307 | 2,879 | 3.5 % | 70,849 |
| `Token` | 1,611 | 4,374 | 1,611 | 4,374 | 5.3 % | 69,354 |

**Gas** (`contracts/tests/gas.cairo`, L2 gas of the isolated call, main `627a7b3` -> S1):

| Scenario | Test profile | | Release | |
|---|---:|---:|---:|---:|
| a0 open simple move | 5,596,035 -> 5,596,035 | 0 | 2,770,440 -> 2,770,440 | 0 |
| a simple move | 5,082,345 -> 5,082,345 | 0 | 2,586,870 -> 2,586,870 | 0 |
| b move with a character | 6,056,534 -> 6,056,534 | 0 | 2,974,629 -> 2,974,629 | 0 |
| c close a large city | 6,098,165 -> 6,098,165 | 0 | 3,068,670 -> 3,068,670 | 0 |
| d worst case | 6,987,338 -> 6,987,338 | 0 | 3,390,103 -> 3,390,103 | 0 |
| e close a forest | 9,308,936 -> 9,308,936 | 0 | 4,616,931 -> 4,616,931 | 0 |
| f worst forest scan | 19,048,196 -> 19,048,196 | 0 | 9,026,991 -> 9,026,991 | 0 |
| g closing move (`surrender`), places | 1,234,989 -> 1,381,719 | +11.9 % | 864,999 -> 983,649 | +13.7 % |
| h closing move (`surrender`), not placed | 897,489 -> 1,044,219 | +16.3 % | 562,729 -> 681,379 | +21.1 % |
| i closing move (`surrender`) after the tournament | 719,000 -> 865,730 | +20.4 % | 442,610 -> 561,260 | +26.8 % |
| j tournament view | 370,228 -> 370,228 | 0 | 303,728 -> 303,728 | 0 |
| l game over on the last `build` (new) | 5,277,705 -> 5,277,705 | 0 | 2,872,365 -> 2,872,365 | 0 |

The library call costs **+146,730** (test profile) and **+118,650** (release) on g, h and i, the per-call cost
measured on the prototype in section 2 (e) (+118,650 in release). The percentages are higher than the prototype's
(+10.7 to +17.9 % in release) because main's closing moves, without the P7 report, are cheaper; the absolute cost
is the same. Scenario l is the game over of a `build`: on S1 it makes no library call (the game over of a move is
part of the move), so it is unchanged to the unit; it is the reference for #242, where `Daily.build` calls `Lobby.report` at
game over.

**Differences from section 4.**

- The game over of a `build` stays in `Daily` (S1 has no report to move; #242 adds the call).
- `Lobby`'s constructor reverts (`Lobby: declared only`): no instance of the class can be deployed.
- The constructors of `Daily` and `Tutorial` revert on a zero `lobby_class`.
- `Daily` and `Tutorial` keep the (empty) Hostable component declared, so that their ABI differs only by the
  constructor; without it the empty `HostableEvent` variant leaves the ABI (6 CASM felts).
- S1 has no owner-only entry point in `Lobby` (the quest definitions come with #242), so the "owner-only entry
  points revert for a non-owner through `Daily`" test of section 4 belongs to #242.
- `contracts/deployments/devnet.json` is not regenerated in this PR: `scripts/deploy.sh` deploys only sources equal
  to main (`deployed_at`), so the file is regenerated after the merge, as after #234 (#237).
- `docs/architecture/public-interface.md` ("Changes since publication") is outside the allowlist of the task.

Rules and tests of the split: `native-storage.md`, "Classes (S1, P-26)".


## Cap of `Daily` after U-1 (P-44)

The PM set `Daily`'s cap at 72,607 CASM felts (the prototype's figure, E3). U-1 (D-17, P-42, `upgrades.md`) puts
`Daily` at **72,947 CASM felts (89.0 % of the Starknet cap)**: OpenZeppelin's `upgrade` (+15 net of the old one) and
`set_lobby_class` in `Daily` (+325). Measured with `scripts/class-sizes.sh` (scarb 2.20.1). Every class stays under
90 %; the script pins no per-class figure.

**P-44 (PM, 2026-10-10): option (a), the cap of `Daily` becomes 72,947.** The levers measured in U-1 (`upgrades.md`,
"The Lobby path") are not applied:

- (c), no setter and a one-shot migration class, would make every `Lobby` change an upgrade-and-back of the live
  `Daily`: the riskiest path.
- (b), the setter's body in `Lobby`, would save only 136 felts (72,811).

Headroom for future move code comes from moving logic into the `Lobby` library (74.8 % used) or from a later upgrade.

What reverses it: a planned `Daily` feature that needs those 340 felts; (c) is then reconsidered.

Since D-23 the contract is named `Challenge` (named `Daily` before D-23); the P-44 cap applies to it. The
figures of this note keep the name `Daily` they were measured under.

## After D-18 (characters leave the game, D-18b)

D-18b removes the characters from the build path (placement, idle check, recovery, the `Characters` word, the
`characters` view, `Role`). Measured with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-13), main at
07aab8a, then the D-18b branch:

| Class | Sierra before | CASM before | CASM after | Change | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|
| `Daily` | 32,712 | 72,947 | 53,418 | -19,529 | 65.2 % |
| `Tutorial` | 30,800 | 67,044 | 47,823 | -19,221 | 58.4 % |
| `Lobby` | 27,946 | 61,301 | 59,957 | -1,344 | 73.2 % |

`Daily` stays under the P-44 cap (72,947 CASM felts) with **19,529 felts of headroom (26.8 % of the cap)**. The
other classes (`Economy`, `Vault`, the mocks) are unchanged. `Lobby`'s class changes too (it runs `spawn`,
`discard` and `surrender` over the same `Game`, `Builder` and `Store`), so its class hash changes: see the PR of
D-18b for `lobby_class` on Sepolia.

## After D-19 (tile owners and majority scoring, D-19b)

D-19b adds the walker shared with the forest scan (`structure/walk.cairo`), the tally and the winner
(`structure/owners.cairo`), the single-player skip and the owner's seat in the tile's slot (`Tile.owner`). Measured
with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-13), the branch's first commit (b7e2bb57, main 7d04872 plus
the brief), then the D-19b branch (b5a15f76):

| Class | Sierra before | CASM before | Sierra after | CASM after | Change | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Daily` | 23,625 | 53,418 | 26,072 | 59,289 | +5,871 | 72.4 % |
| `Tutorial` | 21,581 | 47,823 | 23,961 | 53,694 | +5,871 | 65.5 % |
| `Lobby` | 27,637 | 59,957 | 27,677 | 60,360 | +403 | 73.7 % |

`Daily` stays under the P-44 cap (72,947 CASM felts) with **13,658 felts of headroom (18.7 % of the cap)**, against
19,529 after D-18. **`Lobby`'s class changes**: it writes tiles (the starter at `spawn`, the draws) through the same
`Store`, whose tile packing now carries the seat. Its class hash goes from
`0x0005889493894707cc6c406c0840ad1f8884ea0283c41de8b167145c63d745e3` (main) to
`0x075abca83cf2ccb5b1afce18899d954fa06b1c4c9affa5acd9ba901eed0bdfa2` (`sncast utils class-hash` on the release class),
so D-19's Sepolia upgrade needs a `set_lobby_class` on `Daily` and `Tutorial`. The other classes are unchanged.

The D-24 projection below (from `leaderboard.md`) starts `Daily` at "about 58,300 with D-19b", the figure of D-19b's
first version (a separate owner map, 58,320); the seat in the tile's slot measures 59,289, about 1,000 more, which
moves that projection to about 62,000 to 65,000, still under the cap.

## After D-20 (tournaments leave the code, D-20b)

D-20b removes the prize path (`claim`, `sponsor`, the reclaim, `Tournament`, the `tournament` view), the on-chain
ranking (`leaderboard.cairo`) and the report of task 9 (`leaderboard.md`, "As built: D-20"). Measured with
`scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-13, under `prlimit --as=12884901888`), main 6552ae21 plus the
brief (the D-20b branch's first commit), then the D-20b branch:

| Class | Sierra before | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Daily` | 26,072 | 59,289 | 25,048 | 56,374 | -2,915 | 68.8 % |
| `Lobby` | 27,677 | 60,360 | 25,295 | 54,368 | -5,992 | 66.4 % |
| `Tutorial` | 23,961 | 53,694 | 24,007 | 53,742 | +48 | 65.6 % |
| `Account` | 1,617 | 3,844 | 1,500 | 3,577 | -267 | 4.4 % |

`Daily` stays under the P-44 cap (72,947 CASM felts) with **16,573 felts of headroom (22.7 % of the cap)**, against
13,658 after D-19. `Daily` loses its two prize wrappers, the `tournament` view and the ranking's `submit` from the
closing `build`; `Lobby` loses `claim`, `sponsor`, the reclaim and the ranking from `discard` and `surrender`.
`Tutorial` grows by 48 CASM felts although it loses two events it never emitted: not analysed (it shares
`Store`, `events.cairo` and the day id module with the others; an estimate would be a guess). `Account` loses the two
events and `u256`. The test mock `ReentrantToken` loses its prize actions (CASM 2,872 to 2,314). The other
classes are unchanged. **`Lobby`'s class changes**; no D-20 upgrade runs on Sepolia: the fresh
deployment of P-53 starts with these classes (`upgrades.md`, "D-20 on Sepolia").

## Planned: D-21 to D-24 (projection; measured in "After D-21 and D-24" below)

- **The tutorial claim's host (D-21, P-49 (2)).** Superseded by D-24 (P-51 (3)): the claim lives in the quest
  system, Setup, not in `Daily` or `Account`. For the record, `Daily` would have been the cheaper host (one wrapper of
  the order of `set_lobby_class`'s +325, with the progress code already in `Lobby`), against `Account` (2,879 felts),
  which would have needed quiver's achievement layer (part of the 6,491 felts quiver measured in `Daily`, P7).
- **Challenge after `Lobby`'s cold paths come back (D-24).** About 61,000 to 64,000 CASM felts against the P-44 cap of
  72,947, from the figures of this note; the projection and its two derivations are in `leaderboard.md`, "D-24:
  Lobby's cold paths and a quest system (planned)", "Challenge's CASM after the move back". The implementation
  measures with `scripts/class-sizes.sh`.
- **`Lobby`** (59,957 felts after D-18) ends with D-24; `Tutorial` (47,823 after D-18) leaves the repository with
  D-21.

## After D-21 and D-24 (step D: the tutorial leaves, the cold paths return, Setup)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-13, under `prlimit --as=12884901888`): before on
main 36b8d9de plus the brief (38f1c959), after on the step D branch (61d8f18c and the docs after it; the contracts are
those of c3ce333a).

| Class | Sierra before | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Daily` (Challenge) | 25,048 | 56,374 | 27,419 | 60,560 | +4,186 | 73.9 % |
| `Setup` | | | 6,856 | 13,449 | new | 16.4 % |
| `Collection` | 5,859 | 14,622 | 5,809 | 14,485 | -137 | 17.7 % |
| `Lobby` | 25,295 | 54,368 | | | deleted | |
| `Tutorial` | 24,007 | 53,742 | | | deleted | |

**`Daily` stays under the P-44 cap (72,947 CASM felts) with 12,387 felts of headroom (17.0 % of the cap)**, against
16,573 after D-20; the fallback of P-51 (1) (a library under another name for `spawn` and the purchase) is not needed.
The projection of `leaderboard.md` ("about 61,000 to 64,000") held: 60,560. `Daily` gains `spawn` with the purchase and
the mint, `discard`, `surrender`, the game-over finish (the external call to `Setup` and `Economy.record`) and
`set_setup`, and loses the library-call wrappers, `set_lobby_class`, the four definition wrappers and the quiver
event declarations. `Setup` is under the 12,000 to 16,000 estimated. `Collection` loses its `tutorial` view. The other
classes are unchanged to the felt.

**Fix loop 1 (review #346):** the zero-`setup` guard in `finish` adds 16 CASM felts: `Daily` 60,576 (Sierra 27,430),
**12,371 under the P-44 cap (17.0 %)**. `Setup` is unchanged (13,449).

## After D-25 E (Account leaves, Setup holds the wiring; step E)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-13, under `prlimit --as=12884901888`): before on an
export of main aff59e06 (step D merged), after on the step E branch (the contracts of the fix after review, which keep
the `PlayerCreated` variant declared: 33 felts more than without it).

| Class | Sierra before | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Daily` (Challenge) | 27,430 | 60,576 | 27,078 | 59,642 | -934 | 72.8 % |
| `Setup` | 6,856 | 13,449 | 7,290 | 14,499 | +1,050 | 17.7 % |
| `Account` | 1,500 | 3,577 | | | deleted | |

**`Daily` is 13,305 CASM felts under the P-44 cap (72,947; 18.2 % of the cap)**, against 12,371 after step D. It loses
the registration check, the `Account` dispatcher and its two views, `Store.initialize` and `Store.player`, the
`account_address` constructor argument, and gains the `Setup.wiring()` call. `Setup`
gains the two setters, their events and the view. The other classes are unchanged to the felt (`Collection` 14,485,
`Economy` 26,567).

**Fix loop 1 (review and audits of #350):** `Daily` 59,702 CASM felts (Sierra 27,116), **13,245 under the P-44 cap
(18.2 %)**, -874 against main. Against the first E head (59,642) it adds 60: the referrer check against `Economy` and
`Daily` itself, and the game over checking only the economy. `Setup` is unchanged (14,499). The test-only mock
`MockAccount` is 466 CASM felts and is never declared by `deploy.sh`.

## After G1 (the spawn's deck walk)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-14, under `prlimit --as=12884901888`, peak RSS about
3.56 GB): before on an export of main f94c34f, after on the G1 branch.

| Class | Sierra before | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Challenge` | 27,112 | 59,664 | 27,474 | 60,997 | +1,333 | 74.5 % |

**`Challenge` is 11,950 CASM felts under the P-44 cap (72,947; 16.4 % of the cap)**, against 13,283 before. The walk
of `DeckTrait::tiles` is longer code than the one it replaces (the selection sampling, the two lanes of a hash, the
count of the free tiles, all inlined by the release profile), for about 32M L2 gas less a spawn. The other classes are
unchanged to the felt (`Economy` 26,567, `Collection` 14,485, `Setup` 14,499, `PavedToken` 8,055). The frozen class of
the test (`ChallengeBeforeG1`, `src/tests/legacy_g1.cairo`) is test-only and never declared by `deploy.sh`.

## After G4 (the pause guardian on `Challenge.spawn`)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-14, under `prlimit --as=12884901888`, peak RSS
3,547,044 kB): before is "After G1" above (main 78ab2ab0, the same classes), after on the G4 branch.

| Class | Sierra before | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Challenge` | 27,474 | 60,997 | 28,082 | 62,323 | +1,326 | 76.1 % |

**`Challenge` is 10,624 CASM felts under the P-44 cap (72,947; 14.6 % of the cap)**, against 11,950 after G1. It
gains the guardian's three entry points and two views, their three events, two storage variables, and one check at the
start of the spawn. The other classes are unchanged to the felt (`Economy` 26,567, `Collection` 14,485, `Setup` 14,499,
`PavedToken` 8,055).

## After G5 (the draw's table of bits)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, VPS, 2026-10-14, under `prlimit --as=12884901888`, peak RSS
3,573,504 kB): before is "After G4" above (main deb2845b has the same contracts as G4's b33bdb5d), after on the G5
branch.

| Class | Sierra before | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|---:|
| `Challenge` | 28,082 | 62,323 | 28,076 | 62,045 | -278 | 75.7 % |

**`Challenge` is 10,902 CASM felts under the P-44 cap (72,947; 14.9 % of the cap)**, against 10,624 after G4. The
constant table of the 128 bits takes the place of the 128-bit power's code, and the popcount loses four shifts and
adds: the class is smaller. The other classes are unchanged to the felt (`Economy` 26,567, `Collection` 14,485,
`Setup` 14,499, `PavedToken` 8,055). No ABI changes: `scripts/abis.sh` rewrites `contracts/abis/` identically.

## After V1b (vPAVED, the margin as PAVED, the split; P-56)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, VPS, 2026-10-14, under
`prlimit --as=12884901888`, peak RSS 3,773,244 kB) on the V1b branch.

Before:
- `Economy` is "After G5" above.
- The former `Vault` was not rebuilt on main for this table. Its 6,700 CASM felts are #262's measure
  (`glitchbomb-gap.md:31`), and its contracts did not change between #262 and main.

| Class | CASM before | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap after |
|---|---:|---:|---:|---:|---:|
| `Vault` (vPAVED) | 6,700 | 9,200 | 23,618 | +16,918 | 28.8 % |
| `Economy` | 26,567 | 10,190 | 27,702 | +1,135 | 33.8 % |

The addendum's estimate for vPAVED was 25,000 to 40,000 felts. Its contents:
- ERC20 and ERC4626, with the twelve views;
- Votes, Nonces and SNIP-12;
- the two-step owner and Upgradeable;
- the fee hooks and the limit.

`Economy` grows by the split (`referral_bps`, its packing and checks, `split_bps`), the full-fill check, the split by
input, and one field of `Purchased`. Every other class is unchanged to the felt (`Challenge` 62,045, `Collection`
14,485, `Setup` 14,499, `PavedToken` 8,055).

## After G7a (the first gas cuts: C1, C2, C3, C5; P-59)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, VPS, 2026-10-14, under
`prlimit --as=12884901888`, peak RSS 3,782,500 kB at most). Main is an export of 82193903 (`git archive`), measured
the same way. Each cut's share is the final code less the same code with that cut alone put back as on main.

| Class | Sierra main | CASM main | Sierra G7a | CASM G7a | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Challenge` | 28,435 | 62,706 | 29,426 | 64,089 | +1,383 | 78.2 % |

**`Challenge` is 8,858 CASM felts under the P-44 cap (72,947; 12.1 % of the cap)**, against 10,241 on main.

| Cut | CASM |
|---|---:|
| C1, the closure flag of `place_move` | +657 |
| C2, the starter from constants (the spawn no longer reaches `place_alone`) | -576 |
| C3, the seeded walk | +746 |
| C5, the edge words (a nested match of 76 words) | +485 |

The four add up to +1,312 of the +1,383. Two variants were measured and dropped:
- C5 as a flat table of one `u32` per plan saved 390 felts but cost 46,415 L2 gas per build;
- C3 with the side tiles kept in the walker cost about 930 felts more (`baseline.md`, "After G7a").

## After #639 (the matchmaker)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, VPS, 2026-10-21, under
`prlimit --as=12884901888`, peak RSS 4,338,504 kB). The merge base `b6b4ee1a` is an export (`git archive`), measured the
same way.

| Class | Sierra base | CASM base | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Matchmaker` | | | 9,616 | 24,473 | new | 29.9 % |
| `Setup` | 18,024 | 39,861 | 18,563 | 41,179 | +1,318 | 50.3 % |

`Matchmaker` is a class of its own (`docs/architecture/matchmaker.md`, open point 5): the pool, the shields and the VRF
draw add nothing to #643's attack system, which calls it. `Setup` grows by `ISetupSpend` (`spend_cobbles` and its
allowlist). Every other class is unchanged to the felt (`Challenge` 64,826, `Story` 58,650).

## After MATCHMAKER-CROWNS (#639, the crowns of Clash of Clans and the split into components)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, release, VPS, 2026-10-22, under
`prlimit --as=12884901888`, peak RSS 4,671,000 kB). The base is main `ef41bbdb`'s figure above (24,473).

| Class | Sierra base | CASM base | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Matchmaker` | 9,616 | 24,473 | 10,076 | 24,614 | +141 | 30.0 % |

The three new components (`CrownableComponent`, `BucketableComponent`, `ShieldableComponent`) have no class of their own:
their code is measured in the class that embeds them, `Matchmaker`, the only one so far. The offer and cost tables of the
Clash of Clans curves (97 breakpoints, a binary search) and the components' separate entry points cost 141 felts in all.
`Matchmaker` is 49,114 CASM felts under the P-44 cap (73,728). Measured again after the cost curve's choice B (2026-10-22, the
same breakpoint count): CASM unchanged, Sierra 10,075 to 10,076. `Setup` (43,431) and every other class are unchanged.

## After XP-LEVEL (#641)

Measured on the Mac on 2026-10-21 with `scripts/class-sizes.sh` (release, scarb 2.20.1), main `704ff688` measured the same way.

| Class | Sierra main | CASM main | Sierra XP-LEVEL | CASM XP-LEVEL | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Setup` | 18,024 | 39,861 | 19,067 | 42,112 | +2,251 | 51.4 % |

`Setup` is 31,616 CASM felts under the P-44 cap (73,728). After merging main at `b98a6452` (with #639's `ISetupSpend`):
`Setup` 19,604 Sierra, 43,431 CASM felts, 53.0 % (main 41,179: +2,252), 30,297 under the P-44 cap. `Story` (58,650) and `Challenge` (64,826) are unchanged to the felt:
they call `Setup` as before, and the XP is credited inside `Setup`'s `report` and `credit_story`.

## After CHALLENGE-VRF (#645, the Challenge on the VRF)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, release, the Mac, 2026-10-21). The base is an export of main at
`17b07a14` (`git archive`), measured the same way; its `Challenge` and `Story` are those of `704ff688`.

| Class | Sierra base | CASM base | Sierra #645 | CASM #645 | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Challenge` | 29,831 | 64,826 | 31,512 | 69,494 | +4,668 | 84.8 % |
| `Story` | 25,656 | 58,650 | 25,698 | 58,837 | +187 | 71.8 % |

**`Challenge` is 3,453 CASM felts under the P-44 cap (72,947; 4.7 % of the cap)**, against 8,121 on the base.

- What it adds:
  - `DrawableComponent` (about 800 felts, `vrf-draws.md`, section 6);
  - the queue (`GameImpl::advance`, the legacy fill's two extra picks, `move_draw`), the `Queued` events and the second
    read of the game before a move;
  - the views `draw` and `spawn_salt` and the owner's `set_vrf_provider`.
- `Story` grows by the `Queued` variant of `paved::events::Event`, which it declares and never emits.
- No split now (P-44). The next feature that adds that much to `Challenge` takes the split first: the cold paths
  (`set_setup`, the guardian, `set_vrf_provider`) or the views are the first candidates.

## After AVATAR-CHAIN (#627)

Measured on the VPS on 2026-10-21 with `scripts/class-sizes.sh` (release, scarb 2.20.1 through the machine's shim, under
`prlimit --as=12884901888`, peak 8,827,316 kB VmPeak, 4,592,776 kB RSS), main `b7a544ef` merged.

| Class | Sierra | CASM | Share of the Starknet cap | Under the P-44 cap (73,728) |
|---|---:|---:|---:|---:|
| `Avatar` | 4,027 | 10,091 | 12.3 % | 63,637 |

`Avatar` is a class of its own (`docs/architecture/avatar-chain.md`, section 2): the format and the item are pure libraries,
the catalogue a component it embeds. `Setup` is unchanged (43,431, 53.0 %): `Avatar` pays through #639's
`ISetupSpend::spend_cobbles`, so no entry point is added to `Setup`. `Challenge` and `Story` are unchanged by this
change. The hand-over's single-class version (a layout of widths, its own `spend_cobbles` on `Setup`) measured 11,318
for `Avatar` and put `Setup` at 50.2 %.

## After LEAGUES (#644, leagues and seasons)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, release, VPS, 2026-10-22, under
`prlimit --as=12884901888`, peak RSS 4,779,016 kB). The base is an export of main at `62056003` (`git archive`),
measured the same way.

| Class | Sierra base | CASM base | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Matchmaker` | 10,076 | 24,614 | 14,084 | 33,244 | +8,630 | 40.6 % |
| `Setup` | 19,604 | 43,431 | 21,119 | 47,384 | +3,953 | 57.8 % |

- `Matchmaker` embeds the two new components (`SeasonableComponent`, `LeagueableComponent`), the league table, the
  rolls, the credits and the views `league`, `season_clock`, `current_season`, `league_record`, and the pool capped at Sovereign
  (`pool_crowns`, after review), and the calendar: the table of the 200 equinoxes and solstices of 2026 to 2075 and its
  search (about 1,300 felts): 40,484 CASM felts under the P-44 cap (73,728).
- `Setup` gains `ISetupLeague` (`credit_league`, `report_pvp`, `pvp_progress`) and the PvP ledger's claim: 26,344 under
  the P-44 cap.
- Every other class is unchanged to the felt (`Challenge` 69,494, `Story` 58,837, `Village` 57,691, `Avatar` 10,201):
  the Challenge's game over writes the same `Progress` as before (`docs/architecture/leagues.md`, section 7).


## After VILLAGE-REWARDS (#642, village rewards and tiers)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, release, VPS, 2026-10-22, under
`prlimit --as=12884901888`, peak RSS 4,912,308 kB), main `0a39016f` and this branch.

| Class | Sierra main | CASM main | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Rewards` | | | 4,357 | 10,771 | new | 13.1 % |
| `Setup` | 21,119 | 47,384 | 22,079 | 49,984 | +2,600 | 61.0 % |

- `Rewards` is a class of its own (`docs/architecture/village-rewards.md`): it embeds `DrawableComponent` (#638) for the offers'
  draws and places through `Village.place`, so `Village` (57,691) is unchanged; 62,957 CASM felts under the P-44 cap (73,728).
- `Setup` gains `ISetupRewards` (`set_rewards`, `rewards`, `credit_reward`), the grant called from `report`, `credit_story` and
  `report_pvp`, and the skins' minimum tier (`set_skin_tier`, `skin_tier`, the check in `buy_skin`): 23,744 under the P-44 cap.
  It was past P-64's 50 % review point already (57.8 % after #644); the grant had to be in `Setup` or in each mode system, and
  `Challenge` has 3,453 felts left.
- Every other class is unchanged to the felt (`Challenge` 69,494, `Story` 58,837, `Village` 57,691, `Matchmaker` 33,244,
  `Avatar` 10,201): the mode systems call `Setup` as before.


## After PVP-ATTACKS (#643, the PvP attacks)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1 through the machine's shim, release, VPS, 2026-10-23, under
`prlimit --as=12884901888`, peak RSS 5,078,480 kB), main `ef5ed286` and this branch (measured again after review 1).

| Class | Sierra main | CASM main | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|---:|---:|
| `Arena` | | | 28,368 | 65,383 | new | 79.8 % |
| `Matchmaker` | 14,084 | 33,244 | 14,847 | 35,392 | +2,148 | 43.2 % |
| `Village` | | 57,691 | 25,160 | 58,019 | +328 | 70.8 % |

- `Arena` is a class of its own (`docs/architecture/pvp-attacks.md`): it embeds the engine for the move's fit check and the
  finish's replay, as `Story` does (58,837, unchanged), and the pieces `DrawableComponent`, `DeckableComponent` and
  `RecordableComponent`: 8,345 CASM felts under the P-44 cap (73,728). The engine is most of it; the next feature of the
  attacks that needs room takes it from a piece moved out (the NPC levels' read of `Story`, the views) before the engine.
- `Matchmaker` gains the hold of an attack's 0-star cost in `CrownableComponent` (`hold`, `release`, `held`, two events)
  its calls in `start_attack`, `settle` and the season roll, and `cancel_match` (review 1): 38,336 under the P-44 cap.
- `Village` gains the view `parcel_of`, the attack's snapshot of a territory: 15,709 under the P-44 cap.
- Every other class is unchanged to the felt (`Challenge` 69,494, `Story` 58,837, `Setup` 49,984, `Rewards` 10,771,
  `Avatar` 10,201).

## After PLAYER-RENAME (the player's name on Avatar)

Measured with `scripts/class-sizes.sh` (scarb 2.20.1, release, the Mac, 2026-11-07, `/usr/bin/time -l`, peak RSS 4.14 GB).

| Class | Sierra after | CASM after | Change (CASM) | Share of the Starknet cap |
|---|---:|---:|---:|---:|
| `Avatar` | 8,405 | 18,854 | +8,653 (10,201 at the last measure, "After PVP-ATTACKS") | 23.0 % |
| `Setup` | 22,475 | 51,026 | unchanged by this change | 62.3 % |

- `Avatar` gains `IAvatarName` (`set_rename_price`, `rename`, the views `name`, `renames`, `rename_price`, `name_owner`), the
  name's check (`avatar::name`: strict UTF-8, the allowed characters, the case folding, the key's hash) and two events: 54,874
  CASM felts under the P-44 cap (73,728). The name went in
  `Avatar` rather than in `Setup`, which is past P-64's 50 % review point; `Avatar` pays through `Setup.spend_cobbles` as before.

## The engine as one class (A2, #1180)

The owner's ask of 2026-12-01 (#1180, part of #1178): the core of the game in one declared class, `Engine`, reached by
library call from every contract that plays, one call per whole operation and never one inside a loop. It reopens P-25
and P-44 above, taken when two classes held the engine and a simple move was to cost at most +3 %. This section holds
the gate of #1180 (proposal 5): the figures, measured before any host moves.

### What was built

- **`Engine`** (`contracts/src/systems/engine.cairo`), declared, never deployed. Its entry points
  (`paved::engine::IEngine`) are whole operations:
  - `start(mode, random, free)`: a played game, its seed and first tiles from the host's VRF word (`HostableComponent`);
  - `build(game, orientation, x, y, random)` and `discard(game, random)`: one move (`PlayableComponent`);
  - `finish(game)`: a game ended by its player (`PlayableComponent::surrender`);
  - `replay(board, moves)`: a whole list of moves, the loop inside the engine (`paved::engine::replay`): a Story run, an
    attack's check, a village's tiles. The board is data: a new game or one of the host's, its starter and placed
    tiles, its tile limit, whether a move is checked and fitted, whether the game is kept;
  - `version()`: `ENGINE_VERSION`, read once when an owner sets the class.
- **`EngineHostComponent`** (`contracts/src/components/engine_host.cairo`): a host's `engine_class` slot, its setter (the
  host gates it behind its owner) and the dispatcher (`engine()`, one read of the slot per transaction).
- **`MoveRandom`**: a move's random is `Given` by the host (drawn before the move, as `Challenge` does today) or
  `Drawn` by the engine, after its one read of the game, from the host's VRF provider (the provider and the
  one-draw-per-transaction guard are the host's flat storage, `DrawableComponent`). `PlayableComponent` takes either
  as a generic source (`RandomSource`), so a host that gives its word compiles no draw: every class of main is
  byte-identical after this change (`Challenge` 69,494, `Story` 58,837, `Village` 58,019, `Arena` 65,383, `Setup`
  50,998, compared bytecode to bytecode).
- No host moves in this pull request (#1180, proposal 6: one pull request per host). The figures below come from
  prototypes of the hosts on `Engine`, built for the measure and not merged.

### The gate's figures

**1. The size of `Engine`, every entry point in: 64,168 CASM felts (78.3 % of 81,920), 29,005 Sierra.** 9,560 under the
73,728 line, so no diagnosis or split is due (the owner's rule for a class that does not fit). Where its bytes go
(release, the class's segment lengths, as in section 1):

| Module | CASM | | Module | CASM |
|---|---:|---|---|---:|
| `structure::placement` | 10,261 | | `structure::owners` | 2,317 |
| `models::game` | 8,556 | | `structure::walk` | 2,307 |
| `structure::forest` | 6,181 | | `engine` (`replay` and its board, Serde of the arguments) | 3,854 |
| `store` | 5,909 | | `systems::engine` (the ABI wrappers) | 1,424 |
| `structure::oriented` | 4,980 | | `helpers::random_deck` | 1,202 |
| `structure::state` | 4,202 | | `components::hostable` (`start`) | 1,080 |
| `components::playable` (`build`, `discard`, `finish`) | 3,904 | | `structure::assessment` | 901 |
| `types::deck` | 2,434 | | the rest (tables, `core`, events, quests, drawable, multiplier, record) | 4,556 |

The replay adds 3,854 felts to what the move needs; the spawn 1,080. The 9,560 felts left are the room for #1184 (A6,
tile properties) and the modes' data.

**2. Each host without the engine** (prototypes on `Engine`, release):

| Class | Today | On `Engine` | Change | What it keeps |
|---|---:|---:|---:|---|
| `Challenge` | 69,494 | 15,506 | -53,988 | the purchase, the wiring, the guardian, the VRF, the views |
| `Story` | 58,837 | 15,005 | -43,832 | the campaigns and levels, the stars; its replay is one `replay` call |
| `Village` | 58,019 | 15,124 | -42,895 | parcels and demolitions; `found`, `place` and `demolish` are one `replay` call each |
| `Arena` | 65,383 | 27,439 | -37,944 | the attack; it keeps the per-move fit check on the attack's board (`placement::assert_fits`), which #1190 (B6) may move into the engine |

A host weighs 15,000 to 27,500 felts: the contract map of `contracts-v2.md` is no longer drawn by the engine's size.

**3. The gas of every scenario of `contracts/tests/gas.cairo`**, before (main) and with `Challenge` on `Engine`, two
variants of the move's draw: (H) the host draws before the call, as today, and passes the word; (E) the engine draws
after its one read of the game (`MoveRandom::Drawn`). L2 gas; every scenario not listed is unchanged to the unit in
both profiles.

| Scenario | Release, before | (H) host draws | (E) engine draws | Test profile, before | (H) | (E) |
|---|---:|---:|---:|---:|---:|---:|
| a0 open simple move | 3,053,233 | +129,280 (+4.2 %) | -36,723 (-1.2 %) | 5,802,627 | +193,010 (+3.3 %) | -60,783 (-1.0 %) |
| a simple move | 3,358,377 | +129,280 (+3.8 %) | -36,723 (-1.1 %) | 6,277,804 | +193,010 (+3.1 %) | -60,783 (-1.0 %) |
| c close a large city | 3,303,537 | +129,470 (+3.9 %) | -36,533 (-1.1 %) | 6,224,634 | +193,010 (+3.1 %) | -60,783 (-1.0 %) |
| d worst case | 3,606,972 | +129,660 (+3.6 %) | -36,343 (-1.0 %) | 6,935,426 | +193,010 (+2.8 %) | -60,783 (-0.9 %) |
| e close a forest | 4,873,586 | +129,470 (+2.7 %) | -36,533 (-0.7 %) | 9,558,693 | +193,010 (+2.0 %) | -60,783 (-0.6 %) |
| f worst forest scan | 9,344,292 | +129,660 (+1.4 %) | -36,343 (-0.4 %) | 19,571,226 | +193,010 (+1.0 %) | -60,783 (-0.3 %) |
| l game over on a build | 4,000,285 | +128,900 (+3.2 %) | -36,623 (-0.9 %) | 7,753,795 | +193,010 (+2.5 %) | -60,863 (-0.8 %) |
| s game over on a discard | 2,450,261 | +124,640 (+5.1 %) | -41,493 (-1.7 %) | 4,568,121 | +170,590 (+3.7 %) | -83,583 (-1.8 %) |
| z24 move without a draw | 2,386,760 | +128,900 (+5.4 %) | -36,623 (-1.5 %) | 4,694,160 | +193,010 (+4.1 %) | -60,863 (-1.3 %) |
| z25 move that fills the queue | 3,171,309 | +129,280 (+4.1 %) | -36,723 (-1.2 %) | 6,270,729 | +193,010 (+3.1 %) | -60,783 (-1.0 %) |
| g closing move (surrender) in its day | 2,168,250 | +120,920 (+5.6 %) | +120,920 (+5.6 %) | 4,026,300 | +160,390 (+4.0 %) | +160,590 (+4.0 %) |
| i closing move after its day | 1,892,480 | +120,920 (+6.4 %) | +120,920 (+6.4 %) | 3,568,400 | +160,390 (+4.5 %) | +160,590 (+4.5 %) |
| k closing move, full report | 2,361,460 | +120,920 (+5.1 %) | +120,920 (+5.1 %) | 4,562,910 | +160,390 (+3.5 %) | +160,590 (+3.5 %) |
| x closing move in a week | 2,321,772 | +120,920 (+5.2 %) | +120,920 (+5.2 %) | 4,320,682 | +160,390 (+3.7 %) | +160,590 (+3.7 %) |
| y closing move, full report in a week | 2,520,062 | +120,920 (+4.8 %) | +120,920 (+4.8 %) | 4,873,882 | +160,390 (+3.3 %) | +160,590 (+3.3 %) |
| z6 free game over | 1,054,800 | +120,920 (+11.5 %) | +120,920 (+11.5 %) | 1,962,540 | +160,390 (+8.2 %) | +160,590 (+8.2 %) |
| m spawn | 11,075,365 | +126,230 (+1.1 %) | +126,230 (+1.1 %) | 19,168,149 | +198,500 (+1.0 %) | +198,700 (+1.0 %) |
| n spawn with a referrer | 11,699,635 | +126,230 (+1.1 %) | +126,230 (+1.1 %) | 20,063,019 | +198,500 (+1.0 %) | +198,700 (+1.0 %) |
| z5 free spawn | 4,008,733 | +126,330 (+3.2 %) | +126,330 (+3.2 %) | 8,511,247 | +198,700 (+2.3 %) | +198,900 (+2.3 %) |
| z26 set the VRF provider | 199,230 | 0 | 0 | 272,150 | +400 (+0.1 %) | +400 (+0.1 %) |

What the figures say:

- **The cost of the one call on a move is +129,280 L2 gas in release** (H, scenario a, +3.8 %; the class hash's read,
  the call, the six arguments and the engine's wrapper), +193,010 in the test profile. The 2026-10-07 figure was
  +138,440 (section 2): the same order.
- **The host's own read of the game, made only to know whether the move draws, costs about as much as the call**:
  removing it from (H) on z24 measured 193,896 in release and 321,686 in the test profile (`Challenge.move_random`
  reads the game, then the move reads it again). With the draw in the engine (E), the move reads the game once, and a
  move through `Engine` costs **less than today's move in its own class: -36,723 in release (-1.1 %), -60,783 in the
  test profile**. (E) is the variant to build: the hosts pass `MoveRandom::Drawn(kind)`.
- A closing by surrender pays the call alone (+120,920 in release, +5.1 to +6.4 %, +11.5 % on z6, the free game's
  small game over): `finish` is short and its game read is the only one. The `Challenge` pull request may keep the
  surrender in the host if its size allows: a measure of that pull request.
- A spawn pays the call (+126,230, +1.1 %): the spawn's draw stays the host's (its salt counts the player's spawns, in
  the host's storage), so there is no read to save.

**Open point 1 of #1180 (the cost accepted on a move)**: the default holds, "the owner's ask stands if a simple move
costs at most +6 % in release". With (E), no simple move costs more than today (a -1.1 %, the worst simple move z24
-1.5 %); with (H) the worst is z24 at +5.4 %. Recorded as D-32 in `docs/programme/DECISIONS.md`: the ask stands, the
hosts move one by one, `Challenge` last (open point 2's default).

**The committed ceilings** of `gas.cairo`'s existing scenarios are unchanged here: no host moved. When `Challenge` moves, its moves fall
under their ceilings and its closings and spawns rise by the call measured above; at today's ceilings y (5,034,472
against 4,874,485) and z6 (2,123,130 against 1,983,591) would fail in the test profile, so that pull request raises
those two ceilings by the measured cost of the call (+160,590, test profile), stated there.

**The `Engine` path's own ceilings** (rule 10 of #1178): `contracts/tests/gas.cairo` gains e1 to e6, each entry point of
`Engine` through the host of the tests (`EngineHostMock`, one library call, the move's draw in the engine), with a
committed ceiling at the test-profile figure + 5 %, rounded up:

| Scenario | Release | Test profile | Ceiling |
|---|---:|---:|---:|
| e1 `start` (the host gives the spawn's word) | 2,553,229 | 6,644,161 | 6,976,370 |
| e2 `build`, scenario a (a 2-tile city closed, the next tile drawn) | 3,317,574 | 6,109,460 | 6,414,933 |
| e3 `discard`, the next tile drawn | 1,462,716 | 2,437,579 | 2,559,458 |
| e4 `finish` | 679,008 | 1,103,578 | 1,158,757 |
| e5 `replay`, Story's 38-tile level (37 moves, 5,629 points) in one call | 78,640,169 | 160,024,882 | 168,026,127 |
| e6 `replay`, one tile on a kept board (a village's place) | 2,673,395 | 5,393,615 | 5,663,296 |

e2 against `Challenge`'s a (3,358,377 in release, 6,277,804 in the test profile) is the variant E above without the
purchase's host code; e5 against `Story.submit_run` of the same level (160,534,980, test profile, `CEILING_SUBMIT_38`)
is the replay without the level's reads and the stars. Measured with the other gas runs (the release figures in the
copy without the unit tests).

### The VRF (#1180, proposal 3)

Measured, not chosen by argument: the engine draws a move's random (E). Against (H) it saves the host's read of the
game (193,896 in release on z24) and costs nothing in the class (the draw's code is 399 felts in `Engine`, none in a
host). The draw is the same one: `DrawableComponent::draw_random` with the host's kind, the game's id and the index
`GameImpl::move_draw` gives, on the host's provider and the host's one-draw-per-transaction slot
(`test_engine_drawn_is_given`). A move that draws nothing consumes no draw (`test_engine_drawn_only_when_the_move_draws`).
The spawn's draw stays the host's.

### The class hash (#1180, proposal 4)

- One storage read per transaction, `EngineHostComponent::engine_class`, included in the figures above.
- Set by the host's owner (`set_engine_class`, `paved::engine::IEngineHost`) and by the constructor: an engine fix or a
  new tile property is one declaration and one call per host.
- **A constant is still ruled out.** The test build and the release build of `Engine` are not the same program (the
  dev profile compiles with `inlining-strategy = "avoid"`: `Engine`'s Sierra program is 30,093 felts in the test build and 29,005 in release, measured on this branch), so their class
  hashes differ, and a constant would tie every host to one build; and a constant would make every engine fix a new
  class for each host, which is what the owner's ask removes.

### Security: the hosts run foreign code on their own storage

A library call runs the class's code as the host: its storage (the games, the owner, the wiring, the VRF slots), its
caller, its events, and its syscalls, `replace_class_syscall` included. A wrong class hash can do anything the host's
own code can: rewrite any slot, emit any event, call any contract as the host (a token transfer of what the host
holds), replace the host's class. So:

- **Who sets it**: the host's owner only (`set_engine_class`, `Ownable: caller is not owner` for anyone else), and the
  constructor. No other path writes `engine_class`. It is an owner power of the same weight as `upgrade`, and goes
  under the same keys (`docs/architecture/upgrade-owner.md`).
- **What it refuses**: zero (`Engine: class is zero`); a class that does not answer `version` (another declared class:
  the library call reverts; a hash of no declared class: the whole transaction fails, a failure the caller cannot
  catch, so it is not a test of the suite); a class whose `version` is not `ENGINE_VERSION`
  (`Engine: wrong class`). This catches a wrong hash pasted by mistake, not a malicious class that answers the
  version: that is the owner's trust, as for `upgrade`.
- **A slot that is zero** (an in-place upgrade before the owner's call): every entry point that plays reverts
  (`Engine: class not set`); nothing is written.
- **`Engine` itself** has no owner, no storage of its own that anything reads, and no access check: its code only ever
  runs as its caller. A deployed instance would play on its own storage, harmlessly.
- **Not a call to another contract**: no allow-list, no address, no caller check; the engine cannot be reached by
  anyone but the host's own entry points.

Tested in `contracts/src/tests/engine.cairo` (`test_engine_class_*`), on the host of the tests
(`contracts/src/mocks/engine_host.cairo`).

### No library call inside a loop

`scripts/check-system-files.sh` refuses, in every system and component file, a library call (`.engine()`, a library
dispatcher or a variable holding one, `library_call_syscall`) inside a `for`, `while` or `loop` body; its cases are in
`scripts/check-system-files.test.sh`. The loops of a Story run, an attack's check and a village's rebuild are inside
`replay`.

### Goldens and differential tests

- `replay` against `Story.submit_run` on the five levels of the Story tests (321, 788, 900, 5,629 and 16,546 points,
  the client engine's scores) and its checks (`test_engine_replay_*`).
- `start`, `build`, `discard`, `finish` against `Challenge`, move by move on the same placements
  (`test_engine_plays_as_challenge`).
- The prototype of `Challenge` on `Engine` (E) ran the whole suite (`snforge test`, 1,385 tests): 1,320 passed and every
  golden, differential and e2e assertion on a game held. The 27 failures are of the test harness, none of the engine:
  19 tests deploy `Challenge` by hand with its old constructor (no class hash), 6 exceed their whole-test gas budget
  (`#[available_gas]`: the extra declaration of `Engine` and one call per spawn and closing), and 2 are the ceilings
  y and z6 named above. The `Challenge` pull request updates those tests and states the budgets it raises.

### How it was measured

- Main at `c7af2293c` and this branch, 2026-12-01, scarb 2.20.1 and snforge 0.64.0, on the Linux build machine,
  through its `scarb` wrapper (one heavy Cairo run at a time, its memory scope raised to 15 GB). Sizes from
  `scripts/class-sizes.sh` (release); the split by module from the class's segment lengths, as in section 1.
- Gas: `snforge test test_gas_` and `snforge test --release test_gas_`, `--max-threads 2`. The release test build of the
  whole package passes 15 GB of RSS, so both profiles' gas runs were made in a copy of `contracts/` without the unit
  tests (`src/tests` and the `#[cfg(test)]` modules removed; the integration target `tests/gas.cairo` kept): its
  test-profile figures are identical to the whole package's, every scenario to the unit. Peak RSS of those runs 5.1 to
  5.5 GB; of the release builds 4.0 to 5.3 GB.
- The prototypes (`Challenge`, `Story`, `Village`, `Arena` on `Engine`, and the variants H and E) were copies of
  `contracts/` outside the repository, deleted after the measure: the constructor of each takes the class hash, and
  the test setups declare `Engine` and pass it.

### As built: `Story` and `Challenge` on `Engine` (A7, #1211)

The two hosts no other issue moves (`Village` and `Arena` move with #1189 and #1190). Each holds no move code now: its
moves are library calls to `Engine`, one per whole operation, and its class keeps its own feature.

- **`Story`**: `submit_run` is one `replay` call for the whole run (a new board, not kept, every move checked and
  fitted). Every rule of Story mode moved to `CampaignsComponent` (`components/campaigns.cairo`, flat at the same
  names, `Story`'s events flat under the same names and keys): the owner's `set_campaign` and `set_level` (their
  checks and packing), the run (the level's reads, the unlock, the replay, the best score, the stars and their
  payment) and the wiring of `Missions`. The component names no other contract: it calls the ports `Replay` (local,
  `EngineHostComponent`), `Stars` (remote, `Missions.credit_story`) and `Access` (local, the owner). `story.cairo`
  holds the component lines, the storage and events, the constructor, entry points of one call each and one
  implementation per port, so it left the `LEGACY` list of `scripts/check-system-files.sh`. A built move's orientation
  and position are checked first with `Story`'s errors, as before (`'Story: invalid orientation'`, `'Story: invalid
  position'`); the free cell and the fit are the engine's.
- **`Challenge`**: `spawn` and `spawn_free` draw the spawn's word (its salt is the host's) and call `start`; `build`
  and `discard` make one call each with `MoveRandom::Drawn(MOVE_KIND)`, so the engine draws after its one read of the
  game and `Challenge.move_random` (the second read #1203 noted) is gone; `surrender` calls `finish`. Every rule of
  the paid and free games moved to `ChallengeComponent` (`components/challenge.cairo`, flat at the names `Challenge`
  held them under): the spawns (the pause, the wiring checks, the spawn's draw, the referral rule and the price, the
  mint), the moves and the game-over report, the wiring's setters and the emergency stop (G4). The component names no
  other contract: it calls the ports `Engine` and `Draw` (local: `EngineHostComponent`, `DrawableComponent`),
  `Missions`, `Purchase` (the token's transfer and `Economy`) and `Mint` (`Collection`), remote, and `Access` (the
  owner), local (`paved::ports`). `challenge.cairo` holds the component lines, the storage and events, the embedded
  entry points (one call each) and one implementation per port, so it left `LEGACY` too. The test-only pin of the dead
  fields (`DeadFieldsTrait`, read by `cold_paths_audit`) sits beside the component, re-exported at its old path.
  Both components are also tested on hosts whose ports are all local (`mocks/challenge_host.cairo`,
  `mocks/campaigns_host.cairo`; `tests::challenge_component`, `tests::campaigns_component`), and both hosts'
  `set_engine_class` have a gas ceiling (`tests/gas.cairo`, z50 and z51).
  `HostableComponent` and `PlayableComponent` stay declared for their storage and events only (`upgrades.md`, "New
  live slots since the Engine class").
- **The class hash** of each: the constructor's last argument and the owner's `set_engine_class`
  (`EngineHostComponent`), read once per transaction: by the one `start`, `build`, `discard`, `finish` or `replay` call
  (a spawn checks no class before its draw: without one, `start` reverts the whole spawn). `scripts/deploy.sh` declares `Engine` first and passes it to
  both constructors. Zero, another class and an unset slot fail closed, tested in `tests::story` and
  `tests::e2e::access` (`test_*_engine_class_*`).

**Sizes** (`scripts/class-sizes.sh`, release, CASM felts; main at `208b976d9`):

| Class | Main | On `Engine` | The gate's prototype | Against the prototype |
|---|---:|---:|---:|---:|
| `Story` | 58,837 (71.8 %) | 15,592 (19.0 %) | 15,005 | +587 (+3.9 %) |
| `Challenge` | 70,526 (86.1 %) | 16,519 (20.2 %) | 15,506 | +1,013 (+6.5 %) |
| `Engine` | 63,814 | 63,814 | 64,168 | unchanged by this change |

The differences against the prototypes, both within the 10 % of #1211: `Challenge` gained `Engine`'s setter and view
(`set_engine_class`, `engine_class`, the version check), and A4 (#1182) gave it its own wiring (`set_economy`,
`set_collection`, `wiring`, `Missions`' credit and report) after the prototype was measured; `Story` gained the same
setter and view, and turns its moves into the engine's `ReplayMove` list with its own two checks. About 57,000 felts
are free in `Challenge` (open point 2 of #1211: nothing is added to it here).

**Gas** (`contracts/tests/gas.cairo`, L2 gas, main at `208b976d9` against this branch; every scenario not listed is
unchanged to the unit in both profiles). Before `Challenge`'s rules moved to components, the figures were the gate's
variant (E) to the unit. The move to `ChallengeComponent` and its ports changes a call by -1,700 (a move) to -400
(a spawn: the ports' calls, less the class's second read; the class is read once, by `start`) in release, and `z5`'s game draws
another seed (the class hash, so the address, changed). The component's move entries and small helpers are
`#[inline(always)]`; the spawns, the purchase and the report are not (inlined, `Challenge` weighs 18,268):

| Scenario | Release | Change | Test profile | Change |
|---|---:|---:|---:|---:|
| a simple move | 3,320,754 | -37,623 (-1.1 %) | 6,220,411 | -57,383 (-0.9 %) |
| a0, c, d, e, f, z25 (moves) | | -37,243 to -37,623 | | -57,383 |
| z24 move without a draw | 2,349,237 | -37,523 (-1.6 %) | 4,636,687 | -57,463 (-1.2 %) |
| l game over on a build | 3,795,055 | -37,523 (-1.0 %) | 7,387,555 | -57,663 (-0.8 %) |
| s game over on a discard | 2,241,761 | -40,793 (-1.8 %) | 4,179,161 | -80,383 (-1.9 %) |
| g, i, k, x, y (closing by surrender) | | +121,620 (+5.2 to +7.1 %) | | +163,790 (+3.6 to +5.0 %) |
| z6 free game over | 1,134,633 | +121,620 (+12.0 %) | 1,979,933 | +165,090 (+9.1 %) |
| m, n spawn | | +125,330 (+1.1 %) | | +206,500 (+1.1 %) |
| z5 free spawn | 3,998,426 | +125,830 (+3.1 %) | 8,536,420 | +205,000 (+2.4 %) |
| z26 set the VRF provider | 199,230 | 0 | 272,950 | +800 |
| `Story.submit_run`, 38 tiles (`test_story_gas_submit_38`) | | | 163,932,950 | +2,777,860 (+1.7 %) |
| `Story.submit_run`, 72 tiles | | | 327,870,622 | +5,067,980 (+1.6 %) |

- A move costs less than on main (the acceptance: at most +3.8 %): one read of the game instead of two.
- A closing by surrender pays the call alone, as the gate measured; a spawn pays it and the ports' calls (above). No
  ceiling had to rise: every closing and spawn stays under its committed ceiling. The ceilings of the moves that went down (a0, a, c, d, e, f, l, s, z24,
  z25) are lowered by the measured decrease (test profile); `CEILING_SUBMIT_38` (168,561,729) is not moved.
- `Story`'s run pays its moves' serialisation into the call (five felts a move, written and read), the conversion to
  `ReplayMove` and its own two checks per move: about 75,000 L2 gas a move in the test profile.

**Measured** on the Linux build machine, 2026-12-02, scarb 2.20.1 and snforge 0.64.0, through the machine's Cairo
wrapper (one heavy run at a time, an 8 GB memory scope). The whole test build passes that scope, so the tests ran in
trimmed copies of `contracts/` (`src/lib.cairo`'s test modules cut to a group, the integration target kept only for
gas): each group's peak 6.4 to 7.5 GB RSS. The gas runs: the same copy of main and of this branch, `snforge test
test_gas_` and `snforge test --release test_gas_` (peaks 2.4 GB and 7.4 GB).
