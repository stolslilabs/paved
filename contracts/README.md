# Paved contracts

Native Starknet contracts of Paved (Cairo, no framework). The set is the Contracts v2 plan's (#1178), assembled in
#1200: `docs/architecture/contracts-v2.md` (the ports, the budgets, and section 23 for the set as deployed, with each
class's size and each transaction's gas and calls).

## The set

| Contract | What it holds |
|---|---|
| `Account` | the player's purse (Cobbles, XP, the Town Hall), the inventory, the chests, the shop, the packs |
| `Missions` | the quests, the achievements and the daily milestones |
| `Village` | the layouts of a player's village |
| `Matchmaker` | the PvP pool, the leagues and the crowns |
| `Arena` | the attacks |
| `Story` | the campaigns and their levels |
| `Avatar` | the avatar's parts, items and skins |
| `Trial` | the seeded games: the daily Puzzle, and the games of the Joust and the Tournament |
| `Tournament` | the weekly Tournament (registration, the lazy bracket, the claims) |
| `Guild` | the guilds and the weekly Joust |
| `Voyage` | the weekly Expedition |
| `Masterpiece` | the weekly Masterpiece |
| `Colossus` | the weekly shared site |
| `Engine` | a class only: the moves, by library call |

The removable economy (left out with `scripts/deploy.sh <network> --no-economy`): `Challenge` (the paid daily game),
`Collection` (its NFT), `Economy`, `PavedToken`, `Vault` (vPAVED), and on devnet and Sepolia the `Faucet` (USDC) and
`MockRouter`. `MockVrfProvider` stands for Cartridge's VRF provider on devnet.

`Daily`, `Tutorial`, `Lobby`, `Setup` and `Rewards` no longer exist: `Daily` is `Challenge` (D-23), `Tutorial` left in
D-21, `Lobby` in D-24, `Setup` was split into `Account` and `Missions` (#1182) and `Rewards` went into `Account` (#1187).

## Deployment

`scripts/deploy.sh devnet` deploys the whole set on a local starknet-devnet; `sepolia` on Starknet Sepolia (the cap of
Starknet). The wiring between the contracts is data, `deployments/set/wiring.json` (one row per address or allow-list: the
setter and the view that reads it back), and the weekly calendars are `deployments/set/schedules.json`; both are read by
`scripts/wiring.py`, which also checks them against the ABIs (`python3 -I scripts/wiring.py check`, in the CI) and
generates the assembly test's copy (`src/tests/assembly/wiring.cairo`). See `deployments/README.md`.

The assembly test (`snforge test paved::tests::assembly`) deploys the set from the table, with and without the economy,
and plays the player's loop on it (the days, the cups and the boards of a week, three tests a deployment), every
transaction within its call budget. The PvP quests both deployments define are `deployments/set/quests.json`.

The same loop on a fresh devnet, from one command: `scripts/devnet-loop.sh [--no-economy]` starts starknet-devnet,
deploys the set with `scripts/deploy.sh devnet --unmerged`, plays the loop with real transactions only
(`scripts/signer/devnet-loop.mjs`, run by bun: no storage written, the node's clock moved, the Expedition's and the
Masterpiece's moves chosen on game-core's copy of each board, each transaction's calls counted in its trace against the
same budgets, every claim required to pay), then stops the node. It needs `npm ci` in `scripts/signer` and the root's
`bun install`, and exits 0 when every step passed.

## Toolchain

Pinned in `.tool-versions`: scarb 2.20.1, starknet-foundry (snforge) 0.64.0.

```sh
scarb fmt --check
scarb build
snforge test            # whole suite (CI); locally, filter: snforge test paved::tests::assembly, snforge test test_gas_
```

Runs are single-threaded (`RAYON_NUM_THREADS=1`); measure peak memory first and run under the cap of `AGENTS.md`.
Gas and coverage measures: `scripts/measure.sh`. Class sizes against the cap: `scripts/class-sizes.sh` (`CLASS_CAP`).

## Layout

- `src/systems`: the contracts (entry points, constructors and ports only: `scripts/check-system-files.sh`).
- `src/components`: the components the systems embed.
- `src/ports`: the interfaces one contract calls on another.
- The rules, as pure logic, by feature: `src/estate`, `src/village`, `src/attack`, `src/matchmaker`, `src/missions`,
  `src/trial`, `src/expedition`, `src/masterpiece`, `src/colossus`, `src/schedule`, and the game's `src/types`,
  `src/elements`, `src/helpers`, `src/models`.
- `src/tests`: the unit and end-to-end tests, the golden games, the assembly test; `tests/`: the gas measures and their
  ceilings (integration crate).
