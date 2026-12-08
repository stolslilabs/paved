# Deployments

`<network>.json` records one deployment of the native contracts for the client. `devnet.json` exists;
`sepolia.json` (Starknet Sepolia, public playtests, D-16) was written by phase 2 of S-1 at 009bb3c (see "Sepolia" below). Mainnet is
the owner's act and `scripts/deploy.sh` refuses it.

## Shape

```json
{
  "network": "devnet",
  "chain_id": "0x534e5f5345504f4c4941",
  "rpc_url": "http://127.0.0.1:5050",
  "deployed_at": "<git commit sha the contracts were built from>",
  "deployed_block": 5,
  "token": { "address": "0x..", "class_hash": "0x..", "decimals": 6, "symbol": "USDC" },
  "contracts": {
    "Challenge":   { "address": "0x..", "class_hash": "0x.." },
    "Account":     { "address": "0x..", "class_hash": "0x.." },
    "Missions":    { "address": "0x..", "class_hash": "0x.." },
    "Collection":  { "address": "0x..", "class_hash": "0x.." },
    "Economy":     { "address": "0x..", "class_hash": "0x.." },
    "PavedToken":  { "address": "0x..", "class_hash": "0x.." },
    "Vault":       { "address": "0x..", "class_hash": "0x.." },
    "Faucet":      { "address": "0x..", "class_hash": "0x.." },
    "MockRouter":  { "address": "0x..", "class_hash": "0x.." },
    "Story":       { "address": "0x..", "class_hash": "0x.." },
    "Avatar":      { "address": "0x..", "class_hash": "0x.." },
    "Matchmaker":  { "address": "0x..", "class_hash": "0x.." },
    "Village":     { "address": "0x..", "class_hash": "0x.." },
    "Arena":       { "address": "0x..", "class_hash": "0x.." },
    "Trial":       { "address": "0x..", "class_hash": "0x.." },
    "Tournament":  { "address": "0x..", "class_hash": "0x.." },
    "Guild":       { "address": "0x..", "class_hash": "0x.." },
    "Voyage":      { "address": "0x..", "class_hash": "0x.." },
    "Masterpiece": { "address": "0x..", "class_hash": "0x.." },
    "Colossus":    { "address": "0x..", "class_hash": "0x.." },
    "MockVrfProvider": { "address": "0x..", "class_hash": "0x.." }
  },
  "test_paved": { "0x<predeployed account>": "1000000000000000000000" }
}
```

| Field | Meaning |
|---|---|
| `network` | `devnet` or `sepolia` |
| `chain_id` | Felt of the chain id, hex (`0x534e5f5345504f4c4941` is `SN_SEPOLIA`, the starknet-devnet default) |
| `rpc_url` | Node the script ran against. On Sepolia, the variable name `$STARKNET_RPC_URL`: the deployer's endpoint may carry an API key, so the client sets its own public Sepolia RPC |
| `deployed_at` | `git merge-base HEAD origin/main`, the main commit whose contract sources were deployed, when `git diff --quiet <that> -- contracts/src contracts/Scarb.toml contracts/Scarb.lock` holds (the working tree, which is what the build compiles) and `contracts/src` has no untracked file. Otherwise the script refuses (deploy from main-equivalent sources) |
| `deployed_block` | Block number of the first deploy transaction (`MockUSDC`). Start indexing events here; the declares are in earlier blocks |
| `token` | The ERC20 `Daily` charges: USDC (`MockUSDC` on devnet, repeated under `contracts`). `decimals` is read from the deployed token by call (6); `symbol` is `USDC` |
| `contracts.<Name>` | Address and class hash. `Economy`, `PavedToken` and `Vault` are the economy (P8, `docs/architecture/economy.md`). `Collection` (P8 E5b) is the soulbound ERC721 of the games: every spawn mints the game to its player; the indexer reads its mints. On devnet and Sepolia (P-39), `MockUSDC` and `MockRouter` stand in for USDC and the Ekubo router; the script refuses both by name on mainnet. `Token` is the old mock ERC20 (devnet only, refused elsewhere by name, absent from `sepolia.json`), no longer charged by `Daily`, kept while the client still reads it |
| `contracts.MockVrfProvider` | Devnet only (#638, `docs/architecture/vrf-draws.md`), absent from `sepolia.json`: the stand-in for Cartridge's VRF provider, which the client's `vrfProvider` reads on the devnet (Sepolia and mainnet draw through Cartridge's provider). The script refuses it by name off devnet. It takes no constructor argument and is deployed with salt 1 and no `--unique`, so its address depends only on its class hash: the entry was added with #638 from a `scripts/deploy.sh devnet --unmerged` rehearsal of that PR's sources, and any later regeneration from the same class writes the same entry |
| `test_paved` | Devnet only (P-38), absent from `sepolia.json`. The PAVED each predeployed account other than the deployer received at deploy, in base units (18 decimals): 1,000 PAVED (`1000000000000000000000`) each. It comes from the owner's stake, which is then 200,000 - 1,000 x N PAVED (N accounts; the pool keeps its 800,000 PAVED, which set the launch rate 7.6e31). Total supply stays 1,000,000 PAVED and the deployer holds 0. There is no minting faucet: `PavedToken`'s minter is `Economy` and its admin is cleared. The script refuses this step off devnet. Mainnet is unchanged: 800k to the pool and 200k staked, both owner acts |
| `key_history` | Optional, written by hand (#1230, part 3): `true` makes the Rust indexer read every account's `OwnerAdded` and `OwnerRemoved` with no address from the chain's first block, not `deployed_block` (`docs/architecture/services.md`, I8). For a network whose accounts are the game's; absent (off) on a public network |
| `classes.<Name>` | Class hash of a class that is declared and never deployed, so it has no address. `Lobby` runs `spawn`, `claim`, `sponsor`, `discard` and `surrender` of `Daily` and `Tutorial` by library call (`docs/architecture/native-storage.md`, "Classes"); the client never calls it and has no ABI for it |

Hex strings are `0x`-prefixed and 64 digits for addresses and class hashes, as printed by sncast. ABIs are in
`contracts/abis/<Contract>.json`.

The rows above that name `Daily`, `Tutorial`, `MockUSDC`, `Token` or `Lobby` describe the files written before the fresh
path (F) and Contracts v2 (#1200): `Daily` is `Challenge`, the Faucet replaced `MockUSDC`, and no fresh deployment
holds `Tutorial`, `Token` or `Lobby`. The committed files are those of their deployment, as written then.

## The wiring and the schedules (#1200)

Two files of `set/` are the deployment's data, not a deployment's record (a folder of their own: the client bundles every
`*.json` of this folder as a network's file):

- `set/wiring.json`: the contracts of the set in deploy order (`group`: `core`, or `economy` for the removable economy),
  and one row per address or allow-list one contract holds of another: the setter, its arguments (a contract's name or
  a literal), the view that reads it back (`get`, `get_args`), the felts compared from `at` (`expect`, or
  `expect_all` when the view answers several), the `group` (`core`, `economy`, or `no-economy` for a row only a
  deployment without the economy sets), and `why`. `elsewhere` lists the address setters set outside the table (a
  deploy step of its own, the owner's, a test's), each with its reason. `VrfProvider` stands for the VRF provider of the
  network (the mock on devnet, Cartridge's on Sepolia).
- `set/schedules.json`: the weekly calendar of each kind (`Schedulable`, contracts-v2.md section 9) and the contracts that
  hold a copy of it. The origin and the first period are not in the file: the script sets each from the next week.
- `set/quests.json`: the PvP quests (tasks 19 to 22), defined and listed on `Missions` by the definitions step in both
  deployments, beside the Challenge's catalogue of `FRESH_QUESTS`; each is read back through `Missions.quest_cobbles`.
  Without the economy the step defines none of `FRESH_QUESTS` (their tasks are the Challenge's): the PvP quests are then
  the only ones, what its milestones and its week's credit count.

`scripts/deploy.sh` reads them through `scripts/wiring.py`: after the deploys it reads every row back, sends what is
missing in one multicall, and reads every row back again (it stops on one still missing); then it sets each schedule
that is unset. `python3 -I scripts/wiring.py check` (the CI's build job) holds the files to the ABIs: every row's setter
and view exist with their arity, every address setter of every ABI is in a row or in `elsewhere`, every ABI is a
contract of the table, every contract with `set_schedule` holds a kind. It also checks that the assembly test's copy,
`contracts/src/tests/assembly/wiring.cairo` (`python3 -I scripts/wiring.py cairo`), is up to date: that test deploys
the set from the table and its PvP quests, with and without the economy, and plays the player's loop on it.
`scripts/devnet-loop.sh [--no-economy]` plays that loop on a fresh devnet, deployed by `scripts/deploy.sh devnet
--unmerged`, with real transactions only (see `contracts/README.md`).

`scripts/deploy.sh <devnet|sepolia> --no-economy` deploys the set without `Challenge`, `Collection`, `Economy`,
`PavedToken`, `Vault`, the Faucet and `MockRouter`: the `economy` rows are skipped and the `no-economy` rows set; its
file has no `token` and goes to a temporary path (or `--out`), never to this folder. A Sepolia record keeps the mode it was started in
(`fresh.economy`; an older record is read by its classes): a resume in the other mode stops before anything is sent.

## Regenerate

```bash
starknet-devnet --host 127.0.0.1 --port 5050 --seed 42   # fresh node; note its PID, kill it when done
scripts/deploy.sh devnet
```

`RPC_URL` overrides the node (localhost only). Needs Scarb 2.20.1 and sncast 0.64.0 (the paths under
`~/.asdf/installs` by default; `SCARB_BIN_DIR`, `SNCAST_BIN_DIR` override). The script builds (release profile, the one
sncast declares), declares the classes, deploys the set with salt 1, wires it from `set/wiring.json` and sets the schedules
of `set/schedules.json` (above), defines the quests, Story and Avatar, writes the file, then runs a smoke check and exits
non-zero on any failure. The order and every argument are in the header of `scripts/deploy.sh`, which is the current
description; the list below is the smoke as it was before the fresh path (F), kept for the committed `devnet.json`:

- `Account.set_collection` and `Collection.set_minters(Daily, Tutorial)` checked by read back (E5b), then `owner_of` and the decoded `token_uri` of a finished Daily and a running Tutorial game;
- the test PAVED: each predeployed account other than the deployer holds exactly 1,000 PAVED, the owner's stake in the `Vault` is 200,000 - 1,000 x N, total supply is 1,000,000 PAVED and the deployer holds 0 (P-38);
- `Account.create`, `Daily.entry_price()` read (MockUSDC, 2 USDC per stake unit);
- a paid Daily game at stake 1 (`min_out` from `Economy.quote_swap`, less 1 %): exactly 2 USDC leave the player and
  `Economy` holds nothing after; the game is surrendered and `Economy` records it;
- the Tutorial: `spawn`, one `build` (the Tutorial refuses a discard while the tile has a legal placement),
  `game(id)` read back;
- devnet's time moved to `(D + 2) x 86400`, the paid game settled.

The smoke leaves no trace in the day's figures (P-24): the prize is sponsor-only, a game of score 0 ranks nowhere and
enters no mean, so the day closes with weight 0 and the EMA does not move; the script checks all of it.

`scripts/deploy.sh devnet --unmerged` runs the same on a pull request's sources (the source check is skipped) and
writes the file to a temporary path, never here. The committed file comes from main-equivalent sources only.

## Sepolia (S-1, D-16, P-39)

Starknet Sepolia hosts the public playtests that calibrate E4 (D-16: devnet for tests, Sepolia for playtests; mainnet
stays the owner's act). It runs the devnet economy path (P-39, PM, 2026-10-10: Ekubo's quoter answers 404 on
`SN_SEPOLIA`, and public sources say Ekubo dropped its testnets):

- **Contracts.** As on devnet, less the old mock `Token` and P-38's test PAVED: `MockUSDC`, `PavedToken`, `MockRouter`
  seeded with 800,000 PAVED and 10,000 MockUSDC (5 % fee, the launch rate 7.6e31), `Vault` with the owner's whole
  200,000 PAVED staked before `Economy.set_game`, `Economy`, `set_minter(Economy)` (then `minter() == Economy` and
  `admin() == 0` are checked), `Account`, `Daily`, `Tutorial`, `Collection`. The seed is unchanged (D-13). Deploys use
  `--unique` and a fresh random salt, so the addresses depend on the deployer and no rerun collides.
- **Test USDC: `MockUSDC`'s bounded faucet.** `mint(recipient, amount)` is open to anyone, for at most
  `MINT_CAP_PER_CALL` = 10,000 USDC per call and `MINT_CAP_PER_ADDRESS` = 20,000 USDC per recipient in total
  (`minted(account)` reads what it received; spending it does not reopen the faucet).
  - The pool's 10,000 USDC is not from the faucet. The constructor premints exactly `PREMINT` = 10,000 USDC to the
    account that sends the deploy transaction, outside the caps and not counted in `minted`. It is the only way past
    the caps.
  - Nobody can push the deployer to the faucet's caps before the pool is funded.
  - The smoke takes its 2 USDC from the faucet, unless the deployer already holds them.
  - Sources: `contracts/src/mocks/usdc.cairo`, tests in `contracts/src/tests/economy/usdc.cairo`.
- **The quote path.** `Economy.quote_swap(usdc_in)` (forwarded to `MockRouter.quote`), as on devnet; the client
  sends `min_out` = that quote less its slippage (P-35).
- **The output.** `sepolia.json`, this file's shape (`network` `sepolia`, `rpc_url` `$STARKNET_RPC_URL`, no `Token`,
  no `test_paved`).
- **The smoke leaves test-sized traces, not none** (P-24 holds for the day's figures): the deployer's `Account` name
  `smoke`; one paid Daily game at stake 1 (2 test USDC from the faucet: 1.4 swapped into the pool and burned as
  PAVED, the margin to the `Vault`), surrendered with score 0, so no prize, no leader and no weight in the day's mean,
  and the EMA unchanged (checked); its settlement is left to the keeper from `(D + 2) x 86400`, since Sepolia's time
  cannot move; one Tutorial game; the two games' NFTs, owned by the deployer.

### Run (phase 2, from merged main on the VPS)

`scripts/deploy.sh sepolia` reads three variables, **by name only** (never printed, logged or written):

| Variable | What |
|---|---|
| `STARKNET_ACCOUNT_ADDRESS` | The funded deployer (and owner) account |
| `STARKNET_PRIVATE_KEY` | Its key |
| `STARKNET_RPC_URL` | A Sepolia RPC endpoint (`https://`; it may carry an API key) |

It refuses to start when one is missing, naming it. The procedure is in `docs/programme/OPERATIONS.md`, "Sepolia".

`scripts/deploy.sh sepolia --rehearse` runs the same flow, signer included, on a fresh local `starknet-devnet`
(started as in "Regenerate"), with the node's first predeployed account, the working tree's sources, and the file
written to a temporary path. It unsets the funded account's variables first. Its smoke also settles the paid game.

### Signing on Sepolia (settled: P-40)

sncast 0.64.0 signs only from an accounts file, a keystore or a Ledger, and the key must not be written to a file
(S-1). On `sepolia` and `--rehearse`, every transaction (declare, deploy, invoke, multicall) and every view call of
`deploy.sh` goes through the starknet.js signer in `scripts/signer/` (P-40, option 2 of the S-1 escalation),
installed there with `npm ci`; its README says what it checks and what its sanitiser covers. devnet keeps sncast.

- The three variables are copied into unexported shell variables at the very top of `deploy.sh` (before its
  options are read) and unset, so no child but the signer has them. The signer starts with an environment
  allowlist (PATH, HOME, the three, `SIGNER_NETWORK`, `NODE_OPTIONS` as its heap cap alone), exported in a
  subshell rather than passed in argv, with `--disable-sigusr1`; its output stays in a variable, never a file.
- None of the three values is in a process's arguments, an echo, an error or a file: the signer takes them from
  its environment, `curl` takes the URL and the request (whose params may hold the address) from its config on
  stdin (`-q`: no `~/.curlrc`), the signer's calldata names the deployer `@account`, and comparisons read it on
  stdin. `deploy.sh` prints the URL as `$STARKNET_RPC_URL` and the deployer as `$STARKNET_ACCOUNT_ADDRESS`, and
  a failing signer's message is redacted of all three before it is printed.
- `sepolia.json` records no deployer address (contracts, class hashes, the block, the token). The address is
  public on Sepolia anyway: it sends every transaction and is the `owner()` of Economy, Account, Daily, Tutorial
  and Collection.
- The declared classes are the release build's files (`contracts/target/release/`); each class hash the signer
  declares is checked against `sncast utils class-hash` (no network) for the same contract.
- The pool's approvals and `add_liquidity` are one multicall, the stake's approval and `stake` another.
- `--rehearse` is this path on a local starknet-devnet: `SIGNER_NETWORK=devnet` and the node's first predeployed
  account (public dev key, in the signer's environment only). The signer then also requires the node to answer
  `devnet_getConfig`, so a tunnel to Sepolia on a local port is refused.

## Settlement keeper

A keeper settles each day `D` at `(D + 2) x 86400`, just after the last game of `D` has ended or expired
(`Economy.settle(game_ids)`, open to anyone; the indexer's `GET /v1/tournaments/<D>` lists the unsettled game ids).
A day's prior is the EMA at its first purchase, and day `D` enters the EMA only at its first settlement: settled on
time, day `D` is in the prior of day `D + 2` (economy.md, "Settlement and mint", E-2).

Deployer, owner and smoke player is the first predeployed account of the node, read from the node at run time (its keys are
public dev keys and are never written to a file).

## Stable addresses

With `--seed 42` the predeployed accounts are the same on every run. The class hashes depend only on the
source, and the addresses on the deployer, the class, the salt and the constructor arguments, so a seeded fresh
node gives the **same addresses and block number** on every run, for the same contract sources (measured: two
runs gave identical addresses). Without a seed the accounts, and so the addresses, change per run. A change of a
contract changes its class hash and its address, and the addresses of the contracts deployed after it: regenerate
and commit the file with it.

The node must be fresh. A second run on the same node fails at the first declare or deploy (same classes, same
addresses).
