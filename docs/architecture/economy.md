# Economy (P8, design, ruled by the PM: P-31)

> Removed contracts (#1200): `Setup`, `Daily`, `Tutorial` and `Lobby` no longer exist (`Setup` was split into `Account` and `Missions` (A4, #1182), `Daily` is `Challenge` since D-23, `Tutorial` left in D-21 (the tutorial is off chain), `Lobby`, a class declared and never deployed, left in D-24). Where this document names them, it describes those contracts as they were; the deployed set is `contracts-v2.md`, section 23.

Design of Paved's economy: the paid Daily game in USDC, the PAVED token, the burn, the reward curve with its cliff,
the moving mean, the Vault, the swap and the LP. Documents only: no contract changes in this PR. The prototypes that
gave the measured figures live outside it (section 6, "How it was measured"). The Monte-Carlo script and its
input are committed under `scripts/montecarlo/`.

The owner's decisions (D-10, 2026-10-09, relayed by the PM) are fixed here and not re-opened:

| Fixed by the owner (D-10) | Value |
|---|---|
| Token | "Paved Token", symbol `PAVED`, 18 decimals; initial supply 1,000,000 PAVED (as Nums); **minting restricted to the game**; the supply is read from the token's real `total_supply`, never from a mirror |
| Entry | paid in USDC at Nums' price, **2 USDC per stake unit**; on each purchase **70 % of the price is swapped to PAVED and burned** (Nums' rate) |
| Margin | configurable (Nums: what remains after the burn), **entirely to the Vault's beneficiaries (stakers)**; no team share |
| LP fee | **5 %** (Nums' pool fee) |
| Multiplier | bought as in Glitchbomb: **price = stake x base price**, reward boost linear in the stake; no Nums-style discount |
| Referrals | **5 % of the purchase price**, kept |
| Cliff | below the profitability-shifted mean, **the whole stake is lost** (Nums returns part of it) |

**Nothing is deployed beyond devnet.** Deploying PAVED on a public network, creating the PAVED/USDC pool, funding
the LP and choosing who holds the LP position are **the owner's acts** (reserved list: production networks,
money). This design and its PRs stop at devnet, with a mock router and a mock USDC.

Sources read: `docs/programme/{PLAN,OPERATIONS,DECISIONS,RISKS}.md`;
`docs/architecture/{class-headroom,leaderboard,quests,native-storage,public-interface,indexer}.md`;
`docs/history/p1-removed.md` (removed in #591: `git show 45c8bd05:docs/history/p1-removed.md`); `docs/measures/golden-games.md`; `contracts/src/` (systems `daily`, `lobby`, `tutorial`;
components `hostable`, `payable`, `playable`; `models/{game,tournament}`, `types/mode`, `events`, `constants`,
`tests/golden/full_deck`); Nums (`/home/claude/projects/nums`, commit `4f8f405`, read only: `components/purchase`,
`helpers/rewarder`, `models/config`, `systems/{setup,token,vault,treasury}`, `components/{playable,rewardable}`,
`dojo_mainnet.toml`, the docs pages on the token); Glitchbomb (`/home/claude/projects/glitchbomb`, read only:
`components/purchase`, `helpers/rewarder`, `models/{config,game}`, `systems/{setup,play,token}`,
`dojo_mainnet.toml`, `docs/pages/game-rules/rewards.mdx`, `docs/pages/referral-program.mdx`). The referral split of
both games lives in Cartridge's `arcade` bundle component (pinned there at `cartridge-gg/arcade` rev `fc2e81c`); it was
read from a local checkout that may differ from that revision.

## Rulings (P-31, 2026-10-09)

The project manager ruled every open point of this design on 2026-10-09 (P-31). Each one below is **DECIDED**; the
sections that follow give the reasons and the figures.

| # | Point | DECIDED (P-31, 2026-10-09) | What would reverse it |
|---|---|---|---|
| 1 | Referral | The 5 % comes from the **margin**; the 70 % burn holds on every purchase (section 1) | The PM rules the burn |
| 2 | Curve | As proposed: `sigma = 0`, `rho = 0.9` (`c = 1.222` on the D-18 sample, 1.813 before it), `H = 5`, `T = 1,000,000`, Nums' supply factor; Glitchbomb's boost `1 + k/100` **kept** (the owner asked for it, D-10) (section 2) | E4's recalibration on real games, or the PM |
| 3 | Mean | Weighted EMA: weight = stake, min score 100, max weight 1,000; 4x clamp; a push's weight capped at the max weight; no admin setter (section 2) | The PM |
| 4 | Settlement | **Option B**: after the day, against the day's mean blended with the EMA; option A stays documented as the fallback (section 1) | The owner wants the payout at game over (then option A) |
| 5 | Contracts | As proposed (section 6): `Economy`, `PavedToken` (minted by the game only, the real `total_supply`), a simple no-owner staking `Vault`, Ekubo interfaces declared locally, `MockRouter` and `MockUSDC` on devnet and Sepolia (P-39; refused by name on mainnet), `Lobby` makes the calls. Entries no longer feed the daily top-3 prize, which is **sponsor-only**. **OpenZeppelin for `PavedToken`: yes, a published version pinned exactly** | The PM |
| 6 | Class headroom | `Daily` +183 felts (72,607, 88.6 %) with the move code unchanged: **OK under P-27** (section 6) | Any further growth of `Daily` goes back to the PM |
| 7 | NFTs | As proposed (section 9): soulbound `Collection`, mint at spawn from `Lobby`, JSON `token_uri`, transfers revert; spawn +838k (Daily) / +845k (Tutorial) **accepted**; wallet display checked at the first public deploy | The owner (D-11b) |
| 8 | PR plan | E1 to E5 (section 8), with the security and economy audits | The PM |

**The owner's answers** (2026-10-09) to the two questions P-31 recorded:

- **The structural house edge: accepted (D-12).** D-10's numbers (70 % burn, 5 % pool fee) give players back about
  63 % of what they pay in the long run, a house edge of about **37 %** (`1 - 0.7 x 0.95^2`, measured 36.6 % to
  36.7 %, section 3). The curve parameters do not change it. Only the burn share or the fee does. D-10's numbers
  stand.
- **The predictable seed with paid games: kept for now (D-13).** Replaying the day's best known line pays 1.08x to
  1.09x since D-18 (1.31x to 1.36x before it; section 3, E-1). The owner keeps the predictable daily seed, paid games included. A VRF may come back
  later, so E3 still puts the seed behind the `SeedSource` interface (section 8, "Seed source"). With it, a VRF or a
  seed revealed after the purchase can replace the daily seed without touching the move code.

D-13 lifts the seed gate on paid games leaving devnet. The other gates stay: see "Gates before a real-money game on
mainnet" in section 8.

## Summary

- **Where the money goes.** For a purchase of stake `k`, the price is `P = 2k` USDC.
  - The burn share, `burn_bps` of the price (7,368 by default since P-56; 70 % (`0.7 P`) is the figure this text was written at), is swapped to PAVED through Ekubo and burned.
  - The rest goes to the Vault: since P-56 its part is `10,000 - burn_bps` (26.32 % by default; this text was written at 70 / 30), it reaches the Vault as PAVED, and a referrer's `referral_bps` (5 %) comes out of it.
    **DECIDED (P-31): the referral comes out of the margin**, so the 70 % burn of D-10 holds on every purchase.
  - The pool keeps its 5 % fee on the swapped USDC.
  - At settlement the game **mints** PAVED to the player: `R x h(score / mean)`. Here `R` is the PAVED burned for
    that game, times the stake boost `1 + k/100` (Glitchbomb), times Nums' supply factor `F = 2 - S/T`.
- **The curve.** `h` is 0 below the threshold `(1 + sigma) x mean`, where the whole stake is lost. Above it, `h` is
  linear in the score, `c x score / threshold`, capped at `H`.
  - DECIDED (P-31): `sigma = 0`, so the threshold is the mean.
  - `c` is calibrated so that `E[h] = rho = 0.9` on the score sample. That gives `c = 1.222` on the sample resampled under D-18 (1.813 before; section 3).
  - DECIDED (P-31): cap `H = 5`, `T = 1,000,000`, and Glitchbomb's boost `1 + k/100` kept.
- **The mean.** Nums' weighted mean: weight = stake, scores under 100 left out, cumulative up to a weight of 1,000,
  then an EMA. Two additions: a clamp at 4x the mean, and the initial mean taken from the calibration.
  - **DECIDED (P-31), option B: each game is settled against the mean of its own day**, blended with the EMA as a
    prior of weight 100. Settlement is one permissionless transaction once the day is over. The reason: every player
    of a day plays the same deck, and the day's deck moves the mean score by **21 to 31 %** from one day to the next
    (measured).
  - The fallback (option A, Nums) freezes the EMA at the purchase and mints at game over. It is simpler, but on
    hard days many lose: up to 73 % of the games of a day at p90 in the base run since D-18 (up to 100 % before it).
- **What the Monte-Carlo shows.** It ran on 205 whole Daily games played by bots on the contracts. Real players
  are not in it: these are the limits of the sample.
  - **In steady state the supply factor drives the mint to equal the burn**: mint / burn is 1.00 in the base runs (0.97 to 1.02 across the runs, the 500k target apart). The house
    edge is then structural: `1 - 0.7 x 0.95^2 = 36.8 %` (30 % margin, plus the pool fee on the buy and on the
    player's sale), measured 36.6 % (option B) and 36.7 % (option A).
  - Of `sigma`, `rho` and `H`, none moves the edge. They only decide **who** loses and where the supply settles:
    `S* = T (2 - 1/rho_eff)`.
- **Contracts.** The paying logic lives in its own contracts: `PavedToken`, `Economy` (purchase split, swap, burn,
  terms, mean, settlement, mint) and `Vault` (stake PAVED, earn USDC; **simpler than Nums' ERC4626**; DECIDED, P-31).
  - Devnet only: `MockUSDC` and `MockRouter`.
  - `Lobby` gains a few lines: one `transferFrom` and one call to `Economy` at spawn, one call at game over.
  - **`Daily` grows by 183 CASM felts** (measured on a prototype): the three new arguments of `spawn` and the game id
    passed to `Lobby.report`. It goes from 72,424 to 72,607 (88.6 % of the cap), and nothing in the move code
    changes. That growth is accepted under P-27 (P-31).
- **Games as NFTs** (D-11, amended D-11b: every game NFT is soulbound). There is a separate `Collection`
  contract. It mints the game's token to the player at spawn, from `Lobby`, and serves on-chain JSON metadata. It
  refuses every transfer and approval. Measured on a prototype:
  - `Daily` and `Tutorial` are unchanged to the felt, and so is the gas of every move (a0 to l);
  - a spawn costs **+837,910 L2 gas** (Daily, +2.0 %) and +844,700 (Tutorial, +18.5 %);
  - `Collection` is 13,070 CASM felts (16 %).

  The player, the leaderboard, the quests and "my games" are unchanged. The indexer reads only the mints. Section 9.
- **The predictable daily seed makes a paid Daily exploitable.** The owner keeps it for now (D-13, 2026-10-09).
  Reversed by D-23: a Challenge game's seed is Poseidon(0, the Challenge contract's address, game id), from its token
  id (`TokenSeed`), so every game has its own deck, and each deployment its own decks. What follows is the record of D-13.
  - The day's deck is public, so a player can find the day's best line offline and replay it at stake 10.
  - Measured in the simulation: such "replayers" get back 1.08x to 1.09x of what they pay (1.31x to 1.36x before D-18),
    while everyone else drops by a fifth to a quarter (0.75 and 0.60 against 1.01 and 0.76, option B, 10 % of the games).
  - The seed stays behind `SeedSource` (E3), so that a VRF can replace it later.

## 1. The flows of one paid game

### Units

| Quantity | Unit on chain | Notes |
|---|---|---|
| USDC amounts | base units, 6 decimals (`1 USDC = 1_000_000`) | Starknet USDC; on devnet a `MockUSDC` with 6 decimals |
| PAVED amounts | base units, 18 decimals | `PavedToken` |
| Shares and rates | basis points (`bps`, `10_000 = 100 %`) | as `#181`'s split |
| Scores | points (`u32`), as `Game.score` | |
| Mean | points x 1,000 (`u64`), as Nums' `EMA_SCORE_PRECISION` | |
| Stake `k` | `u8`, 1 to 10 | Glitchbomb's 10 bundles |

Constants: base price `p0 = 2_000_000` (2 USDC, the `Mode::Daily` price, which replaces today's 1e18 test token
price); `BURN_BPS = 7_000` (configurable, section 6); `REFERRAL_BPS = 500`; Ekubo fee `0.05 x 2^128`. Since P-56 the
referral is the owner-set `referral_bps` and `burn_bps` is 7,368 by default (section 4, "As built: V1b").

### Purchase (`Daily.spawn(stake, referrer, min_out)`)

The player approves `Daily` for `P` USDC, then calls `spawn`. `Daily` runs `Lobby.spawn` by library call (as today), which:

1. spawns the game (`HostableComponent.spawn`, unchanged, except that the entry no longer feeds the tournament's
   prize: section 6);
2. pulls `P = k x p0` USDC from the player straight to `Economy` (`transferFrom(player, Economy, P)`, made by
   `Daily`, so the approval target stays `Daily`);
3. calls `Economy.purchase(game_id, player, day, k, P, referrer, min_out)`. Only `Daily` may call it.

`Economy.purchase`, in one transaction:

| Step | Formula | Goes to |
|---|---|---|
| Referral | `ref = P x referral_bps / 10_000` (500 by default) if `referrer` is not in the excluded set (zero, the payer, the Vault, the router, `Economy`, the game; section 1, "The referral rule since P-58"), else 0 | the referrer, in USDC |
| Burn share | `q = P x burn_bps / 10_000` (`burn_bps` 7,368 by default since P-56; as written at `BURN_BPS = 7_000`: `q = 0.7 P`) | the Ekubo router, swapped USDC -> PAVED |
| LP fee | `0.05 q`, taken by the pool from the input | the pool's liquidity (the LP position holder: the owner's act) |
| PAVED bought | `b`, the router's output, at least `min_out` (`clear_minimum(PAVED, min_out)`): about `0.95 q / price` minus price impact | `Economy`, then **burned** (`PavedToken.burn(b)`) |
| Margin | `m = P - q - ref` (the Vault's part, `10,000 - burn_bps`, less the referral; as written at 70 / 30: 30 %, or 25 % with a referrer) | swapped with `q` in the one swap since P-56; its PAVED goes to the `Vault` as PAVED, not as USDC |
| Supply | `S = PavedToken.total_supply()`, read **after** the burn | |
| Supply factor | `F = clamp((2T - S) x 10_000 / T, 0, 20_000)` bps (Nums) | |
| Reference reward | `R = b' x (10_000 + 100 k) / 10_000 x F / 10_000`, with `b' = min(b, q x rate x 1.10)` (price guard, section 5) | stored with the game |

`Economy` holds no balance after a purchase: every USDC and PAVED unit that came in left in the same transaction
(tested; the whole balances leave). Nothing can accrue there for anyone to take.

### Game over

The three ways a Daily game ends already pass through `Lobby`: `discard` and `surrender` run there, and a `build`
that ends the game calls `Lobby.report`. `Lobby` calls `Economy.record(game_id, score)`.

**A paid game expires 24 h after its purchase (P-34, PM, 2026-10-09; Nums' expiry).** The terms store the purchase
time.
- A `record` before `purchase_time + 86400` stores the score. If `score >= MIN_SCORE`, the game also enters the
  accumulator of its **purchase** day (`sum k x min(score, 4 x prior)`, `sum k`), even when it ends after
  midnight.
- A `record` at or after `purchase_time + 86400` records the game as **expired**: its reward is 0 (the stake is
  lost), and its score enters no mean.

The leaderboard keeps its own rule (`end_in_tournament`). The economy no longer depends on it, and `record` has no
`in_day` argument (P-34).

`Lobby.report` today carries only the tally, so the game id is added as an argument (one felt in `Daily.build`,
measured: +1 CASM felt). A game that never ends is never settled: its stake is lost, and its burn has already
happened.

### Settlement and mint

**Option B (DECIDED, P-31).** Day `D` settles only once every game of `D` has ended or expired (P-34). The last
purchase of `D` expires before `(D + 2) x 86400`, the end of `D + 1`. From that time, anyone calls
`Economy.settle(game_ids)`, and an earlier call reverts. For each game that is recorded and not yet settled:

1. On the day's first settlement, its mean is fixed:
   `mean_d = (W_p x prior_d + sum k x s') / (W_p + sum k)`.
   - `prior_d` is the EMA as of the day's first purchase, stored then.
   - `W_p = 100`.
   - The day is folded into the EMA once, as one push of `(sum k x s' / sum k, sum k)`.
2. `payout = R x h(score / mean_d)` (section 2), or 0 for an expired game.
3. If it is non-zero, it is minted: `PavedToken.mint(player, payout)`. Only `Economy` is a minter.
4. `Settled` is emitted.

The indexer, a keeper or the client can batch every game of a day. The player's own claim is the fallback. A
keeper should settle each day `D` just after `(D + 2) x 86400`: a day's prior is the EMA at its first purchase, and
day `D` enters the EMA only at its first settlement. So day `D + 2`'s prior includes day `D` only if `D` was
settled before `D + 2`'s first purchase. Day `D + 1`'s prior never includes day `D`, since `D + 1` starts before
`D` can close (E-2).

`day()` hides only a day's aggregate (sum, weight, mean) until the day closes: it returns them as 0 until then
(P-34, as amended by P-34b). **Every input of the open day's mean is public**, so anyone can compute that mean
exactly before the close:
- the stake and purchase time of each game (`Purchased`, `terms(game_id)`);
- each score, and whether the game expired (`Recorded`, `terms(game_id)`);
- the day's prior (`day()`).

The prior, the running EMA and `quote`'s mean and threshold stay visible.

**Option A (fallback, Nums).** `purchase` also freezes `mean` (the EMA at that moment) into the game's terms.
`record` computes the payout against it, mints at once, and pushes the score into the EMA. There is no settle
transaction and no day state, but the closing move pays the mint.

### Where the referral 5 % comes from

| | From the margin (DECIDED, P-31) | From the burn |
|---|---|---|
| Burn of a referred purchase | 70 % (D-10 holds on every purchase) | 65 % |
| Vault income of a referred purchase | 25 % instead of 30 % (stakers' yield -16.7 % on that purchase) | 30 % |
| Reward of a referred game | the same as any game: `R` follows the 70 % burn | 7.1 % lower (`R` follows a 65 % burn) |
| Self-referral (a second address) | a 5 % rebate taken from the stakers | about neutral for the player: +5 % in USDC, -4.5 % of expected reward value (`0.05 x 0.95^2`) |
| Calibration | one curve for every game | the same curve, a smaller `R` |
| Nums, Glitchbomb | the same (the bundle pays the referrer before the game gets the funds) | |

The margin was recommended and is DECIDED (P-31). It keeps D-10's "70 % of the price swapped and burned on each purchase" to the
letter, the reward of a game does not depend on who referred it, and it is what Nums and Glitchbomb do. Its cost is
on the stakers: 5 points of price on every referred purchase. A player who refers themself from a second address
takes those 5 points. A referrer must be a non-zero address other than the payer and the protocol addresses (the full set
is in "The referral rule since P-58" below), which stops the trivial case only.

**The referral rule since D-25 E (economy lens of P-52 (6)).** Before step E the referrer had to be "a registered Paved
player (`Account`) other than the payer". `Account` left the systems and a player is the wallet address, so the rule
is now **"a non-zero address other than the payer"** (`Challenge::purchase`, `systems/challenge.cairo`), and other than the
two protocol addresses `Challenge` knows, `Economy` (from `Setup.wiring()`) and `Challenge` itself (economy note N2 of #350):
paid to `Economy`, the 5 % would be swept back into the margin and `Purchased` would report it twice (as `referral`
and inside `margin`); paid to `Challenge`, it would be stranded (nothing in `Challenge` transfers USDC out). Step E left the
`Vault` allowed on the premise that a referral paid to it is counted once (`referral` 5 % plus `margin` 25 %: the Vault holds
30 %); **that premise is gone, and so is the allowance (P-58, below)**: since P-56 the margin reaches the Vault as PAVED,
and USDC sent to the Vault is stranded (`vault.cairo`). Any other address that cannot spend (another contract) is like any
address the payer names: the 5 % leaves the margin, at the stakers' cost, as for self-referral (E-6). The rest is unchanged:
a zero referrer or the payer as referrer is ignored, the spawn goes on with no referral (the payer pays `P` and the
Vault's part is whole: 30 % at the time of step E, `10,000 - burn_bps` since P-56), and `Economy.purchase` has its own checks, which since P-58 also exclude the Vault, the router, `Economy` and the game (see "The referral rule since P-58"). The rule's strength is
unchanged: registration was permissionless (`Account.create` by any caller, once per address), so it never kept a second
wallet of the payer out; self-referral through a second address costs the stakers 5 points of price, as above (E-6).
What changes is that a referrer need not have played or registered: any address the payer names (but the protocol
addresses above) is paid 5 %. Tests, besides `test_economy_protocol_address_referrer_is_no_referral` and
`test_cold_paths_spawn_ignores_a_protocol_address_as_referrer` for the protocol addresses:
`tests::e2e::economy::test_economy_referrer_is_any_address_but_the_payer` (an address that plays and one that never
did are paid; the payer and zero are not) and the three `tests::e2e::cold_paths::test_cold_paths_spawn_*referr*` tests
(what `Economy.purchase` receives).

**The referral rule since P-58 (PM ruling of 2026-10-14 on `docs/measures/coverage.md`, finding 2).** A referral is paid
to none of these; it is ignored, `Purchased.referrer` and `referral` read 0, and the 5 % stays in the Vault's part, as for
a self-referral:

| Excluded referrer | Where it is checked | Why |
|---|---|---|
| zero | `Challenge.purchase` and `Economy.purchase` | no referrer |
| the payer | both | self-referral through the same wallet |
| `Economy` | both (`Challenge` reads it from `Setup.wiring()`; `Economy` knows itself) | the 5 % would be swept into the margin and counted twice |
| `Challenge` (the game: the one address `Economy.set_game` accepts) | both | the 5 % would be stranded |
| the Vault (`Economy.vault`) | `Economy.purchase` | since P-56 the margin reaches the Vault as PAVED, and USDC sent to it is stranded |
| the router (`Economy.router`, read on each purchase) | `Economy.purchase` | `clear(usdc)` brings the USDC back to `Economy`, where it joins the next margin: counted as a referral and again in a margin |

`Economy` reads the Vault and the router when the purchase runs, so `set_router(new)` moves the exclusion with it: the new
router is excluded and the old one is a plain address, paid like any other (`test_set_router_moves_the_excluded_router`).
`Challenge` does not check the Vault and the router (reading them from `Economy` would cost a call per referred spawn), so
`Economy` is the rule's owner; `Challenge`'s two extra checks are kept as they were. Tests:
`tests::economy::hardening::test_referrals_to_the_protocol_pay_nothing_and_change_nothing` (the Vault, the router,
`Economy`, the game and the payer: the `Purchased` data, the Vault's PAVED and the supply are those of a purchase with no
referrer, and the referrer gains no USDC) and `test_referral_to_an_outsider_is_paid` (the control).

**The swap's PAVED leg (P-58, finding 1).** `Economy.swap` refuses a router whose PAVED leg is not paid out to `Economy`
(`'Economy: wrong delta'`, the rule of `quote_swap`): on a `Delta`, a leg with `sign: true` is paid by the pool to the
caller, so the PAVED leg must be `sign: true` (a zero magnitude passes). The check runs before `min_out` and before the
PAVED bought is used, so a router that answers a PAVED leg paid in cannot make `R` and the rate follow PAVED never
received, and PAVED donated to `Economy` cannot stand in for it. A zero PAVED leg is a case of the double only: the real
`MockRouter` reverts on a zero output, and Ekubo's does not answer one for a full fill. With a router that did report a full
fill and a zero PAVED leg, the router has by its own delta taken the USDC, so nothing comes back to `Economy`: nothing
comes from the swap to burn or to give the Vault; what is burned is the whole PAVED balance of `Economy` after `clear_minimum(paved, min_out)`,
which also pulls the PAVED left on the router (so PAVED donated to `Economy` or left on the router is burned, and no more), nothing goes to the Vault, `R` is 0, and the purchase is still sold. (The
test's double returns the legs without moving tokens, so there the price stays on `Economy` as USDC and joins the next
margin; that is the double's, not a router's.) The sign check holds against an honest router: a router the owner set that
misreports its own `Delta` is outside what `Economy` can check, which is the trust in `set_router` that `upgrade-owner.md`
states (section 1, `Economy.set_router`). Tests: `test_purchase_refuses_a_paved_leg_paid_in` (with PAVED donated to
`Economy`), `..._without_a_donation`, `test_purchase_with_a_zero_paved_leg_buys_nothing` and
`test_purchase_through_the_router_is_unchanged`.

Taking the referral from the burn would make self-referral pointless and keep the stakers whole, but it changes the
burn rate D-10 fixed. **DECIDED (P-31, 2026-10-09): the margin.**

### The money path of a purchase and a sale (cobbles v1, part 2, P-61)

Since cobbles v1, part 2 (`docs/architecture/cobbles-v1.md`, 2.3), `Economy` has a second caller of the same money path: the
seller, `Setup`, which sells cobble packs. The owner's answer (2026-10-15) is that a pack's revenue takes exactly a game's split,
with its referral, as the game path itself and not a configurable default. So everything of `purchase` that moves money is one
internal function, `pay`, which `purchase` and `sell` both call:

1. the price is on `Economy` (`'Economy: price not paid'` otherwise);
2. the referral rule above, which now also ignores the seller; the referral (`referral_bps` of the price, out of the Vault's
   part) paid in USDC;
3. one swap of the whole USDC balance, filled whole and at least `min_out`;
4. the margin's PAVED to the Vault, with no share minted, and the burn of the rest;
5. the guard's rate, at most once per block (decision 4 of the design: a sale moves it as a game's purchase does).

`purchase` keeps what belongs to a game: its checks (the game, the stake and its price, the day, the player, a new game), the
player per game and the day's prior before `pay`, then `R` (the burn's PAVED at the guard's rate before this purchase, the stake
boost, the supply factor after the burn) and the terms after it. `sell(player, price, referrer, min_out)`, the seller only
(`set_seller`, the owner, once), writes none of these: no terms, no player per game, nothing in a day, no move of the mean. It
emits `Sold` (`Purchased`'s fields less the game's) and returns the referrer that counted. A change of `configure` moves both
splits together. Tested in `contracts/src/tests/economy/sell.cairo` (A9: one price split identically by both) and
`contracts/src/tests/e2e/cobbles_packs.cairo`.

## 2. The reward curve, the supply factor, the stake and the mean

### The curve with its cliff

With `x = score / mean`:

```
h(x) = 0                                  if x < 1 + sigma        (the whole stake is lost)
h(x) = min(c x x / (1 + sigma), H)        otherwise
payout = R x h(x)                          (PAVED base units)
```

- `sigma` (bps on chain) is the **profitability shift** of the threshold: the cliff is at `(1 + sigma) x mean`.
- `c` is the slope. At the threshold the player gets `c x R`, and at twice the threshold `2c x R`.
- `H` caps the reward of one game at `H x R`, which bounds the mint per game whatever the score. The cap is a safety
  net and rarely binds: the 99th percentile of `h` is about 2.5 on the sample (0.0 % of the games reach the cap of 5).

On chain, with integers: `threshold = mean x (10_000 + sigma_bps) / 10_000 / 1_000` (points, rounded down);
`payout = min(R x c_bps x score / (threshold x 10_000), R x H)`; 0 if `score < threshold`. `R` fits in a `u128`
(1e6 PAVED is 1e24 base units). The product `R x c_bps x score` is computed in `u256`.

The linear shape is a choice. Nums' curve is convex for an 18-slot game. Paved's scores are sums of closed
structures, already spread out (section 3). A convex curve on top would put most of the mint into a few games and
hurt the median player, whose return is already 0 below the mean. It would also make `E[h]` depend on the tail of
the distribution, which is where the sample is thinnest. Nums' Jensen trap applies too: its curve mints about 1.6x
the burn at the mean on its own legacy distribution.

### What "profitability-shifted" means here

D-10 asks for a threshold shifted from the mean by profitability. The Monte-Carlo shows that **the house's
profitability does not depend on the shift**. In steady state the supply factor brings the mint back to the burn,
and the player's expected return is `burn x (1 - fee)^2 = 0.7 x 0.95^2 = 63.2 %` of the price, whatever `sigma`,
`c` or `H` are (section 3). The shift decides how many games lose everything, and `c` how much the others get.
Values, DECIDED (P-31, 2026-10-09):

- `sigma = 0`: the threshold is the mean. 47 % of the sampled games are below it. Negative shifts (a
  threshold under the mean) lose fewer games and pay them less; positive shifts the reverse. Table in section 3.
- `rho = E[h] = 0.9` on the sample, which gives `c = 1.222`. `rho` sets where the supply settles, not the edge:
  `S* = T x (2 - 1/rho_eff)`, with `rho_eff = rho x E[k(1+k/100)] / E[k]`. That is about 947,000 in the limit (`rho_eff` = 0.95; 987,000 after the simulated year) with the stake
  mix of the simulation, a mild deflation from the initial 1,000,000.
- `H = 5`.

### The supply factor (Nums, #181's curve)

`F = (2T - S) / T`, clamped to `[0, 2]`, in bps:

- 2x when the supply is 0;
- 1x at the target `T`;
- 0 at `2T` and above.

`S` is `PavedToken.total_supply()` read at the purchase after the burn. `F` is frozen into `R`, so a game keeps the
terms it was bought under (#181's "multiplier fixed at spawn"). DECIDED (P-31): `T = 1,000,000 PAVED`, the initial supply,
as in Nums.

This is the only feedback that holds the token supply. The simulation keeps it bounded in every scenario. A target
of 500k shows what a lower target does: the supply settles near 470k and the price climbs faster.

### The stake (Glitchbomb)

`P = k x 2 USDC` for `k` in 1..10, fixed at the purchase, with no discount. The reward is linear in the stake twice
over:

- through the burn: `k` units of price buy about `k` times the PAVED;
- through Glitchbomb's boost `1 + k/100` on `R`, which its own docs give as "tier 3 plays at 3.09x, tier 10 at 11x".

Glitchbomb computes the boost as `burn x price / base_price / 100` (`components/purchase.cairo:240-247`). That is the
same thing when `price / base_price = k` exactly, which holds here since there is no discount.

Glitchbomb's README describes a discounted price. Its code has none, and D-10 says no discount.

The boost adds up to 10 % to the mint of a stake-10 game. The supply factor absorbs it, at a slightly higher
equilibrium supply. **DECIDED (P-31): the boost is kept**, as the owner asked (D-10). Removing it later is one
constant, no other change.

### The mean (Nums' weighted EMA)

| Parameter | Nums | DECIDED (P-31) | Why |
|---|---|---|---|
| Weight of a game | `multiplier / 1e6`, truncated (a paid game under 1x counts 0) | the stake `k` (1 to 10) | the same intent, without the truncation |
| Initial mean | 10 (mainnet) | the calibration mean of the sample, 3,980 points (3,353 before D-18), set at deploy | an initial mean far off only costs the first days (the cumulative phase converges) |
| Initial weight | 100 | 100 | |
| Max weight | 1,000 | 1,000 | an EMA step of `k / 1,000` |
| Min score | 5 | 100 | a game abandoned or surrendered at 0 does not pull the mean down |
| Clamp | none | a score enters at most as `4 x mean` | one outlier (a bot, a bug) cannot move the mean by more than `4k/1,000` |
| Min time between updates | 1 s, but `last_updated` is never written (a Nums bug) | none | every update is paid for; a time guard adds nothing |
| Admin override | `set_average_score` | none | a setter on the mean is a lever on every payout |

Update, as Nums (`models/config.cairo:257-287`):

- While the total weight `W < 1,000`: `sum += s x w'` and `W += w'`, with `w' = min(w, 1,000 - W)`.
- Then: `sum += w x s - w x sum / W`, with `w` capped at the max weight (a step never weighs more than the whole
  mean; option B pushes a whole day at once, which can weigh more than 1,000, and without the cap the EMA diverges:
  the Monte-Carlo found it).
- The mean is `sum / W`, stored x 1,000.

In option B the EMA moves once per day, by the day's own mean with the day's weight. It is the prior for the next
day, and the mean in option A.

## 3. Calibration: the Monte-Carlo

### The sample

**What it is.** 205 whole Daily games (38 tiles, real draws, real placements), played on the contracts by bots:

| Bot | What it does |
|---|---|
| greedy | the bot of the full-deck golden (P5-6): the legal position with the most neighbours |
| noisy | the same, but a random choice among the positions with the most neighbours (two seeds a day) |
| novice | a random legal position |
| bare | greedy again (5 games, a check: it plays the same game as greedy, so the same score on the same day) |

The days are 11 to 60, each a different deck.

**Resampled under D-18 (2026-10-13).** The first sample (2026-10-09) was played with characters. D-18 removed them: every
structure now scores when it closes, so the scores moved (the full-deck golden went from 3,554 to 5,121) and so did the
calibration. The same 205 games were played again, same days, same strategy ids, same seeds, by the sampler with its
characters taken out. The strategies that differed only by characters now play the same game: 2 is 0 (greedy) and
3 is 1 (random legal; 3 had no game in the sample). The `noisy` games (4) keep their random ties. Strategy 1 no longer
draws the coin that chose whether to try a character, so its random stream is the placement's alone: its moves are not those of the
first sample, only its decks are. The old figures are quoted next to the new ones below.

**How it was played.** A test kept out of the package (`scripts/montecarlo/sampler.cairo`, a copy of the
`test_full_deck_generate` bot with these strategies) plays one game per `snforge` run, as `OPERATIONS.md` requires
for game generation. To run it, copy it to `contracts/src/tests/golden/sampler.cairo`, add `pub mod sampler;` to
`contracts/src/tests/golden.cairo`, make `edge_table`, `edge`, `key` and `fits` of `golden/full_deck.cairo` public
(`pub fn`; none of these edits is committed), then, one game per run, from `contracts/`:
`DAY=11 STRATEGY=0 SEED=0 snforge test --ignored test_sampler --max-n-steps 200000000`. The run reads the day, the
strategy and the seed from the environment and prints a `SAMPLE` line with the score. The greedy bot on day 10
(`DAY=10 STRATEGY=0 SEED=0`) reproduces the golden's 5,121 exactly (3,554 before D-18), which validates the harness.
Since D-23 (`Challenge`, a seed per token id) the sampler's names are renamed with no logic change, and its
`systems.challenge.spawn` draws the deck of game 1 on every day: to replay a day's deck, swap that spawn for
`golden::harness::spawn_on_the_day_seed` (as its header says; also an uncommitted edit).

First sample: each run measured 13 to 40 s and 4.6 to 5.0 GB peak RSS (205 runs, none failed) on the VPS (scarb 2.20.1,
snforge 0.64.0, `RAYON_NUM_THREADS=1`, `prlimit --as=8589934592`, `--max-n-steps 200000000`). Resample (2026-10-13): 205
runs, none failed, 2,629 s in all (12.8 s a run), 3.55 to 3.62 GiB peak RSS per run (3,717,596 to 3,798,188 kB, `/usr/bin/time`,
largest process of the run), under `prlimit --as=16106127360` and `--max-threads 2`; the one test build, before the first game,
peaked at 6.59 GB RSS.

The output is `scripts/montecarlo/scores.csv`.

**Its limits.** Say them before the figures:

- The players are bots, not people. The three kinds bracket a skill range (novice to greedy) but no human
  distribution. Real players may plan ahead, which none of the bots do.
- The goldens are not in the sample, except the full-deck one (5,121, reproduced). The other goldens are cut decks
  (5 to 11 tiles) with forced plans, and their scores say nothing about a whole game.
- No devnet games were played. The bots run the same contract code on snforge, which is what devnet would run, at
  a fraction of the cost.
- The sample is too small for the tail. With 205 games, the 99th percentile of the score rests on a handful of
  games, hence the cap `H`.
- The model has no outside trader. Every player sells their whole reward at once, and nobody else trades the pool,
  so the pool price drifts up (`price end / start` in the tables). This shows the buy pressure; it is not a forecast.
- Players are modelled as sequential and independent; a real day's games overlap.

**The calibration must be redone on real games before any non-local deploy.** The first devnet or testnet players
give the distribution, and `c`, `sigma` and `mean0` are re-derived with the same script (PR E4, section 8).

### Script and output

`python3 -I scripts/montecarlo/sim.py` (standard library only, fixed seeds, about 25 s; two runs give the same output byte for byte). It prints the tables
below; `scripts/montecarlo/output.md` is its committed output for the sample.

What it models, per game:

- the purchase: stake drawn from the stake mix, referral with probability 0.5;
- the swap of `0.7 P` in a constant-product pool (initial 800,000 PAVED and 10,000 USDC, Nums' launch LP) with a
  5 % fee on the input;
- the burn, and the supply factor read after it;
- the game: a score drawn from the bot of that kind, on a day drawn from the sample;
- the reward minted and sold back to the pool;
- the mean (option A or B).

Each run is 365 days of 200 games. Population: 25 % greedy, 50 % noisy, 25 % novice. Stake mix: `P(k)` proportional
to `1/k`.

### Results

From `scripts/montecarlo/output.md` (the full output, every run of both options).

**The sample.**

| Bot | Games | Mean | Median | Min | Max | Zero scores |
|---|---:|---:|---:|---:|---:|---:|
| greedy | 50 | 5,176 | 4,820 | 1,518 | 9,117 | 0 |
| noisy | 100 | 4,670 | 4,694 | 900 | 8,599 | 0 |
| novice | 50 | 1,405 | 1,257 | 209 | 4,343 | 0 |
| bare (greedy again) | 5 | 4,248 | 4,327 | 3,305 | 4,980 | 0 |

Before D-18 (first sample): greedy 3,640 mean, median 3,446, max 8,074, 2 zero scores; noisy 2,965, 2,443, 9,062, 14
zero scores; novice 287, 0, 1,755, 37 zero scores; bare (no character) 0 in all five games.

The day effect: the mean of the greedy bot's day is 5,176 with a standard deviation of 1,604 over 50 days (31 %); for
the noisy bot, 4,670 and 1,003 (21 %). It was 55 % and 50 % before D-18. The deck of the day still moves a bot's mean by a fifth to a third.

**Calibration** (`E[h] = rho` on the population 25 % greedy, 50 % noisy, 25 % novice; mean as the contract tracks it,
scores under 100 left out: 3,980, 3,353 before D-18; cap 5):

| sigma | games below the threshold | `c` for rho 0.8 | rho 0.9 | rho 1.0 |
|---:|---:|---:|---:|---:|
| -0.3 | 28 % | 0.618 | 0.695 | 0.772 |
| -0.2 | 32 % | 0.737 | 0.829 | 0.921 |
| -0.1 | 39 % | 0.885 | 0.995 | 1.106 |
| 0 | 47 % | 1.087 | **1.222** | 1.358 |
| +0.1 | 55 % | 1.339 | 1.506 | 1.674 |
| +0.2 | 65 % | 1.791 | 2.015 | 2.239 |
| +0.3 | 73 % | 2.384 | 2.682 | 2.984 |

At the decided point (`sigma` 0, `rho` 0.9, `c` 1.222), `h` has median 1.27, p90 2.03, p99 2.54, and no game of the
sample reaches the cap (0.0 %). Before D-18, at `c` 1.813: median 0, p90 3.16, p99 4.60, 0.0 % at the cap. At this point 47 %
of the sampled games (69 % before D-18) are below the threshold, so the median game is above it.

**Adopted (P-46, PM, 2026-10-13):** `sigma` stays 0 and `c` = 1.222 (`slope_bps` 12,220), the value `sim.py` gives on this sample,
and the initial mean for a new deploy is 3,980 points. Sepolia gets `Economy.configure(slope_bps 12,220)` in D-18c; its mean
converges by itself. The mainnet defaults (`deploy.sh`, `fixture.py`, `test_fixture_matches_sim`) follow in a CORE PR.

**Runs** (365 days x 200 games; "return" is what a player gets back in USDC per USDC paid, after selling the reward;
"lost per day" is the share of a day's games that pay nothing, p10 to p90 over the days):

| Run | mint / burn | house edge | games lost | lost per day | return p90 | p99 | supply after a year | greedy | noisy | novice | replayer |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| A, base | 0.998 | 36.7 % | 45 % | 24-73 % | 1.33 | 1.70 | 977k | 0.96 | 0.77 | 0.02 |  |
| **B, base** | 0.999 | 36.6 % | 43 % | 24-70 % | 1.27 | 1.63 | 987k | 1.01 | 0.76 | 0.00 |  |
| B, sigma -0.2 | 0.995 | 36.9 % | 30 % | 21-50 % | 1.09 | 1.39 | 957k | 0.90 | 0.79 | 0.02 |  |
| B, sigma +0.2 | 0.999 | 36.7 % | 61 % | 46-78 % | 1.74 | 2.24 | 990k | 1.00 | 0.76 | 0.00 |  |
| B, rho 0.8 | 0.981 | 37.1 % | 43 % | 24-70 % | 1.26 | 1.61 | 854k | 1.00 | 0.76 | 0.00 |  |
| B, rho 1.2 | 1.018 | 36.1 % | 43 % | 24-70 % | 1.29 | 1.66 | 1,248k | 1.01 | 0.77 | 0.00 |  |
| B, cap 2 | 1.002 | 36.4 % | 43 % | 24-70 % | 1.28 | 1.43 | 1,018k | 1.01 | 0.76 | 0.00 |  |
| B, stakes all 1 | 0.986 | 37.3 % | 43 % | 24-70 % | 1.29 | 1.59 | 937k | 0.99 | 0.75 | 0.01 |  |
| B, stakes all 10 | 1.002 | 36.4 % | 44 % | 24-72 % | 1.33 | 1.72 | 1,026k | 1.01 | 0.77 | 0.00 |  |
| B, pool depth x0.1 | 0.983 | 37.3 % | 43 % | 24-70 % | 1.31 | 1.92 | 981k | 0.99 | 0.75 | 0.00 |  |
| B, players keep half their reward | 0.992 | 35.9 % | 43 % | 24-70 % | 1.28 | 1.62 | 989k | 1.01 | 0.77 | 0.00 |  |
| B, all greedy | 0.977 | 38.7 % | 50 % | 0-100 % | 1.31 | 1.42 | 813k | 0.61 |  |  |  |
| B, half novices | 0.992 | 36.9 % | 54 % | 46-68 % | 1.60 | 2.03 | 933k | 1.35 | 1.20 | 0.02 |  |
| A, 10 % replayers | 0.997 | 37.0 % | 50 % | 24-75 % | 1.24 | 1.55 | 966k | 0.72 | 0.61 | 0.00 | 1.08 |
| B, 10 % replayers | 1.003 | 36.7 % | 45 % | 24-68 % | 1.11 | 1.29 | 1,033k | 0.75 | 0.60 | 0.00 | 1.09 |
| B, 30 % replayers | 1.009 | 36.5 % | 43 % | 31-56 % | 0.94 | 1.09 | 1,119k | 0.46 | 0.41 | 0.00 | 0.89 |
| B, target 500k | 0.819 | 40.6 % | 43 % | 24-70 % | 1.22 | 1.56 | 492k | 0.95 | 0.71 | 0.00 |  |
| B, 20 games a day | 0.974 | 38.5 % | 44 % | 20-70 % | 1.30 | 1.59 | 945k | 0.94 | 0.73 | 0.02 |  |
| B, prior weight 20 | 0.999 | 36.6 % | 43 % | 24-70 % | 1.28 | 1.65 | 990k | 1.00 | 0.76 | 0.00 |  |
| B, prior weight 1,000 | 0.999 | 36.5 % | 44 % | 24-74 % | 1.32 | 1.66 | 988k | 0.98 | 0.77 | 0.02 |  |

The initial mean (x0.5 or x2) and the max weight (100 instead of 1,000) change nothing visible after a year (rows in
the output). Since D-18 the median return is above 0 in the base runs (0.87 with A, 0.88 with B): 45 % (A) and 43 % (B) of the
games lose their stake at `sigma` 0, fewer than half (69 % and 66 % before D-18, median return 0). D-10 fixes the cliff (below the
shifted mean, the whole stake is lost), not a share of losing games: a losing majority was a property of the first sample. The median
is 0 again from `sigma` +0.1 (54 % and 52 % lost).

### What the figures say

- **The house edge is structural.** In every run where the supply has time to settle, mint / burn is close to 1
  and the house edge is 35.9 % to 37.3 % (option B). That is the analytic `1 - 0.7 x 0.95^2 = 36.8 %`: 30 points of margin (to
  the Vault and the referrers), 3.5 points of pool fee on the buy, 3.3 points of pool fee on the player's sale. The
  edge is higher only where the supply has not settled within the year: a low target (500k: 40.6 %), a population of greedy bots alone
  (38.7 %), or few games (20 a day: 38.5 %); a thin pool raises it with option A only (39.0 %). In those runs the token is still deflating.
- **The supply factor is the regulator.** `rho` moves the supply after a year (854k at 0.8, 1,248k at 1.2), not
  the edge. Its value is a choice of where the supply sits, and 0.9 keeps it a little under the initial million.
- **`sigma` chooses who loses.** From -0.2 to +0.2, the share of games lost goes from 30 % to 61 % and the p99
  return from 1.39 to 2.24; the edge stays at 36.3 to 36.9 %. D-10 asks for a cliff at the profitability-shifted
  mean; 0 puts it at the mean. A negative shift is gentler on the median player at no cost to the house.
- **Skill pays, as it should.** The greedy bot gets back 1.01 per USDC (option B), the noisy bot 0.76, the novice
  nothing. With half the population novices, the greedy bot earns 1.35: a skilled player gains from weaker ones.
- **Option B is fairer by day.** With option A, the share of a day's games lost spans 24 % to 73 % (p10 to p90 over
  the days); with B, 24 % to 70 %, and the p99 return is 1.70 against 1.63. The gap was wider before D-18 (46-100 % against 48-78 %,
  p99 3.08 against 2.58), when the day effect was 50 to 55 %; at `sigma` +0.2 it is still 36-100 % against 46-78 %. The cost
  is the settlement after the day. With few games a day (20), B's day mean is noisy; a prior weight of 100 (about 30
  games at the mean stake) is the decided compromise (P-31).
- **Replay is the hole (E-1).** A player who replays the best known line of the day at stake 10 gets back 1.08x to
  1.09x what they pay with 10 % of the games theirs (1.31x to 1.36x before D-18), and drags the others down by a fifth to a
  quarter (0.75 and 0.60 against 1.01 and 0.76, option B). At 30 % they fall back under 1 (0.89) because the mean
  adapts, but the others then get 0.41 to 0.46.

## 4. The Vault

### D-31: the margin paid in USDC, claimable (as Nums' Vault)

The owner (2026-11-07) asked that the vPAVED holders earn USDC they claim whenever they like, "the same as the Nums
project". Design: `docs/architecture/vault-share.md`, addendum 2. It replaces P-56's margin in PAVED:

- A purchase (and a sale) swaps the burn quote only and burns all its PAVED; the rest of the price, less the referral,
  is paid to the Vault in USDC (`Vault.pay`) and shared among the holders by a per-share index, settled on every
  transfer, mint and burn. Shares at the defaults: 69.996 % of the price burned, 3.684 % to the LP, 26.32 % to the
  holders (21.32 % and 5 % to the referrer with one).
- The rate of vPAVED rises only with the exit fee (and the rounding). No dead shares: the owner's deposit is the first.
- The owner may pause and close the Vault, and collect a contract holder's USDC.
- `sim.py --margin-paved`, rows "burn 73.68 %" with the margin in USDC (option B, 200 games a day, a year, seed 8):
  house edge 33.2 %, mint/burn 0.999, 118,305 USDC to the holders in the year (option A: 33.4 %; 20 games a day:
  35.2 %, 11,726 USDC).

### As built: V1b (vPAVED, the margin as PAVED, the split; P-56)

P-56 (the owner's correction of P-55's 1:1 share, 2026-10-14; design: `docs/architecture/vault-share.md`, addendum)
replaces the simple vault below, which stays as the record of P-31.

**The share.** `Vault` is vPAVED ("Vault PAVED", 18 decimals), an OpenZeppelin ERC4626 over PAVED with offset 0:

- `deposit`, `mint`, `withdraw`, `redeem` and the ERC4626 views;
- the rate (PAVED per vPAVED) is `(total_assets + 1) / (total_supply + 1)`, `total_assets` being the PAVED the Vault
  holds;
- votes (`VotesComponent`, a timestamp clock, delegation by SNIP-12 signature `'vPAVED'`/`'1'`), units counted in
  vPAVED once delegated;
- the two-step owner (the deployer) may `upgrade` and `set_exit_fee`, nothing else.

Three things raise the rate:

- the Vault's part of every price, reaching the Vault as PAVED with no share minted;
- the exit fee;
- rounding, which always favours the Vault.

**The inflation defence.** The deployment deposits 1,000 PAVED of dead shares for the Vault itself before
`Economy.set_game`. Nothing can redeem them, and they never vote. A deposit that would mint no share reverts.

**The exit fee.** It is `Fee::Assets` on `withdraw` and `redeem` alike: `f` of the PAVED the holder receives, rounded
up, and left in the Vault for the holders who stay.

- `max_withdraw` is the redeem of the whole balance less the fee, so it is exact.
- Default 500 bps. The owner's bounds are 0 to 1,000, and a change is evented (`ExitFeeSet`).
- Owner's decision, 2026-10-14.

**No USDC claim.** `acc`, `claim`, `pending` and the per-account settlement are gone: the rate is the only mechanism.
USDC sent to the Vault is stranded, since the Vault has no USDC path.

**The margin path** (`Economy.purchase`):

1. The referral is paid in USDC, if any.
2. One swap of the rest (the burn quote and the Vault's part) runs through the router. It must fill whole: a partial
   fill reverts, as the Vault has no use for USDC. `min_out` bounds the whole swap.
3. The PAVED is split by input. The Vault's part, `bought x margin / (quote + margin)` rounded down, goes to the Vault
   by a plain transfer. The rest, and any stray PAVED, is burned.
4. R and the guard read the burn's part against the burn quote.

`Purchased` gains `vault_paved`. D-10 holds: all of the Vault's part goes to the Vault's holders, as PAVED.

**The dead shares take their cut.** Of every margin and every exit fee, the 1,000 dead shares take
`1,000 / total_supply`. That cut is locked forever: nothing can redeem them. At deploy.sh's launch amounts (1,000 dead
shares and 199,000 of the owner's stake) it is 0.5 %, and it grows as real stakers leave. With no real stake, every
margin and fee accrues to the dead shares until someone deposits. That PAVED stays in the token's `total_supply`, so
the supply factor counts it as circulating.

**Stray USDC on the router** waits in `Economy`. `clear(usdc)` returns it to `Economy` after the swap, and the next
purchase adds it to its margin. So `Economy` holds nothing of its own after a purchase, except the router's strays
(security audit note 1 of #382).

**The split** (owner-set through `configure`, bounded and evented by `EconomyConfigured`):

| Parameter | Default | Bounds | Role |
|---|---:|---|---|
| `burn_bps` | 7,368 | 5,000 to 9,000 | The burn quote (USDC), the same with or without a referrer |
| Vault's part | 2,632 | `10,000 - burn_bps`, derived (`split_bps`) | The burn and the Vault add up to the price by construction |
| `referral_bps` | 500 | 0 to 1,000, and at most the Vault's part | Paid out of the Vault's part, never out of the burn |

**The burned PAVED with and without a referrer.**
- The burn's USDC is exactly `burn_bps` of the price in both cases, and the split by input keeps the burn's part of
  the PAVED proportional to it.
- At a fixed rate, the burned PAVED is therefore identical (`test_burned_paved_does_not_depend_on_the_referrer`,
  with a fixed-rate router double).
- In a real pool the swap is smaller with a referral (95 % of the price), so its price impact is smaller. The burned
  PAVED then differs only by that impact.

The derived Vault part is the cleaner equivalent of a stored `vault_bps`: a stored pair could disagree, a derived one
cannot, and `split_bps()` exposes it.

`Config` is packed: `referral_bps` takes the top bits, stored plus one. A configuration packed before it existed reads
the default 500 there, which was the former constant (pinned by
`test_config_stored_before_the_referral_reads_it_at_its_default`).

**The owner's figures** (2026-10-14): 70 % burned after the 5 % pool fee, 25 % to the Vault, 5 % to the Ekubo LP; with
a referral, 70 / 20 / 5 / 5 (burned, Vault, referrer, LP).

The pool fee is 5 % of the amount swapped, which is the burn quote plus the Vault's part, and so of everything but
the referral. With burn `b` and referral `r` (shares of the price):

- burned: `0.95 b`;
- Vault: `0.95 (1 - b - r)`;
- LP: `0.05 (1 - r)`;
- referrer: `r`.

Then `burn_bps = 7,368` gives `0.95 x 7,368 = 6,999.6` bps burned, the closest to 7,000; 7,369 gives 7,000.55. The
exact shares at the defaults, with each residual against the owner's figure:

| | Burned | Vault | Referrer | Ekubo LP |
|---|---:|---:|---:|---:|
| No referral | 69.996 % (-0.40 bps) | 25.004 % (+0.40 bps) | | 5.000 % (0) |
| With a referral | 69.996 % (-0.40 bps) | 20.254 % (+25.40 bps) | 5.000 % (0) | 4.750 % (-25.00 bps) |

With a referral the LP cannot reach 5 %: the referral is paid in USDC and never swapped. The 25 bps it misses stay
with the Vault. The 5 % pool fee is accepted as the LP's part (owner, P-56), and D-10's burn stays 70 % of the price,
counted after the fee.

At the former 7,000 bps (#372's figures), the shares were 66.5 % burned, 28.5 % to the Vault and 5 % to the LP.

**The figures** (`python3 -I -B scripts/montecarlo/sim.py --margin-paved`, seed 8, 365 days; two runs identical, sha256
prefix `9c078f4b6e2b577d`; the default output byte-identical to `output.md`).

Since fix loop 1 of #382, the option models the contract: one swap of the burn quote and the margin, its PAVED split
by input, and R read from the burn's part. #372's A4 and the first figures of P-56 swapped the margin after the burn
instead, which gave the burn the better first price. The two models give the same total PAVED out; only its split
between the burn and the Vault differs, by one swap's extra price impact per purchase. Old (two swaps) and new (one
swap, the contract):

| Run | house edge, two swaps | house edge, one swap | Vault PAVED end, two swaps | Vault PAVED end, one swap | its share of the supply |
|---|---:|---:|---:|---:|---:|
| B, 200 games a day, burn 70 % (A4) | 37.4 % | 37.4 % | 653,168 | 653,212 | 66 % |
| B, 200 games a day, the owner's split (73.68 %) | 34.0 % | 34.0 % | 630,982 | 631,034 | 64 % |
| A, 200 games a day, the owner's split | 35.0 % | 35.1 % | 634,148 | 634,206 | 64 % |
| B, 20 games a day, the owner's split | 35.6 % | 35.6 % | 372,492 | 372,597 | 39 % |

At the owner's split, run B gives a return p50 of 0.92, a supply end of 984k and a price end/start of 202.96 (one
swap) against 202.91.

The one-swap model moves 52 to 105 PAVED a year from the burn to the Vault, and the house edge by 0.1 point at most:
the gap is real and small. `fixture.py --margin-paved` and `test_fixture_matches_sim` check the contract's way on the
fixture's games.

**DECIDED (P-31; replaced by P-56, above): a simple staking vault, not Nums' ERC4626.**

Nums' Vault (`systems/vault.cairo`, 445 lines plus 300 of components and models) is an OpenZeppelin ERC4626 over NUMS
with a transferable share token `vNUMS`, `Votes` for governance, and a USDC reward-per-share accumulator settled in
the ERC20 `before_update` hook. It also has roles (provider, collector, keeper, pauser, admin; the deployer keeps
`DEFAULT_ADMIN_ROLE` "for test purpose"), an exit fee, open/close and pause. Its mainnet `vault_percentage` is 0.

Paved needs none of the share-token features:

- no governance;
- D-10 gives the margin to the stakers, so nothing else reads the shares;
- no team share, so no admin to withdraw.

A transferable share also brings the share-inflation attack of a first depositor and transfer settlement into the
audit.

`Vault`:

| Entry | Who | What |
|---|---|---|
| `stake(amount)` | anyone | pulls PAVED (`transferFrom`), settles the caller's pending USDC first, adds to their stake |
| `unstake(amount)` | the staker | settles, returns PAVED |
| `claim()` | the staker | pays the caller's pending USDC |
| `pending(account)`, `staked(account)`, `total_staked()` | view | |

USDC dividends work as follows:

- `acc` is a reward per staked unit, scaled by 1e36 as in Nums.
- Before any action, the Vault **syncs**: `new = USDC.balance_of(this) - accounted`. If `total_staked > 0`, then
  `acc += new x 1e36 / total_staked` and `accounted += new`.
- A staker's pending amount is `stake x (acc - acc_at_last_settle) / 1e36`.

**There is no `pay` entry point and no role.** `Economy` just transfers the margin to the Vault, and anyone may add
USDC the same way, which is a donation. This avoids Nums' `pay` revert on an empty vault (`rewardable.cairo:142`),
which would block every purchase. USDC that arrives while nobody stakes waits in the balance for the first staker;
the owner can avoid that by staking at launch (the owner's act, as Nums' 200k locked).

The Vault has no owner, no setter, no pause and no upgrade. Its only parameters are the two token addresses, set in
the constructor. Lockup and exit fee: none. Dividends arrive per purchase, a few USDC at a time, so staking just
before a purchase earns only that purchase's pro-rata share; a lockup would buy nothing.

What reverses the decision: the owner wants a transferable or tradable share (an LP of vPAVED, governance).
Then Nums' ERC4626 is ported, with its roles cut to none and its accumulator kept. **Realised by P-56 (vPAVED)**, with
two differences: the accumulator went too (no USDC income: the Vault's part arrives as PAVED), and the owner keeps
the upgrade and the exit fee.

## 5. Swap and LP

**Mainnet: Ekubo**, as Nums. `Economy` calls the Ekubo router as Nums' `purchase.cairo:139-176` does:

1. transfer `q` USDC to the router;
2. `swap(RouteNode { pool_key, sqrt_ratio_limit, skip_ahead: 0 }, TokenAmount { token: USDC, amount: i129 { mag: q, sign: false } })`;
3. `clear_minimum(PAVED, min_out)` (the PAVED comes back to `Economy`, at least `min_out` or the call reverts);
4. `clear(USDC)` (any unswapped USDC comes back and joins the margin). Since P-56 the swap is the burn quote plus the
   Vault's part and must fill whole (section 4, "As built: V1b").

The interfaces are declared locally in `contracts/src/economy/ekubo.cairo`, ABI-compatible (`PoolKey { token0,
token1, fee: u128, tick_spacing: u128, extension }`, `i129 { mag: u128, sign: bool }`, `RouteNode`, `TokenAmount`,
`Delta`, `IRouter.swap`, `IClear.{clear, clear_minimum}`). This takes no git dependency on Ekubo, in the spirit of
O-1. Ekubo's interfaces are public, and declaring them locally is fine (D-14, owner, 2026-10-09).

- Router address, pool key (PAVED/USDC, fee `0.05 x 2^128` = `0xccccccccccccccccccccccccccccccc`, Nums' tick
  spacing `0x56a4c` for that fee, extension 0 unless the owner picks one) and `sqrt_ratio_limit` (the extreme bound
  for the swap direction) are constructor arguments of `Economy`. A setter for the pool is in section 6.
- **Slippage.** Nums and Glitchbomb pass a minimum of 0 and an extreme price limit: their swap is sandwichable.
  Here the player passes `min_out`, and the player is the one who loses from a bad price, since their `R` follows
  `b`.
  - **The client's slippage (P-35, approved by the PM):** 1 % by default, shown to the player, and capped at 5 %.
    The client sends `min_out = pool quote x (1 - slippage)`.
  - **The pool quote.** On every network it is `Economy.quote_swap(usdc_in) -> PAVED out` (pool fee included). Since
    E-9 it calls the router's own `quote_swap(RouteNode, TokenAmount) -> Delta` through the node `purchase` swaps
    through (the stored pool key and `sqrt_ratio_limit`, one hop, `skip_ahead` 0) and returns the PAVED leg. The
    quote is therefore the exact route of the purchase. It reverts (`'Economy: partial fill'`) when the pool cannot
    take the whole input now. It is a spot quote, not an oracle: no contract should use it as a price. On devnet and Sepolia the router is `MockRouter`, which
    implements the same `quote_swap`. The client never calls the router itself. On mainnet, see "Quoting on
    mainnet" below.
  - **`Quote.min_out_hint` is never sent as `min_out`.** It is only an estimate, 99 % of the burn quote at the
    guard's rate, and it lags the pool.
- **Quoting on mainnet (P-35).** What was checked, on 2026-10-09:
  - Ekubo's router source (`EkuboProtocol/starknet-contracts`, `src/router.cairo` on `main`) has a view
    `quote_swap(node: RouteNode, token_amount: TokenAmount) -> Delta`, along with `quote_multihop_swap` and
    `quote_multi_multihop_swap`. It runs the swap inside core's `lock` with a callback that reverts on purpose
    (`FUNCTION_DID_NOT_ERROR_FLAG`), then decodes the result from the revert data and returns it as a `Delta`.
  - Its shape is not `MockRouter.quote(token_in, amount_in) -> u128`, so `Economy.quote_swap` serves **devnet
    only**: on mainnet its call to the router fails.
  - Nums' client quotes through Ekubo's public quoter API instead (`https://prod-api-quoter.ekubo.org/<chain
    id>/<amount>/<token>/<quote token>`, in `client/src/api/ekubo.ts` and `client/src/config.ts` of Nums at
    `4f8f405`).
  - **Verified by E-9 (2026-10-12)** on a fork of mainnet at block 16,265,000 (`contracts/src/tests/economy/fork.cairo`;
    figures in "As built: E-9"):
    - Ekubo's router at `0x0199741822c2dc722f6f605204f35e56dbc23bceed54818168c4c49e4fb8737e` has the view
      `quote_swap(RouteNode, TokenAmount) -> Delta`, and a contract (`Economy`) can call it: the caught revert works.
    - **The router Nums uses (`0x04505a9f06f2bd639b6601f37a4dc0908bb70e8e0e0c34b1220827d64f4fc066`) has no
      `quote_swap`**. Its class has only an older external `quote(Array<Swap>)`. So `Economy`'s router on mainnet must be
      `0x0199…737e` (E-9b pins it for the client; a newer Ekubo router needs a fork re-run first, see the gates), never Nums' address. Since E-9 the owner can repoint
      the router with `set_router` ("As built: E-9").
    - The quote equals the swap through the same node, exactly, for every amount tried.
  - `Economy.quote_swap` now uses that interface (E-9). The client drops Ekubo's API on mainnet (CLIENT's change,
    "As built: E-9").
- **Price guard (self-sandwich).** A player can push the PAVED price down before their own purchase, by selling
  PAVED into the pool. Their burn then buys more PAVED, so their `R` and their reward grow. They buy back
  afterwards. Their cost is the pool fee on both legs.
  - In a constant-product pool with `U` USDC of depth, halving the price costs about `0.1 x 0.29 U` in fees. It
    doubles `R`.
  - At stake 10 and the cap `H = 5`, the gain is at most about 63 USDC. The attack pays when `U < ~2,200 USDC`.
  - The guard: `Economy` keeps an EMA of the swap rate (PAVED per USDC, weight 1/32 per purchase), and the `R` of a
    purchase counts at most `q x rate x 1.10` PAVED. One manipulated purchase gains at most 10 %.
  - **The rate moves at most once per block timestamp**, by the first purchase at that timestamp. Its last update's
    block time is packed with it. That observation is clamped to `[rate x 10/11, rate x 11/10]`, so the EMA moves by
    at most about 0.31 % up (`1/32 x 10 %`) and 0.28 % down (`1/32 x 1/11`) per block. Moving it by 10 % takes at least about 31 blocks. A pumped
    or dumped pool must therefore survive across those blocks, where arbitrage closes it; many purchases inside
    one manipulation no longer ratchet it (E2's economy re-audit). `R` always uses the current rate's guard.
  - With a launch LP like Nums' (10,000 USDC) the attack does not pay even without the guard. The guard covers a
    thinner pool.
  - The guard's rate starts at the launch rate **after the pool's fee**: 800,000 PAVED for 10,000 USDC is 8e31 PAVED
    base units per USDC base unit x 1e18 at the spot price, and a purchase gets about 0.95 x that, so the deploy
    passes **7.6e31**. E3's deploy applies it. The constructor refuses 0.
- **LP fee.** 5 % of every swap's input stays in the pool, for the LP position's holder. That is the owner's choice
  (D-10 gives the margin to the stakers; the LP fee is not margin). Nums sends its LP fees to its treasury.

**Devnet and Sepolia: a mock, never a real router (P-39).** `MockRouter` (tests, devnet and Sepolia; no Ekubo on
Sepolia) implements the same three entry points over its own constant-product reserves with the 5 % fee.
`scripts/deploy.sh devnet` and `scripts/deploy.sh sepolia` seed it with 800,000 PAVED from the initial supply and
10,000 MockUSDC (6 decimals, the constructor's premint to the deployer; a bounded faucet for everyone else). The deploy
script refuses `MockRouter` and the `Faucet` (`MockUSDC` before D-25 B) by name on mainnet, and the mock `Token` off devnet (O-22).

## 6. Contracts and class headroom

### Contracts

| Contract | Holds | Deployed? | Size (CASM felts, release) |
|---|---|---|---|
| `Daily` | the game; `spawn(stake, referrer, min_out)`; no constructor change: `Lobby` reads the `Economy` address from `Account`, as the `Collection`'s (section 9; a constructor argument would cost about 92 felts, measured there) | yes | **72,607, measured** on a prototype (main 72,424, +183; 88.6 %; margin to 90 %: 1,121) |
| `Tutorial` | unchanged behaviour (free); its call to `Lobby.spawn` passes zeros | yes | 66,704, measured (+15) |
| `Lobby` | spawn: one `transferFrom`, one call to `Economy.purchase`; game over: one call to `Economy.record`; stops feeding the prize from entries | declared | 58,636 on main; about +1,000 (estimate; a prototype with heavier stubs measured +2,353) |
| `Economy` (new) | the split, the swap, the burn, the terms per game, the mean and the days, settlement and mint, the configuration, the views | yes | estimate 15,000 to 30,000 (20 to 37 %), measured in its PR |
| `PavedToken` (new) | OpenZeppelin ERC20, `mint` by `Economy` only, `burn` of one's own balance | yes | estimate 5,000 to 8,000 |
| `Vault` (new) | stakes in PAVED, dividends in USDC (section 4) | yes | estimate 5,000 to 8,000 |
| `MockRouter`, `MockUSDC` (new) | tests, devnet and Sepolia (P-39) | devnet and Sepolia; refused by name on mainnet | estimate under 6,000 each |
| `Collection` (new, D-11b) | the soulbound ERC721 of the games: mint at spawn, `token_uri` (section 9) | yes | **13,070, measured** (16.0 %) |
| `Account` | the registry of the addresses `Lobby` needs: the `Collection` (measured: 3,329, +450) and the `Economy` (the same shape, one more slot) | yes | 3,329 with the `Collection`, measured (+450) |

Rule P-27 holds: **nothing is added to the move code of `Daily`**, and its paying path is outside the class.

`Daily` grows by 183 felts, measured:

| Part | Felts |
|---|---:|
| the three arguments of `spawn` (`u8`, `ContractAddress`, `u256`) through to `Lobby` | 182 |
| the game id passed to `Lobby.report` in `build` | 1 |

That growth is **accepted under P-27 (P-31, 2026-10-09)**. Two variants were measured and rejected:

- the economy's configuration and views as `Daily` entry points: +1,253 felts, 89.9 %, a margin of 51;
- the economy's events in Paved's shared event enum: +1,409 felts, 90.1 %, above the line. Every contract that
  emits a Paved event pays for each new variant (`Account` +140).

Hence the events are `Economy`'s own, and the configuration and views live on `Economy`.

**How it was measured.** Main `f6545ba`, exported with `git archive` to a scratch folder outside the worktree.
Prototypes: `IDaily.spawn` with the three arguments, `ILobby.spawn` and `report` extended, stub event and
configuration code in `Lobby`. Built with `scripts/class-sizes.sh` (`scarb --release build`, `RAYON_NUM_THREADS=1`)
under `prlimit --as=8589934592`, peak RSS 1.5 GB. Nothing of the prototypes is committed.

### Access control

| Action | Who | Bounds |
|---|---|---|
| `PavedToken.mint` | `Economy` only | set once by the token's deployer (`set_minter`, one shot, then no admin remains); no upgrade (a fix is a migration, `upgrades.md`) |
| `PavedToken.burn` | any holder, of their own balance | |
| `Economy.purchase`, `Economy.record` | `Daily` only (its address, set once by the owner, `set_game`, one shot) | |
| `Economy.settle` | anyone | mints only to the game's player, once per game, after its day |
| `Economy.configure` | `Economy`'s owner (the programme's owner) | `BURN_BPS` 5,000 to 9,000; `sigma` -3,000 to +5,000 bps; `c` 0.1x to 5x; `H` 1 to 20; `T` 100,000 to 10,000,000 PAVED; applies to the next purchase only (terms are frozen); `EconomyConfigured` event |
| `Economy.set_pool` | owner | a pool key on the same two tokens only; event. **Accepted trust:** the owner can point the swaps at any PAVED/USDC pool, including a thin one (E-4) |
| The mean | nobody | no setter (Nums' `set_average_score` is dropped) |
| `Vault` | nobody | no owner, no upgrade (a fix is a migration, `upgrades.md`) |
| `Economy.upgrade`, `Economy.transfer_ownership` | owner (two-step) | OpenZeppelin's `UpgradeableComponent` (P-42); a new class can mint, see "Gates before a real-money game on mainnet" |
| Margin | `BURN_BPS` decides it: the margin is the rest, all to the Vault | no team address exists anywhere |

The owner's setters on `Economy` do not add a new class of trust. The owner can already upgrade `Daily`, and since
P-42 `Economy` itself. They are
bounded and evented so that a mistake is visible and limited.

#181's flaws (R-5), and what each becomes here:

| #181's flaw | Here |
|---|---|
| open configuration | owner-only, bounded configuration |
| open mint | one minter, set once |
| first-caller admin | owner from the constructor; `set_game` and `set_minter` are one shot by the deployer |
| supply mirror | the real `total_supply` |
| locked stakes | `Economy` holds nothing between transactions |
| prize theft by id collision | terms keyed by `Daily`'s game id, written once by `purchase` |

### Events

`Economy` emits its own events, from its own address:

| Event | Keys | Data |
|---|---|---|
| `Purchased` | `game_id`, `player_id` | `day`, `stake`, `price`, `referrer`, `referral`, `burned_quote` (`q`), `burned` (`b`), `margin`, `supply`, `factor`, `reference` (`R`) |
| `Recorded` | `game_id` | `score`, `expired` (P-34) |
| `DayClosed` | `day` | `mean`, `weight`, `prior`, `ema_after` |
| `Settled` | `game_id`, `player_id` | `day`, `score`, `threshold`, `reward` |
| `EconomyConfigured` | | every parameter |
| `PoolSet`, `GameSet` | | |

`Daily`'s events are unchanged. `GameSpawned.price` stays the mode's base price. The paid price, stake and referral
are in `Purchased`, joined by `game_id`.

The indexer reads three contracts today and halts on an unknown selector from them. `Economy` is a fourth address,
so the indexer change (decode `Purchased`, `Settled`, `DayClosed`; per-player rewards in API v1) **comes in the same
lot as the contract**, per O-39's lesson.

### Effect on CLIENT

| Thing | After P8 |
|---|---|
| Entry | the player approves **`Daily`** on **USDC** for `k x entry_price().amount`, then `Daily.spawn(stake, referrer, min_out)`. The approval target is unchanged; the token is USDC (6 decimals) instead of the test token |
| `entry_price()` | same view, `token` = USDC, `amount` = the price of **one stake unit** (2,000,000). A meaning change for `amount` ("per stake unit"), written under "Changes since publication" in `public-interface.md` |
| Quote | `Economy.quote(stake) -> Quote { price, burn_quote, referral, margin, min_out_hint, factor, mean, threshold, slope, cap }` (a view on `Economy`, not `Daily`). `min_out_hint` is an estimate and is never sent as `min_out`. `min_out` comes from `Economy.quote_swap(burn_quote)` (on every network since E-9; Ekubo's quote API on mainnet before it) minus the slippage (1 % by default, shown, at most 5 %; P-35) |
| Running day | `Economy.day(day) -> DayView { prior, sum, weight, mean, closed }`: sum, weight and mean are 0 until the day closes (P-34) |
| A game's terms | `Economy.terms(game_id) -> TermsView { stake, reference, day, score, settled, reward }` |
| Settlement | `Economy.settle(game_ids)`, from the end of the day after the purchase day (P-34); the client offers it then, and the indexer lists the unsettled games. A game recorded 24 h or more after its purchase is expired and earns nothing |
| Prize | the daily top-3 prize no longer grows with entries (section 7): sponsor-only. Planned: D-20 removes the prize (`leaderboard.md`, "D-20") |
| Deployments | `contracts/deployments/<network>.json` gains `Economy`, `PavedToken`, `Vault`, `Collection` (and `MockRouter`, `MockUSDC` on devnet); `token` becomes USDC; ABIs `Economy.json`, `PavedToken.json`, `Vault.json`, `Collection.json` |

## 7. What #181 left, reused and avoided

From `docs/history/p1-removed.md` (removed in #591; read it with `git show 45c8bd05:docs/history/p1-removed.md`; recover with `git show 4778e18:<path>`):

| Piece | Reused? |
|---|---|
| `helpers/economy_curve.cairo`: `compute_multiplier_fp(supply, target)`, 2x at 0, 1x at target, 0 at 2x, reverts on target 0, with unit tests | **Yes**, as `F`, in bps instead of `FP = 1e6`, with its tests |
| Multiplier fixed at spawn (`entry_multiplier_fp`, `entry_supply_snapshot`, `entry_target_snapshot` stored with the game) | **The idea, yes**: the terms of a game (`R`, stake, day) are frozen at purchase, in `Economy`, not in `Game` (no growth of `Game` or of `Daily`) |
| `config_validation.cairo` (bounded runtime config, error codes, pure functions) | **The pattern**: `Economy.configure` validates its bounds in a pure function with unit tests |
| `models/economy.cairo`: `split_entry` (bps split team/burn), `target_at` (affine target in time) | `split_entry`'s arithmetic, without the team share; `target_at` is not needed (`T` constant) |
| `PayableComponent::{pay_split, burn_from_contract, mint}` | **No**: the split goes to three recipients through a swap; `Economy` does it |
| Token mock `mint_to`, `burn`, `record_mint`, `record_burn` | **No**: the supply mirror is the flaw D-10 forbids |
| `EntrySettlement` per game | The idea, as `Economy`'s terms |

Flaws avoided: the table in section 6. Also: #181 wrote the economy models from inside Daily's and Tutorial's spawn.
The P1 removal alone cut a Daily build by 2.7 % to 12.1 % (`baseline.md`). Here the move path does not touch the
economy at all.

## 8. Risks, audits and the PR plan

### Risks

| # | Risk | Mitigation |
|---|---|---|
| E-1 | **Retired by D-23.** Since D-23 each game's seed is Poseidon(0, the Challenge contract's address, token id) (`TokenSeed`): there is no shared day deck to replay. What follows is the record. **Predictable daily seed** (kept by the owner, D-13) (D-3, R-4): the day's deck is public, so the best line can be searched offline and replayed at stake 10. Measured: replayers get 1.08x to 1.09x of their price since D-18 (1.31x to 1.36x before it); at 10 % of the games the others drop by a fifth to a quarter | **Accepted by the owner (D-13, 2026-10-09)**: the predictable seed stays for now, paid games included. The seed sits behind `SeedSource` (E3), so that a VRF (Cartridge VRF on mainnet, a mock on devnet) can replace it later. Option B already blends the replayers into the day's mean, which limits them as their share grows. The Monte-Carlo's replayer strategy (`scripts/montecarlo/sim.py`) is left as it is: the base population does not use it, and its removal is the simulation's task, not D-23b's. What replaces E-1 is the selective buyer (the next deck is public before the purchase), measured in `docs/measures/selective-buyer.md` |
| E-2 | **Day effect**: one deck per day; the mean score moves 21 to 31 % from day to day (50 to 55 % before D-18). **Stale prior**: a day's prior is the EMA at its first purchase, and a day enters the EMA only at its first settlement, from `(D + 2) x 86400` (P-34). Day `D + 1`'s prior never includes day `D`; day `D + 2`'s includes it only if `D` was settled before `D + 2`'s first purchase | Option B (the day's own mean). With option A, the share of a day's games lost spans 24 % to 73 % (p10 to p90 over the days), against 24 % to 70 % with option B (46-100 % against 48-78 % before D-18). A keeper settles each day just after `(D + 2) x 86400`, so that the prior lags by two days at most. The prior weighs 100 against the day's own games |
| E-3 | Bot sample, not players | Recalibrate on the first real games (PR E4); `c`, `sigma`, `H`, `T` are configurable within bounds |
| E-4 | Thin pool or self-sandwich; the owner repointing `set_pool` at a thin pool (accepted trust, section 6); a stale guard rate | `min_out` from the player (pool quote minus 1 % to 5 %, P-35); the rate guard (+10 %, observation clamped to 10 % per purchase); a launch LP of at least ~10,000 USDC (the owner's act). The guard's rate follows the swaps, not the day's settlement, so the stale prior (E-2) does not touch it |
| E-5 | `Daily` at 88.6 % after P8 (1,121 felts to 90 %) | P8 adds nothing more to `Daily`; growth of the move code goes to the PM (P-27); fallbacks (a) or (c2) of `class-headroom.md` |
| E-6 | Self-referral through a second address takes 5 % from the stakers | Accepted with the margin option; the burn option removes it (section 1) |
| E-7 | USDC that arrives while nobody stakes goes to the first staker | The owner stakes at launch |
| E-8 | New dependency: an OpenZeppelin ERC20 (`openzeppelin_token`) | DECIDED (P-31): OpenZeppelin for `PavedToken`, a published version that builds with Scarb 2.20.1, pinned exactly (`=x.y.z`) in E1 |
| E-9 | Ekubo interface drift | Local ABI-compatible declarations; a fork test against the mainnet router (`paved::tests::economy::fork`, opt-in, OPERATIONS). It covers the price limit, a partial fill, and the router's `quote_swap` (P-35, section 5), and passed on 2026-10-12 at block 16,265,000 against router `0x0199…737e` ("As built: E-9"). Re-run it before the owner's mainnet go, at a recent block. Nums' router has no `quote_swap` and is not usable |
| E-11 | A wallet or indexer does not show the games, or shows a transfer button that then fails | Standard ERC721 surface with SRC5 ids, the camelCase twins and the `Transfer` event at mint; no Starknet standard for "soulbound" exists (section 9) |
| E-10 | A paid game of skill with token rewards may be regulated in places | Out of this track's scope; for the owner |

### Audits (OPERATIONS)

"Any change that mints, burns, holds or pays tokens" (P8) calls for **security and economy lenses**. Each PR below
says which.

- **Security** points:
  - mint authority (one minter, set once);
  - `Economy`'s caller check (`Daily` only, set once);
  - nothing held between transactions;
  - reentrancy across `transferFrom`, the router and the token;
  - the library-call context of `Lobby` (caller and contract address);
  - the Vault accumulator (rounding, the first staker, a sync before every action);
  - the bounds of `configure`;
  - the deploy script's refusal of the mocks.
- **Economy** points:
  - the curve and its calibration against the committed sample;
  - the equilibrium of the supply factor;
  - the price guard and the self-sandwich cost;
  - the referral source;
  - option A versus B and its fairness by day;
  - the replay exposure (E-1).

### PR plan

Not stacked: each one branches from main and targets main.

**E1. `PavedToken`, `Vault` and the devnet mocks.**
- Goal: the token, the vault, `MockUSDC` (6 decimals, faucet) and `MockRouter` (constant product, 5 % fee, Ekubo's
  three entry points), with unit tests. No game change.
- Allowlist:
  - `contracts/src/economy/ekubo.cairo`, `contracts/src/systems/{token,vault,faucet}.cairo` (they were `economy/{token,vault}.cairo` and `mocks/usdc.cairo`, `MockUSDC`, before D-25 A+B) and `contracts/src/mocks/router.cairo` (new);
  - `contracts/src/lib.cairo`; `contracts/Scarb.toml` (OpenZeppelin, pinned exactly: P-31), `contracts/Scarb.lock`;
  - their tests under `contracts/src/tests/`;
  - `contracts/abis/{PavedToken,Vault}.json` and `scripts/abis.sh`.
- Acceptance:
  - `PavedToken` name, symbol and decimals, and the initial 1,000,000 to the recipient;
  - `mint` reverts for anyone but the minter, and `set_minter` reverts a second time;
  - Vault: dividends pro rata over several stakers in sequence (an exact table), the sync before stake and unstake,
    no loss of dust above `1e-36` per unit;
  - `MockRouter` matches the constant-product formula with the fee;
  - class sizes printed.
- Audit: security and economy (token, vault).

**E2. `Economy` alone.**
- Goal: the purchase split, the swap through the Ekubo interface, burn, `R`, the price guard, record, the day
  accumulator, settle and mint, the EMA, configure, the views and the events. It is tested against `MockRouter`, with
  a test double standing in for `Daily`.
- Allowlist:
  - `contracts/src/systems/economy.cairo` (it was `economy/economy.cairo` before D-25 A), `contracts/src/economy/{curve,mean}.cairo` (new) and their tests;
  - `contracts/abis/Economy.json`, `scripts/abis.sh`.
- Acceptance:
  - unit tests of `h` against the formulas above, of `F` (#181's table), of the EMA (Nums' update, with the clamp and
    the min score) and of the day mean;
  - a purchase's split adds up to `P` exactly, and `Economy`'s balance is 0 after every call;
  - `settle` is once per game, only from the end of the next day (P-34), and only for recorded games;
  - an end-to-end check of the Monte-Carlo's formulas: the same inputs give the same `R` and payout as
    `scripts/montecarlo/sim.py` (a fixture table).
- Audit: security and economy.

**E3. Wiring: `Daily`, `Lobby`, deploy, indexer.**
- Goal:
  - `Daily.spawn(stake, referrer, min_out)` and `Lobby.report(game_id, over)`;
  - `Lobby` calls `Economy`;
  - the entry no longer feeds the prize (sponsor-only, P-31);
  - **Seed source (P-31):** the initial seed of a game is taken behind an interface, so that a VRF or a seed
    revealed after the purchase can replace it. Today `GameImpl::start` calls `Mode::seed(time, id, salt)` at spawn,
    which runs in `Lobby` (`HostableComponent::spawn`). E3 moves that call behind a `SeedSource` trait in
    `contracts/src/seed.cairo`, and `spawn` passes the seed in. Its only implementation in E3 is today's daily seed,
    so the goldens stay identical. The reseeds of `build` and `discard` derive from the initial seed and are not
    touched, so `Daily`'s move code does not change;
    - *As built (E3a, D-13):* `SeedSource<T>` and `DailySeed` are in `contracts/src/seed.cairo`;
      `HostableComponent::spawn` calls `spawn_with(mode, @DailySeed {})`, which takes the seed from the source and
      passes it to `GameImpl::start(time, seed)`. Goldens and the gas of moves a0 to l are identical to main, and
      `Daily` stays at 72,424 CASM felts;
  - `scripts/deploy.sh devnet` deploys and wires everything;
  - the indexer decodes the new events.
- Allowlist:
  - `contracts/src/systems/{daily,lobby,tutorial,account}.cairo`, `contracts/src/components/hostable.cairo`,
    `contracts/src/types/mode.cairo`, `contracts/src/constants.cairo`;
  - `contracts/src/seed.cairo` (new) and `GameImpl::start` in `contracts/src/models/game.cairo` (the seed is passed
    in);
  - test setups and e2e tests, `contracts/tests/gas.cairo`;
  - `scripts/deploy.sh`, `contracts/deployments/{README.md,devnet.json}`, `contracts/abis/{Daily,Tutorial}.json`;
  - `packages/indexer/**` (the decoders and the API fields);
  - `docs/architecture/public-interface.md`, `docs/measures/baseline.md`.
  - The CLIENT files that read the entry (`packages/chain/src/...`) only if CLIENT agrees, as P-21.
- Acceptance:
  - goldens identical;
  - a0 to f within +0.1 % of main;
  - `Daily` at most 72,607 felts (the prototype) (72,947 since P-44);
  - every class at most 90 %;
  - gas of spawn and of the closing moves measured and reported, with the cause stated;
  - a devnet smoke check that buys, plays the Tutorial, and settles a paid game on a later day;
  - the indexer's devnet scenario passes with the new events;
  - the seed comes only through `SeedSource`: a test with a stub implementation changes the draw, and the default
    gives the goldens;
  - **trust in `Daily`** (from E2's audit): `Economy.purchase` trusts its caller for the game id, the player, the
    stake and the price, and it only checks that its USDC balance covers the price. E3's `Lobby.spawn` pulls `P`
    from the player to `Economy` in the same call, just before `purchase`. Tests:
    - a spawn at stake `k` moves exactly `k x 2 USDC` from the player, and `Economy` holds 0 after it;
    - a spawn without the approval, or with a stake of 0 or 11, reverts and leaves no game and no terms;
    - the game id passed to `purchase` is the game's own id, and `record` reaches `Economy` for each way a Daily
      game ends (`build`, `discard`, `surrender`);
    - the referrer is a registered player (`Account`), not the payer;
    - a Tutorial spawn calls neither `purchase` nor `record`.
- Audit: security and economy.

**E4. Calibration on real games.**
- Goal: refresh `scores.csv` with devnet or testnet games played by people; re-derive `c`, `sigma`, `mean0`; set
  them by `configure`.
- Allowlist: `scripts/montecarlo/**` and this document.
- Audit: economy.

**E5. Games as NFTs (section 9).**
- Goal: `Collection`, the mint at spawn in `Lobby`, and `Account`'s registry of the collection address. It can
  land before or after E1 to E4, since it touches no paying path.
- Allowlist:
  - `contracts/src/systems/collection.cairo` (new);
  - `contracts/src/systems/{account,lobby}.cairo`, `contracts/src/store.cairo` (the `account()` accessor),
    `contracts/src/lib.cairo`;
  - test setups and the e2e and gas tests;
  - `scripts/deploy.sh`, `contracts/deployments/{README.md,devnet.json}`, `contracts/abis/{Collection,Account}.json`,
    `scripts/abis.sh`;
  - `packages/indexer/**` (the mint).
- Acceptance:
  - `Daily` and `Tutorial` class sizes identical to main;
  - a0 to l identical to main;
  - spawn gas reported (prototype: +837,910 Daily, +844,700 Tutorial, test profile);
  - `transfer_from`, `safe_transfer_from`, `approve` and `set_approval_for_all` revert for every token, minted or not;
  - `mint` reverts for anyone but `Daily` (Daily ids) and `Tutorial` (Tutorial ids);
  - `set_minters` and `set_collection` are one shot;
  - `token_uri` decodes to the JSON of section 9 for a running and a finished game;
  - `supports_interface` is true for SRC5, ERC721 and ERC721 metadata.
- Audit: security (minters, the one-shot setters, no transfer path, no receiver callback at mint).

**CLIENT** (their track, through the PM): the stake selector, the USDC approval, the quote, the settle button and the
Vault screens.

### Decided (P-31, 2026-10-09)

Every point of this design was ruled by the PM on 2026-10-09: the table at the top ("Rulings (P-31, 2026-10-09)")
says what was decided and what would reverse each decision. The choices made inside this design, and not listed
there, stand as written:

| Decision | Reverse |
|---|---|
| Ekubo interfaces declared locally | A published Ekubo package by version, if allowed |
| Configuration and views on `Economy`, not `Daily` | None: the `Daily` variant was measured at 89.9 % |
| Addresses (`Economy`, `Collection`) read from the `Account` registry, no constructor change of `Daily` | A constructor argument (about +92 felts in `Daily`) |

### For the owner

The two questions recorded by P-31 are answered (2026-10-09):

- **The structural house edge, about 37 %** (`1 - 0.7 x 0.95^2`, measured 36.6 % to 36.7 %), is **accepted (D-12)**.
  It follows from D-10's 70 % burn and 5 % pool fee, and D-10's numbers stand.
- **The predictable daily seed is kept for now, paid games included (D-13).** Paid games are exploitable by replay
  (E-1). A VRF may come back later. E3 keeps the seed behind `SeedSource`, so that a VRF would replace one
  implementation.
- **Ekubo's interfaces are public (D-14).** Declaring them locally in `economy/ekubo.cairo` is fine.

**Ruling 3: the launch seeds the guard rate** (E-9c, CORE, 2026-10-12; CLIENT's audit of #312, note 4). A mainnet gate.

- **What the code says, against the audit's premise.** The guard rate is **not 0 on a fresh deployment**. The
  constructor refuses 0 (`'Economy: zero rate'`, `economy.cairo:570`) and stores the `rate` it is given
  (`economy.cairo:581`); the deploy passes the launch rate after the pool's fee (7.6e31 for 800,000 PAVED against
  10,000 USDC). So no first purchase "seeds" the rate: `curve::next_rate` returns the unclamped observation only when
  `rate == 0` (`curve.cairo:74-76`), a state the constructor makes unreachable. The first purchase moves the rate
  like any other, by the clamped EMA step (observation clamped to `rate` x 10/11 .. x 11/10, then 1/32 of the gap:
  `curve.cairo:77-86`). The client's sanity floor (ruling 1) therefore always has a rate to compare with.
- **The issue, restated.** The rate is whatever the owner passes at deploy, and the clamp makes it slow to correct: it
  follows the swaps by at most about 0.31 % up and 0.28 % down per block. A launch rate that does not match the
  pool actually created (a different LP ratio or fee, or a pool pushed between its creation and the first
  purchases) leaves the guard, and the client's floor built on it, wrong for a long time. The player is still bounded
  by their own `min_out`.
- **The launch procedure** (the owner's act, part of the mainnet deploy, with real money):
  1. fix the launch LP and the pool fee first, then compute the launch rate from them: PAVED base units per USDC base
     unit x 1e18, **after the pool's fee**, and pass it as `Economy`'s constructor `rate`;
  2. in one multicall of the owner's account: create the Ekubo PAVED/USDC pool, add the launch LP, then a stake-1 paid
     `Challenge.spawn` by the same account (1.4 USDC burn quote). Nothing can move the pool between the LP and that
     purchase, so it observes the LP's own ratio (less the fee and the impact of 1.4 USDC) and nudges the rate
     toward it by one clamped step;
  3. after it, read `Economy.rate()` and check it against the LP ratio (less the fee). The client is opened to players
     only after that check.
- **The client.** On mainnet the client reads `Economy.rate()` and **refuses every purchase ("not launched")** while
  it is 0, rather than skipping the warning. With the constructor's check this never happens on a correct deployment;
  it guards a deployment that was upgraded or replaced oddly. On devnet and Sepolia it keeps today's behaviour. There
  is no deadlock: the launch rate is set at deploy.
- **Not chosen: a new seed rate argument or setter** of `Economy` (one is already the constructor's `rate`); a
  setter would need a code change, a review, an audit and a new owner input.
- **Reversal.** If the launch cannot be one multicall (Ekubo's pool creation or the LP call cannot be batched with
  the spawn), the order of step 2 is reconsidered, and a setter for the rate after the LP is weighed against that.

**Ruling 4: no `max_burn` on spawn** (E-9c, CORE, 2026-10-12; CLIENT's audit of #310 notes). Not a mainnet gate.

- **The player's USDC is already bound.** The price is `stake x BASE_PRICE`, a constant 2 USDC
  (`economy.cairo:35`), checked on chain (`purchase` asserts it, `'Economy: wrong price'`, `economy.cairo:601`), and
  the player approves exactly that.
- **`burn_bps`** (bounded 5,000 to 9,000: `MIN_BURN_BPS`, `MAX_BURN_BPS`, `economy.cairo:43-44`, checked at
  `economy.cairo:77`) only splits that fixed price between the swap and the Vault margin:
  - lowered between the client's read and inclusion: the swap buys less, falls below `min_out` and reverts. The
    player loses only the network fee;
  - raised: more PAVED is bought and `R` rises (the guard's cap grows with the quote). The player gets more than
    they confirmed, not less. The cost falls on the stakers' margin, which is the owner's act.
- **Cost of a `max_burn`:** it would change `Daily`'s published ABI, and `Daily` is at its P-44 cap (72,947 felts, no
  headroom).
- **For CLIENT:** show the burn share as "at today's terms".
- **Reversal:** if the price stops being a constant (a configurable `BASE_PRICE` or entry price), a maximum price on
  spawn becomes a mainnet gate.

### Gates before a real-money game on mainnet

(Called "Gates before a paid game leaves devnet" until S-1. D-16 opens Sepolia to paid games with test USDC; the gates
below are for real money, on mainnet.)

D-13 lifts the seed gate. These gates stay:

- **Sepolia (D-16, P-39).** D-16 (owner, 2026-10-10) covers on Sepolia: deploying PAVED and distributing the initial
  1,000,000, creating the Ekubo pool and funding its LP, and staking at launch, all done by the owner's funded account
  from the VPS. On mainnet these three stay the owner's acts. P-39 (PM, 2026-10-10) then puts the mocks on Sepolia:
  `MockUSDC` and `MockRouter`, so the "pool" there is `MockRouter`'s, funded the same way. P-39 is reversed if Ekubo
  serves Sepolia again (quoter and router, checked), or if the owner asks for real Ekubo before mainnet.
- **Real money only.** The P-34b dump/withhold floor and the mock-router gate below apply to real-money games
  (mainnet). They do not block Sepolia playtests with test USDC. E4 runs the P-34b simulation on Sepolia data before
  mainnet.

- **The owner's acts**, unchanged by this design: deploying PAVED on a public network and distributing the initial
  1,000,000; creating the Ekubo pool and funding its LP (Nums: 800,000 PAVED and 10,000 USDC); who holds the LP
  position and its 5 % fees; staking at launch.
- **The upgrade owner** (D-17, P-42, `upgrades.md`), a mainnet gate. `Challenge`, `Tutorial`, `Account`, `Economy` and
  `Collection` are upgradable by their owner, who therefore holds the prize pools and the PAVED mint (`Economy` is
  its only minter). On mainnet that owner is the owner's account, then a multisig or a timelock; deploying with it
  and moving the ownership there (two steps) are the owner's acts. `PavedToken` and `Vault` stay non-upgradable.
  `set_lobby_class` on `Daily` and `Tutorial` is as strong as `upgrade`: a `Lobby` class runs by library call on
  their storage, so it can move the prize pools, rewrite `owner`, or replace the class. This gate covers both.
- **`Economy`'s router and limit** (E-9), inputs for the owner's mainnet deploy:
  - the router is `0x0199741822c2dc722f6f605204f35e56dbc23bceed54818168c4c49e4fb8737e` (Ekubo's "Router V3.0.13", E-9b's
    pin), **never Nums' `0x04505a9f06f2bd639b6601f37a4dc0908bb70e8e0e0c34b1220827d64f4fc066`**, which
    has no `quote_swap`;
  - `sqrt_ratio_limit` is 0 or the extreme of USDC in's direction: `MIN_SQRT_RATIO` when USDC is token0,
    `MAX_SQRT_RATIO` when it is token1. A limit on the wrong side reverts every quote and purchase
    (`LIMIT_DIRECTION`), and **`set_pool` does not check the side**;
  - re-run the fork test (`paved::tests::economy::fork`) at a recent block before the go;
- **The router pin** (E-9b, CORE's ruling, 2026-10-12; CLIENT's audit of #310, note 3), a mainnet gate:
  - the owner's deploy sets `0x0199741822c2dc722f6f605204f35e56dbc23bceed54818168c4c49e4fb8737e` as `Economy`'s router;
  - the fork tests are re-run, before the go, at a recent block **against the router `Economy.router()` will
    return**;
  - if Ekubo publishes a newer router, CORE re-runs the fork against it before any `set_router`, and CLIENT updates
    the pin in the same release.
- **The client's sanity floor** (E-9b, CORE's ruling, 2026-10-12; audit note 2), a mainnet gate: the client implements
  the check in "For CLIENT" before any mainnet paid game.
- **The launch seed of the guard rate** (E-9c, CORE's ruling, 2026-10-12; audit of #312, note 4), a mainnet gate: the
  owner's deploy passes a launch rate computed from the launch LP, after the pool's fee; the launch is the multicall of
  "For CLIENT" (pool, LP, a stake-1 paid spawn); `Economy.rate()` is read and checked against the LP ratio before the
  client is opened; and the client refuses mainnet purchases while the rate is 0.
- **The mock-router gate** (from E1's audit), a mainnet gate: the mainnet price limit and partial fills are untested
  until a fork test against the mainnet router covers them (see "As built: E2" below). **Covered by E-9's fork test**
  (2026-10-12, "As built: E-9"): the limit `Economy` passes for its direction, a swap that reaches it, and a partial
  fill through `purchase`, on mainnet's Ekubo.
- **The route gap** (P-39, two mainnet gates). `MockRouter`'s quote is `Economy.quote_swap`; on mainnet the client
  quotes through Ekubo's API, which may answer with a route other than the pool `Economy` swaps through:
  - (i) the interim guard: the client refuses any route that is not the single hop through `Economy.pool()`. It is
    in place before any mainnet paid game;
  - (ii) the target: an on-chain quote through the router, by CORE after the E-9 fork test. **Done by E-9**
    (2026-10-12): `Economy.quote_swap` is the router's `quote_swap` through `Economy`'s own node, tested on the
    mainnet fork. Gate (ii) closes once CLIENT calls `Economy.quote_swap` on mainnet too. Guard (i) and the API
    quote can then go ("As built: E-9", "For CLIENT").
- **The dump/withhold gate** (P-34b, PM, 2026-10-09). Every input of the open day's mean is public, so a player
  may dump a low score or withhold a game to move the day's mean. E4 measures that strategy in `sim.py` at
  realistic volumes, including a thin day. If it pays, a floor goes in before any real-money game on mainnet: a score
  counts at least `prior / 4` in the day's mean. E2 has no code change for it.

### As built: E2 (`Economy`)

`contracts/src/systems/economy.cairo`, `contracts/src/economy/{curve,mean}.cairo` (D-25 A: `economy` moved to `systems/`). `curve` and `mean` hold the arithmetic as pure functions,
unit tested against the formulas above. `Economy` holds the storage, the calls and the events. Where the code
differs from the text above, or the text left the choice open, it is written here.

- **Entry points.**
  - `purchase(game_id, player, day, stake, price, referrer, min_out) -> R` and `record(game_id, score)` (P-34: no
    `in_day`): the game only (`set_game`, one shot, by the owner).
  - `settle(game_ids) -> minted`: anyone, from `(D + 2) x 86400` for a game of day `D` (P-34).
  - `configure(config)` and `set_pool(pool_key, sqrt_ratio_limit)`: the owner. `set_pool` lets the owner point the
    swaps at any PAVED/USDC pool, which is accepted trust (section 6; no code change).
  - Views:
    - `quote`, and `quote_swap` (P-35; since E-9, the router's `quote_swap` through `Economy`'s node, on `MockRouter`
      and on Ekubo's router alike; section 5);
    - `day`: hides only the aggregate (sum, weight and mean are 0 until the day closes). Every input of the open
      day's mean is public (`Purchased`, `Recorded`, `terms`), so the mean can be computed before the close
      (P-34b);
    - `terms`, with the purchase time, the score and `expired`;
    - `config`, `ema`, `rate`, `pool`, `addresses`, `owner`.
- **Who may call `configure`, and its bounds.** The owner named in the constructor calls it. The bounds are those
  of section 6, checked by `validate`: `burn_bps` 5,000 to 9,000; `sigma_bps` -3,000 to +5,000; `slope_bps`
  (`c`) 1,000 to 50,000; `cap` (`H`) 1 to 20; `target` (`T`) 100,000 to 10,000,000 PAVED. The constructor's
  configuration passes the same check. The referral (500 bps), the base price (2 USDC), the stake range (1 to 10)
  and the parameters of the mean are constants. The mean has no setter.
- **The owner configures, sets the pool, and upgrades (P-42).** `Economy` is upgradable in place by its owner
  (`upgrade`, OpenZeppelin's `UpgradeableComponent`), and the ownership moves in two steps (`transfer_ownership`,
  then `accept_ownership` by the new owner). An upgrade keeps `Economy`'s address, so `PavedToken`'s minter, set
  once, stays valid: **a fix of `Economy` after its deploy needs no new `PavedToken`**. The cost is trust: a new
  class can mint (`upgrades.md`, "Trust"; "Gates before a real-money game on mainnet").
- **Frozen terms.** A purchase freezes `R`, its time and the curve then in force (`sigma`, `c`, `H`) into the
  game's terms. A `configure` therefore applies to the next purchase only, the curve included. The time is packed
  in 40 bits in the same slot, in place of the day, which is derived from it.
- **The day and the expiry (P-34).** `purchase` refuses any day other than `now / 86400`. A day's prior is the EMA
  at its first purchase.
  - A `record` before `purchase time + 86400` adds the game to its purchase day's accumulator (scores of 100 or
    more).
  - A `record` from then on marks the game expired: it enters no mean, and `settle` pays it 0.
  - A day closes at its first `settle`, which is allowed from `(D + 2) x 86400`, once every game of the day has
    ended or expired. The day's mean is then fixed, and the day's average is pushed into the EMA once, with the
    day's weight capped at the max weight.
  - Days can close in any order. A push is clamped at 4x the EMA at that moment, which binds only if an earlier
    day closed late and lowered the EMA.
  - The check that the day is not closed in `record` stays as a defence. With the expiry it cannot bind: a close
    comes after every game of the day has expired.
- **`settle`** reverts on an unknown game, a game not recorded, or a day that cannot close yet. **A game already
  settled is skipped** (no mint, no event), so that a batch cannot be blocked by someone settling one of its games
  first.
- **Nothing is left behind.** In one call, `purchase` pays the referrer, transfers the quote to the router,
  calls `swap`, then `clear_minimum(PAVED, min_out)` and `clear(USDC)`. It then burns **its whole PAVED
  balance** and sends **its whole USDC balance** to the Vault. Tests check that `Economy` holds 0 and the router
  exactly its reserves after every purchase. A donation to `Economy` or to the router leaves with the next
  purchase: its USDC goes to the Vault, its PAVED is burned. `Purchased.burned` is the whole amount burned,
  donations included. **`R` and the guard's rate follow only what the swap paid out**, which is the PAVED leg of
  the `Delta` that `swap` returns. That output must itself be at least `min_out` (`'Economy: swap below
  min_out'`), so PAVED sent to the router cannot let a worse swap pass. `clear_minimum(PAVED, min_out)` still
  clears the router's whole balance. No balance is re-read to assert 0.
- **The margin goes to the Vault on every purchase**, in the same call, and never in a batch. The referral is
  taken out of the margin, so the burn stays at `BURN_BPS` (70 %) on every purchase (P-31). A referrer that is
  the player gets nothing. Checking that a referrer is a registered player is `Lobby`'s job (E3).
- **The threshold is in milli-points** (`mean x (10_000 + sigma) / 10_000`, with the mean x 1,000). The text
  above rounds it down to whole points. Keeping the milli-points is closer to `sim.py`.
- **The price guard.** The guard's initial rate is a constructor argument, in PAVED base units per USDC base
  unit x 1e18, and the constructor refuses 0. The deploy passes the launch rate **after the pool's fee**: 8e31 x
  0.95 = **7.6e31** (section 5; E3's deploy applies it). The rate moves at most once per block: it is packed with
  its last update's block time in one slot, as a `u128`, and the constructor refuses a larger rate. The first
  purchase of a block moves it, with its observation clamped to 10 % of the rate in both directions before the
  1/32 step.
- **`min_out_hint`** keeps its name, because CLIENT's stub reads it. It is an estimate (99 % of the burn quote at
  the guard's rate) and is never sent as `min_out`. At the launch rate after the fee, it stays under the swap's
  output for every stake (a test checks it). `quote_swap` gives the pool's quote (P-35).
- **Storage.** Each game's terms take one slot and its outcome another; the player is a third. The
  configuration, the EMA, the guard (its rate and the time of its last update) and each day's accumulator take one
  packed slot each.
- **Size.** See the table in the PR (`scripts/class-sizes.sh`, release profile). `Daily`, `Tutorial` and `Lobby`
  are unchanged.
- **Indexer.** The indexer reads only `Daily`, `Tutorial` and `Account`, so `Economy`'s events need no
  `IGNORED` entry. E3 decodes them.

**Gate (before any real-money game on mainnet; it stands after D-13 and P-39): the mainnet price limit and partial fills are
untested.**
`MockRouter` ignores `sqrt_ratio_limit` and always fills the whole input. On Ekubo, a swap that reaches the limit
fills only part of its input. `clear(USDC)` then returns the rest to `Economy`, which sends it to the Vault as
margin. The burn of that purchase then falls below 70 %, and its `R`, which follows the PAVED bought, is smaller.
`Economy` passes the constructor's `sqrt_ratio_limit` (meant as the extreme bound of the swap direction), so a
partial fill needs a drained pool. Before the owner's go for a non-local paid game, a fork test against the
mainnet router must cover the chosen limit and a partial fill (E-9). The mock was left unchanged. **Covered by E-9**
(2026-10-12). The text above holds on mainnet's Ekubo, with the figures in "As built: E-9".

**Gap: the mock's fee stays in its reserves.** `MockRouter` adds the whole input to its reserve, fee included,
as Uniswap v2 does. Ekubo and `sim.py` keep the fee out of the price curve. E4 recalibrates from real games'
scores, not from the mock's prices, so it does not need the mock changed. The difference is small: over the 9
purchases of the fixture, `sim.py`'s pool gives an `R` up to 230 ppm away from the mock's.

**Fixture against `sim.py`** (`test_fixture_matches_sim`). The inputs:
- the launch pool: 800,000 PAVED and 10,000 USDC, with the 1,000,000 initial supply;
- the decided configuration, the initial mean 3,980, and the guard's launch rate after the fee (7.6e31);
- two days of games, two days apart (P-34): the first is settled before the second's purchases, as `sim.py` does,
  and players keep their rewards (`sell = 0`).

The expected values are printed by `python3 -I -B scripts/montecarlo/fixture.py`. It imports `sim.py`'s
`payout_factor` and `Ema`, runs the purchase and day lines of `simulate`, and adds the price guard, which `sim.py`
does not model (E4 adds it there). The pool keeps its fee in its reserves, as the mock does; `--sim-pool` runs
`sim.py`'s pool instead, and measures the 230 ppm gap. The test's `expected()` table is the script's output. The
guard does not bind on this pool. The PAVED bought matches
to the base unit. `R` and the payout are within 120 ppm; the worst gap measured is 86 ppm. The gap comes from
`F`, which is in whole basis points: 1 bp of 1x is 100 ppm. The day means are 4,893.103 and 4,961.104 points
(sim: 4,893.103 and 4,961.105). The EMA after both days is 4,952.984 points (sim: 4,952.985).

| Game | Day | Stake | Referred | Score | `R`, sim (PAVED) | `R` gap | Payout, sim (PAVED) | Payout gap |
|---:|---:|---:|---|---:|---:|---:|---:|---:|
| 1 | 0 | 1 | no | 5,000 | 107.4611 | 6 ppm | 134.1863 | 6 ppm |
| 2 | 0 | 3 | yes | 2,000 | 328.6949 | 25 ppm | 0 | exact |
| 3 | 0 | 10 | no | 15,000 | 1,169.3069 | 86 ppm | 4,380.3275 | 86 ppm |
| 4 | 0 | 5 | yes | 50 | 557.2234 | 16 ppm | 0 | exact |
| 5 | 0 | 2 | no | 4,300 | 216.3582 | 28 ppm | 0 | exact |
| 6 | 1 | 4 | no | 6,000 | 439.0444 | 36 ppm | 648.8622 | 36 ppm |
| 7 | 1 | 7 | yes | 9,000 | 789.9019 | 75 ppm | 1,751.0902 | 75 ppm |
| 8 | 1 | 1 | no | 4,300 | 106.4087 | 81 ppm | 0 | exact |
| 9 | 1 | 6 | no | 800 | 669.8573 | 13 ppm | 0 | exact |

### As built: E3 (wiring)

`Daily`, `Lobby`, `Account`, `scripts/deploy.sh` and the indexer. Where the code differs from the text above, or the
text left the choice open, it is written here.

- **Spawn.** `Daily.spawn(stake: u8, referrer: ContractAddress, min_out: u256) -> u32` runs `Lobby.spawn(mode,
  stake, referrer, min_out)` by library call. For a Daily game, after the game is stored, `Lobby`:
  1. reads `Economy` from `Account.economy()` (zero: `'Lobby: economy not set'`);
  2. keeps the referrer only if it is non-zero, not the payer, and a registered player (`Account.player`); any
     other referrer is **ignored** (passed as zero, no referral), not refused, so a bad link never blocks a paid
     game. Reverse: the PM wants a refusal;
  3. pulls `stake x entry price` (the mode's price, 2,000,000) from the player straight to `Economy`
     (`transferFrom(player, Economy, P)`, made by `Daily`, so the approval target stays `Daily`);
  4. calls `Economy.purchase(game_id, player, now / 86400, stake, P, referrer, min_out)` with the game's own id.
  `Economy` checks the stake (1 to 10) and the price; a stake of 0 or 11, or a missing approval, reverts the whole
  spawn. A Tutorial spawn passes zeros and calls neither.
- **Game over.** Each way a Daily game ends (`build` through `Lobby.report(game_id, over)`, `discard`, `surrender`)
  calls `Economy.record(game_id, score)` after the quests and achievements, with the score of the tally. A Tutorial
  game over does not.
- **Prize.** `HostableComponent::spawn` no longer adds the entry to the tournament: the prize is sponsor-only
  (P-31). `sponsor` no longer requires a tournament that exists, since entries no longer create one: any day can be
  sponsored.
- Planned: D-20 removes the prize, `sponsor`, `claim` and the reclaim (`leaderboard.md`, "D-20: tournaments leave the code (planned)").
- **Registry.** `Account.set_economy(economy)` (owner, once, non-zero; event `EconomySet`) and `Account.economy()`.
  `Lobby` reads the `Account` address from the `paved` storage node, as `Store` does.
- **Price.** `constants::DAILY_TOURNAMENT_PRICE` is 2,000,000 (2 USDC, `economy::BASE_PRICE`, a test pins the two
  equal), so `entry_price()` returns USDC and the price of one stake unit, and `GameSpawned.price` is that unit.
- **Sizes.** `Daily` 72,607 CASM felts (88.6 %, the prototype's figure exactly), `Tutorial` 66,704, `Lobby`
  60,228, `Account` 3,203. `Economy` is unchanged by its two `expect`s.
- **Gas** (test profile, the L2 gas of one call, Mac, equal to Linux so far):
  - moves a0 to f: +170 each (+0.003 %);
  - closing moves g, h, k +1,464,150, i +1,110,270, l +1,470,760: the `Account.economy()` read and
    `Economy.record` (its outcome slot, and the day's accumulator unless the game expired);
  - Daily spawn 40,983,345 to 49,361,586 (+8,378,241, +20.4 %): `Economy.purchase` (the `transferFrom`, the swap
    through the router, `clear_minimum`, `clear`, the burn, the margin to the Vault, the terms, the guard), less the
    prize write that left; referred at stake 10: 50,387,496. Tutorial spawn 4,555,211 to 4,314,442 (-240,769, the
    prize read and write that left).
- **Deploy.** `scripts/deploy.sh devnet` deploys `MockUSDC`, `Token` (the old mock, kept while CLIENT still reads
  it), `PavedToken(deployer, deployer)`, `MockRouter` seeded with 800,000 PAVED and 10,000 MockUSDC, `Vault` with
  the owner's 200,000 PAVED (devnet: 200,000 - 1,000 x N) staked, `Economy` (the router's pool key, `sqrt_ratio_limit` 0 since the mock ignores
  it, the decided configuration, initial mean 3,980 points, launch rate 7.6e31), `set_minter(Economy)` (then
  `minter() == Economy` and `admin() == 0` are checked), `Account`, `Daily` with MockUSDC as its token,
  `Tutorial`, `Economy.set_game(Daily)` and `Account.set_economy(Economy)`. It refuses the `Faucet`, `MockRouter`
  and `Token` by name off devnet. The smoke buys a paid game at stake 1 with the client's `min_out` (99 % of
  `quote_swap`), surrenders it, plays the Tutorial, moves devnet's time to `(D + 2) x 86400` and settles the paid
  game; it then checks that the day has no prize, no leader, weight 0 and that the EMA did not move (P-24). The
  script deploys main-equivalent sources only; `--unmerged` runs a pull request's sources and writes the file to a
  temporary path, so the committed `devnet.json` is regenerated from main once E3 has merged.
  P-38 (devnet only): the deploy also transfers 1,000 PAVED to each predeployed account other than the deployer, out of
  the owner's stake (200,000 - 1,000 x N staked, the pool unchanged at 800,000), records them as `test_paved` in
  `devnet.json`, and refuses the step off devnet; there is no minting faucet.
- **Every Daily game over calls `Economy.record`, and fails if it reverts.** That is a constraint on any later
  upgrade or migration of `Daily` or of `Economy`: a `Daily` that keeps its games must keep an `Economy` that records
  them (a new `Economy` needs `set_game` for that `Daily`, and `Account.set_economy` is one shot), or the games in
  flight can no longer end.
- **Unclaimable prize (P-37, amended by P-37b, PM, 2026-10-09).** After a day nobody ranked in (nobody played, or
  every score 0), its sponsors take back what each put in, through a sponsor-only reclaim:
  - `Daily.claim(day, 0)`: rank 0 is the sponsor's reclaim, run in `Lobby`. A dedicated `Daily.reclaim(day)` would
    put `Daily` at 72,799 CASM felts, measured, past its 72,607 bound; rank 0 was an invalid rank, so `Daily`'s
    code is unchanged;
  - the ranks' rewards are those of main: rank 1 takes the shares of the empty ranks (P-37b). A day with a ranked
    game therefore has nothing to reclaim, and a sponsor's reclaim reverts (`'Tournament: nothing to reclaim'`);
  - on an empty top the whole prize is unclaimable, and pro rata to what each sponsor put in is exactly what it put
    in: the reclaims add up to the prize, with no dust;
  - each sponsor's contribution per day is stored (`HostableComponent.sponsorships`, one slot per sponsor and day,
    written by `sponsor`). A reclaim sets it to 0 before the transfer; a second reclaim, a non-sponsor and a reclaim
    before the day is over revert;
  - event `Reclaimed { tournament_id (key), sponsor (key), amount }`, declared by the `Lobby` class and emitted from
    `Daily`'s address;
  - cost (one call, test profile): `sponsor` 1,688,689 to 1,866,909 (+178,220, the sponsor's slot), a rank's
    `claim` 1,920,578 to 1,940,478 (+19,900, the rank-0 branch), a reclaim 1,534,868. `Lobby` 60,228 to 60,996 CASM
    felts.
  - Planned: D-20 removes the reclaim with the prize; the funds left in `Daily` are reported first (`leaderboard.md`, "D-20").
- **Indexer.** `Economy` is a fourth address (`contracts.Economy`, required). `Purchased`, `Recorded`, `DayClosed`
  and `Settled` are stored and served in API v1 (appended fields; amounts as decimal strings, P-19);
  `EconomyConfigured`, `PoolSet`, `GameSet` and `EconomySet` are ignored.

### As built: S-1 (Sepolia, D-16, P-39)

`scripts/deploy.sh sepolia`: Starknet Sepolia for the playtests that calibrate E4. No contract of the game or of the
economy changed.

- **The devnet economy path** (P-39). `MockUSDC` and `MockRouter` (800,000 PAVED and 10,000 USDC, 5 % fee, launch rate
  7.6e31, `sqrt_ratio_limit` 0), so `Economy.quote_swap` is the quote path on Sepolia as on devnet. No Ekubo wiring.
  `deploy.sh` refuses the `Faucet` (`MockUSDC` before D-25 B) and `MockRouter` by name on mainnet only, and the old mock `Token` off devnet.
- **The bounded faucet** (S-1's audit, findings 1 and 2).
  - `Faucet.mint` mints at most 10,000 USDC per call (`MINT_CAP_PER_CALL`), and at most 20,000 USDC per recipient
    in total (`MINT_CAP_PER_ADDRESS`, counted in `minted(account)`). The cap is cumulative: spending the USDC does
    not reopen the faucet. A balance cap would let one account mint without limit by spending between mints, and,
    through `MockRouter`'s permissionless swap, buy most of the pool's PAVED.
  - The constructor premints exactly the pool's 10,000 USDC (`PREMINT`) to the account that sends the deploy
    transaction (`get_tx_info`; through the UDC, the constructor's caller is the UDC, not the deployer). The premint
    is outside the caps, not counted, and the only way past them.
  - So nobody can push the deployer to the caps before `deploy.sh` funds the pool. The smoke mints its 2 USDC only
    when the deployer holds less.
  - *As built (D-25 B):* `MockUSDC` is `Faucet` (`contracts/src/systems/faucet.cairo`, interface `IFaucet`, errors
    `Faucet: over the call cap`, `Faucet: over the address cap`). The caps and the premint are unchanged, and `mint`
    is open to anyone, within the caps. Mainnet is kept out twice: the constructor refuses chain id `SN_MAIN`
    (`Faucet: not on mainnet`), and `deploy.sh` refuses the Faucet on mainnet by name. The deployments file still
    keys it `MockUSDC` until the fresh deployment (D-25 F).
  - A test deploy has no transaction account, so it gets no premint, and the other tests are unchanged.
  - The per-call cap is the pool's 10,000 USDC rather than a smaller figure, because the existing tests mint 10,000
    USDC in one call (`deploy_economy`, the router and economy setups).
  - **Gas.** The count is a storage write per faucet mint, about 667k l2 gas. Every test budget is a measured figure,
    so 84 rise:
    - most e2e tests by about 3.34M (five setup mints);
    - the goldens' ceilings by 55k to 571k (their expected values are unchanged);
    - `test_differential_gas_scenarios_a0_a_b` by 5.11M.
  - The gas of the moves is unchanged (the move-gas tests pass on their budgets), and no game contract changed.
- **Wiring and stake** as on devnet: the owner's 200,000 PAVED staked before `Economy.set_game`, then
  `set_minter(Economy)`, `minter() == Economy` and `admin() == 0` checked. P-38's test PAVED is devnet only, so the
  stake is the whole 200,000. The seed is unchanged (D-13).
- **The smoke** leaves test-sized traces on Sepolia (`contracts/deployments/README.md`, "Sepolia"); the day's figures
  are untouched (P-24). Its paid game is settled by the keeper, since Sepolia's time cannot move.
- **Phase 2** (the deployment and `sepolia.json`) waits for the signing choice (README, "Signing on Sepolia").

### As built: E-9 (on-chain quote through the router, mainnet fork test)

`contracts/src/systems/economy.cairo`, `contracts/src/economy/ekubo.cairo`, `contracts/src/mocks/router.cairo`, and the fork test
`contracts/src/tests/economy/fork.cairo` (opt-in, out of `ci`: `docs/programme/OPERATIONS.md`, "Checks that gate a
merge").

- **`Economy.quote_swap(usdc_in: u256) -> u256`** keeps its signature and its refusal above `u128` (`'Economy:
  amount too large'`). It builds the same `RouteNode` as `purchase` (the stored pool key, `sqrt_ratio_limit`,
  `skip_ahead: 0`), calls the router's `quote_swap(node, TokenAmount { USDC, +usdc_in })`, and returns the
  magnitude of the PAVED leg of the `Delta`.
  - **It refuses a partial fill** (E-9's audit, F1). When the USDC leg is below `usdc_in`, it reverts with
    `'Economy: partial fill'`, rather than returning the PAVED of the part filled. A `min_out` taken from that PAVED
    would let a partly filled purchase pass: the player pays the full price, most of the burn share goes to the
    Vault, and `R` collapses. It does not return 0 either, since a `min_out` of 0 accepts any fill. A full fill
    quotes as before; `MockRouter` always fills the whole input, so devnet and Sepolia are unaffected. A zero output
    of a full fill (1 base unit, all fee) still quotes 0.
  - **It checks that the PAVED leg is paid out** (negative or zero) before reading its magnitude (F2;
    `'Economy: wrong delta'`). `swap` keeps reading the magnitude unchecked: the same check there would touch the
    purchase path and its gas budgets, so it is deferred.
  - **A spot quote, not an oracle** (F4): it reads the pool's state of the moment, which anyone can move within a
    block. No contract should use it as a price.
- **`purchase`'s swap is unchanged**, byte for byte in `Economy.swap` and `MockRouter.swap`. A first version shared
  helpers with the quote and cost 1,223 more L2 gas per paid spawn, which broke 58 gas budgets, the goldens' among them.
  No gas budget changed.
- **`IRouter`** (`ekubo.cairo`) declares `quote_swap` next to `swap`, ABI-compatible with mainnet's router.
- **`MockRouter`** implements `quote_swap` with the answer of its former `quote`: the `Delta` that `swap` would
  return at the current reserves (input positive, output negative), the same pool and exact-input checks. Unlike
  `swap`, it answers a zero output instead of reverting. **`quote(token_in, amount_in)` is removed**: only the
  contract tests used it, never the client, `deploy.sh` or the indexer. The devnet goldens and fixtures are
  unchanged (`test_quote_swap_is_the_router_quote` keeps the launch pool's 1.4 USDC figure,
  106,385,850,681,859,312,711 base units).
- **The fork test** reads mainnet at block **16,265,000** through `https://api.cartridge.gg/x/starknet/mainnet/rpc/v0_10`
  (public, no key; `MAINNET` in `contracts/Scarb.toml`). Ekubo's core `0x00000005dd3d…325b4b`, positions
  `0x02e0af29…184067`, router `0x0199741822…737e`. USDC is Circle's native USDC `0x033068f6…b35fb` (FiatToken). The
  test mints it through the on-chain master minter, a controller and a minter. Two pools:
  - **USDC/STRK** at 0.05 % (`fee` `0x20c49ba5e353f80000000000000000`, tick spacing 1,000, no extension; USDC is
    token0). `Economy` is deployed on the fork with STRK in PAVED's place. STRK cannot be burned by `Economy`, so its
    `burn` is mocked.
  - **PAVED/USDC at Paved's own key** (5 %, tick spacing `0x56a4c`, no extension), created on the fork with a real
    `PavedToken`. It has one thin position (1 USDC and 100 PAVED offered, across two tick spacings around ~74 PAVED
    per USDC) and the real burn.

| Fork test | Result |
|---|---|
| Quote equals swap (`Economy.quote_swap`, the router's `quote_swap`, then a real `swap` through the same node; each swap moves the pool before the next) | **Exact** for every amount: 1.4 USDC: 13.766895061051357059 STRK; 14 USDC: 137.668396505738371527; 1,000 USDC: 9,830.436030943356895424; 100,000 USDC: 953,844.733858368601391341. Full fills |
| `Economy`'s limit for USDC in | USDC is token0 here, so USDC in lowers the price: the extreme is `MIN_SQRT_RATIO` (18,446,748,437,148,339,061). A limit of 0 quotes 14 USDC the same as that extreme (observed, not read in the router's source; `deploy.sh` passes 0). A limit on the wrong side (`MAX_SQRT_RATIO`) makes every quote and every purchase revert in core (`'LIMIT_DIRECTION'`) |
| A swap that reaches the extreme limit | 2^127 USDC base units: the router quotes a partial fill (`Economy.quote_swap` refuses it, F1): the pool takes 3,424,624.581210 USDC and pays 5,659,986.089174472338777871 STRK. The swap does exactly that, and core's price ends at `MIN_SQRT_RATIO`. It does not revert |
| Partial fill through `purchase`, USDC/STRK, a limit set 1e-6 below the price by `set_pool` | `Economy.quote_swap(14 USDC)` reverts (`'Economy: partial fill'`, F1). A purchase sent anyway with an explicit `min_out` (the router's own partial quote less 1 %), stake 10 (14 USDC burn quote): the pool takes 3.298987 USDC and pays 32.440569955451756808 STRK, equal to the router's quote; the price ends at the limit. `clear(USDC)` returns 10.701013 USDC; the Vault gets 16.701013 USDC (the 6 USDC margin plus the rest). `Purchased.burned_quote` stays 14 USDC. `R` = `reference(guarded(out, 14 USDC, rate), 10, factor)`; here `R` is 0, since STRK's supply is far above the target |
| Partial fill through `purchase`, thin PAVED/USDC at `Economy`'s extreme limit | `Economy.quote_swap` reverts (F1). A purchase sent anyway with an explicit `min_out`, stake 10: the pool takes 1.257015 USDC and pays 74.384152412515867182 PAVED, equal to the router's quote; the drained pool's price ends at the limit (here `MAX_SQRT_RATIO`, USDC being token1). The burn is 6.3 % of the price instead of 70 %; the Vault gets 18.742985 USDC; the PAVED bought is burned; `Economy` and the router hold no PAVED after. `R` = 81.822567653767453900 PAVED |
| The quote of a swap that would revert | `quote_swap` needs no funds: 1,000,000 USDC unpaid on the router quotes normally, while the same `swap` reverts in USDC's transfer (`'Transfer amount exceeds balance'`). Where core itself reverts (`'LIMIT_DIRECTION'`), the quote reverts with core's reason. An input of 0 quotes 0 |

What the partial fill confirms, and one effect the text above did not name:

- As the gate paragraph of E2 says: the unswapped USDC goes back through `clear(USDC)` to the Vault as margin, the
  burn falls below 70 %, and `R` follows the PAVED bought against the whole burn quote, so it is smaller.
- **Known effect: the guard's rate reads a partial fill as a bad price** (CORE's decision, 2026-10-12: no code
  change in E-9, since the fix would touch `purchase`'s path and its tight gas budgets; on E4's calibration backlog).
  `next_rate(rate, bought, quote)` divides the PAVED bought by the whole quote. The observation of a partial fill
  falls below `rate x 10/11` and is clamped there, so the rate steps down by **about 0.28 %** (once per block).
  Every partial fill lowers the guard by one clamped step. A partial fill needs the pool driven to the limit: a
  drained pool at `Economy`'s extreme limit, or a near limit set by `set_pool`.

The mainnet inputs (the router, the limit, `set_pool` not checking the side) are in "Gates before a real-money game
on mainnet".

- **`set_router(router)`** (CORE's decision, 2026-10-12, for the Sepolia path). The owner only; it refuses the zero
  address (`'Economy: zero address'`). It writes the router used by every later swap and quote, and emits
  `RouterSet { previous, router }`. The view `router()` reads it, as `addresses().router` does. It adds no trust:
  the owner can already replace the class (`upgrade`). The new router serves the stored pool key and limit, so a
  router with another key needs a `set_pool` after it. **The indexer must ignore `RouterSet`** before any
  `set_router` on a network it follows, since it refuses an unknown event. E-9 adds it to `IGNORED`
  (`packages/indexer/src/events.ts`), so the indexer that follows a network must run that version before any
  `set_router` there.

**Sepolia (an operator procedure for a later step; nothing is sent by E-9).** Sepolia runs `Economy` with a
`MockRouter` that has `quote` and no `quote_swap` (`contracts/deployments/sepolia.json`). `MockRouter` is not
upgradable, and an `Economy` upgrade alone breaks Sepolia's quote: the new `quote_swap` calls the old mock's missing
entry point. The path that keeps the playtest data (the games, the days, the EMA, the guard, the Vault's stakes):

1. Before anything, the indexer that follows Sepolia ignores `RouterSet` (above).
2. Declare the new `Economy` and `MockRouter` classes.
3. Deploy a new `MockRouter(PAVED, USDC)` and seed it with `add_liquidity`. The old mock's reserves (800,000 PAVED,
   10,000 USDC at the launch) stay locked in it: nobody can remove liquidity. On Sepolia all 1,000,000 PAVED went to
   that pool and the deployer's 200,000 stake, so the new pool's PAVED comes from an unstake of the deployer's Vault
   stake. These are test tokens on the test network, so this is CORE's step, not an owner's act (CORE, 2026-10-12).
   **Sepolia only; on mainnet the pool is Ekubo's and none of this applies.** Seed at the old pool's current ratio
   (`reserves()`) so that the guard's rate still matches the pool.
4. In **one multicall** of the owner's account: `Economy.upgrade(new class hash)`, then `Economy.set_router(new mock)`,
   then `Economy.set_pool(new mock's pool_key(), 0)`. The class replaced by `upgrade` serves the calls that follow it
   in the same transaction, so no block sees the new class with the old mock. The new mock's key is the old one
   (same tokens, same constants), and `set_pool` re-states it.
5. Update `contracts/deployments/sepolia.json` (the new `MockRouter` address and the class hashes), then check:
   `Economy.router()` is the new mock, `Economy.quote_swap(1400000)` answers the new mock's `quote_swap`, and one
   paid spawn passes with `min_out` from it.

`scripts/deploy.sh` needs no change for fresh devnet and Sepolia deploys: the constructors and the address flow are
unchanged, and its smoke already calls `Economy.quote_swap`. The procedure above is not scripted (OPERATIONS,
"Sepolia").

**For CLIENT** (`client-economy.md` is CLIENT's; the notes are in the PR):

- On mainnet, take `min_out` from `Economy.quote_swap(burn_quote)` minus the slippage, as on devnet and Sepolia.
- Drop Ekubo's quoter API, and drop guard (i), the single-hop route check. The on-chain quote is the purchase's
  own route.
- **A revert of `Economy.quote_swap` means "the pool cannot fill this purchase now"** (`'Economy: partial fill'`, or
  any revert of the router). The client shows it to the player and sends nothing: no purchase without a quote, and
  never a `min_out` of 0.

**Ruling 1: a sanity floor against the guard rate** (E-9b, CORE, 2026-10-12; CLIENT's audit of #310, note 2).

- **Why.** The client's `min_out` comes from `Economy.quote_swap`, a spot quote. A pool pushed before the player
  quotes (someone buys PAVED first) is accepted as it is, and the player's slippage does not catch it: the player's
  burn buys fewer PAVED and their `R` falls.
- **The check.** Let `implied = burn_quote x rate / RATE_SCALE`, where `rate` is the contract's guard rate (the EMA of
  PAVED per USDC that `purchase` uses). Compare the quote with it:
  - `quote_swap(burn_quote) >= 90 % of implied`: no warning;
  - below 90 %: the client **warns and asks for an explicit confirmation**, showing both figures. It does not refuse
    on its own.
- **Why a warning and not a refusal.** The guard rate moves only with purchases: at most about 0.31 % up and 0.28 %
  down per block, weight 1/32. After a genuine rise of the PAVED price with few purchases, the spot quote sits
  honestly below `implied`. A hard refusal would then block every purchase, and since only purchases move the rate,
  the client would never recover by itself.
- **The other direction.** A quote above `implied` (PAVED cheaper, the self-sandwich direction) needs no client check:
  on chain, the guard already caps `R` at `quote x rate x 1.10`.
- **Interaction with the partial-fill effect (E4 backlog).** None that matters:
  - since E-9's fix loop, `quote_swap` reverts on a partial fill, so the client never sends a purchase the pool can
    only partly fill;
  - a partial fill can still happen if the pool moves between the quote and the transaction, but `min_out`, taken
    from a full-fill quote, then makes the purchase revert;
  - each partial fill that does land moves the rate down by one clamped step (about 0.28 %). That lowers `implied`,
    which loosens the floor and never tightens it.
- **Reversal.** E4's calibration, or a measured false-warning rate on mainnet, may move the 90 %. A refusal would need
  an on-chain way to move the rate other than purchases.

**Ruling 2: the router pin** (E-9b, CORE, 2026-10-12; audit note 3).

- **The address to pin on mainnet:** `0x0199741822c2dc722f6f605204f35e56dbc23bceed54818168c4c49e4fb8737e`.
  - It is Ekubo's "Router V3.0.13", the newest router in Ekubo's published Starknet contract list
    (`EkuboProtocol/docs`, `src/content/docs/reference/contracts/starknet.md`).
  - E-9's fork test proved it at block 16,265,000: it has `quote_swap`, callable from a contract.
  - Router V3.0.3 (`0x04505a9f06f2bd639b6601f37a4dc0908bb70e8e0e0c34b1220827d64f4fc066`, Nums' router) has no
    `quote_swap` and must not be used.
- **The client check.** On mainnet, the client reads `Economy.router()` and refuses to quote or send unless it is that
  address. On devnet and Sepolia it is the mock of the deployment file.
- **No on-chain pin.** Neither a constant in `Economy` nor a `set_router` restricted on mainnet. The reasons:
  - the owner can already `upgrade` Economy, so an on-chain pin binds nobody who could misuse `set_router`;
  - a constant would break devnet and Sepolia, which run on the mocks, or it would need a network flag and more code
    in `Economy`;
  - a future Ekubo router migration would then need an upgrade instead of a `set_router` and a client release.
- **Mainnet gates:** the owner's deploy sets this router; the fork tests are re-run against it before the go; a newer
  router means a fork re-run by CORE before any `set_router`, and CLIENT updates the pin in the same release (see the
  gates list).

## 9. Games as NFTs (D-11, amended D-11b)

The owner's decision, relayed by the PM: every game is an NFT of its own ERC721 contract, `Collection`, with token
id = game id, so that games are visible in a standard way in any wallet. One day the image will be the board itself
(an on-chain render, a later task). **D-11b makes every game NFT non-transferable (soulbound), paid games
included**, and drops D-11's owner checks, transfer-time payouts and Transfer indexing.

### Design

- **Who owns a game never changes.** The player bound at spawn (`game.player_id`, the caller of `spawn`, a
  registered `Account`) is the token's owner for the game's whole life. No action calls `owner_of`: `build`,
  `discard`, `surrender`, game over and claim keep checking the player as today. **`Daily`'s move code and gas are
  unchanged** (measured below), so P-27's margin is untouched.
- **Mint at spawn, from `Lobby`.**
  - `Lobby.spawn` runs as `Daily` or `Tutorial` (library call), so the `Collection` sees `Daily` or `Tutorial` as
    its caller, the two minters.
  - The token goes to the player. It is a plain mint, not a "safe" mint, so there is no `on_erc721_received` callback
    into the player's account during a spawn.
- **Token ids.** `Daily` and `Tutorial` each count their own game ids (`store.uuid()` in their own storage), so the
  same id exists twice. A Daily game's token id is its game id. A Tutorial game's token id is `2^32 + game id`
  (Glitchbomb reserves a range the same way, `REWARD_OFFSET`). The `Collection` routes `mint` and `token_uri` by that
  range.
- **Soulbound.**
  - `transfer_from`, `safe_transfer_from`, `approve` and `set_approval_for_all` revert (`Collection: soulbound`) for
    every token.
  - `get_approved` is always zero and `is_approved_for_all` always false.
  - There is no burn.
- **`token_uri` (and `tokenURI`).** It returns `data:application/json;base64,` + base64 of:
  ```json
  {"name":"Paved Games #<id>","description":"A game of Paved.","attributes":[
    {"trait_type":"Score","value":<score>},{"trait_type":"Over","value":<true|false>},
    {"trait_type":"Day","value":<start_time / 86400, the tournament day>}]}
  ```
  It reads the `game` view of `Daily` or `Tutorial` by the token's range. There is no `image` until the board
  render; wallets show their placeholder. The prototype's output decodes to exactly this JSON (test p below).
- **How `Lobby` finds the `Collection` without touching `Daily` or `Tutorial`.** Both already know the `Account`
  contract (`store.account`, read at every spawn).
  - `Account` gains the `Collection` address: `set_collection`, owner only, one shot, plus a `collection()` view.
  - `Lobby` reads it at spawn.
  - The alternative, a constructor argument of `Daily` and `Tutorial`, was measured at +92 felts in `Daily`.
- **Deploy.** `Account`, then `Collection(owner)`, then `Daily` and `Tutorial`. Then, as the owner:
  `Account.set_collection(collection)` and `Collection.set_minters(daily, tutorial)`, each one shot.

### Measured

Prototype on main `f6545ba` (exported with `git archive` outside the worktree, not committed):
- `contracts/src/systems/collection.cairo` as designed above: our own minimal ERC721, no OpenZeppelin dependency,
  SRC5 and the camelCase twins included;
- the `Account` registry and the mint in `Lobby.spawn`.

Sizes come from `scripts/class-sizes.sh` (release, `RAYON_NUM_THREADS=1`, `prlimit --as=8589934592`). Gas comes from
the gas suite in the test profile (the CI's): `snforge test gas:: --max-threads 1` under the same cap, peak RSS
5.2 GB. Three tests were added to both the prototype and a copy of main:
- n: a second Daily spawn;
- o: a Tutorial spawn;
- p: the token's owner, the soulbound reverts and `token_uri`.

| Class (CASM felts, release) | main | with NFTs | Change |
|---|---:|---:|---:|
| `Daily` | 72,424 | **72,424** | **0** |
| `Tutorial` | 66,689 | **66,689** | **0** |
| `Lobby` | 58,636 | 58,986 | +350 |
| `Account` | 2,879 | 3,329 | +450 |
| `Collection` (new) | | 13,070 (16.0 %) | |

| L2 gas (test profile) | main | with NFTs | Change |
|---|---:|---:|---:|
| a0, a, b, c, d, e, f (moves), l (game over on `build`) | 5,626,085 ... 6,111,335 | identical to the unit | 0 |
| g, h, i, k (closing moves by `surrender`), j (view) | 2,060,599 ... 370,628 | identical to the unit | 0 |
| n: Daily `spawn` | 40,983,345 | 41,821,255 | **+837,910 (+2.0 %)** |
| o: Tutorial `spawn` | 4,555,211 | 5,399,911 | **+844,700 (+18.5 %)** |
| p: `token_uri` (a view, free off chain) | | 22,359,558 | |

What the mint pays: one view call to `Account`, one call to the `Collection`, two new storage slots (owner, balance)
and the `Transfer` event. These parts were not measured one by one.

Test p also checks that `transfer_from` and `approve` revert for the owner's own token. The implementation tests
every entry point and every token (E5).

`token_uri` is heavy because of the base64 in Cairo. That matters only to a contract that calls it; wallets read it
off chain. A `data:application/json;utf8,` URI would skip the base64, but percent-escaping is then needed for the
quotes and braces, and support for it is less certain than for base64.

### What wallets need, and what was found where

- **ERC721 through SRC5, not EIP-165.** Starknet's ERC721 declares its interfaces with SRC5. The ids are
  OpenZeppelin's:
  - `ISRC5_ID = 0x3f918d17e5ee77373b56385708f855659a07f75997f365cf87748628532a055`;
  - `IERC721_ID = 0x33eb2f84c309543403fd69f0d0f363781ef06ef6faeb0131ff16ea3175bd943`;
  - `IERC721_METADATA_ID = 0xabbcd595a567dce909050a1038e055daccb3c42af06f0add544fa90ee91f25`.

  They come from `openzeppelin_interfaces` 2.2.0 (`src/introspection.cairo`, `src/token/erc721.cairo`, in the Scarb
  cache of the VPS) and OpenZeppelin's Cairo docs (https://docs.openzeppelin.com/contracts-cairo/0.10.0/erc721).
  **Yes, they must still be claimed**: a soulbound token still implements the ERC721 read surface, and
  `supports_interface` answers true for all three (prototype).
- **The camelCase twins.** OpenZeppelin ships `IERC721CamelOnly` and `IERC721MetadataCamelOnly` (`balanceOf`,
  `ownerOf`, `tokenURI`), because older Starknet wallets and indexers call them. The prototype exposes the read ones.
- **Wallets list NFTs from indexers that follow the standard `Transfer` event.** The mint emits
  `Transfer(from: 0, to, token_id)` with all three fields as keys, OpenZeppelin's layout. Without it the token may
  never show.

  **No official document of Ready (ex-Argent) or Braavos was found** that lists what a contract needs to be
  displayed. The points above are pieced together from OpenZeppelin's docs and community templates (for example
  https://github.com/nvthaovn/Starknet-ERC721-Cairo-1, which claims ArgentX, Braavos, Starkscan, Element, Unframed and
  Pyramid). A devnet cannot prove it, since the wallets' indexers do not watch it. The check is on the owner's first
  public deploy.
- **Metadata JSON** follows the ERC721 metadata schema as OpenSea documents it (https://docs.opensea.io/docs/metadata-standards):
  - `name`, `description`, `image`, and traits under `attributes` (`trait_type`, `value`);
  - a contract may return the JSON on chain, which is the `data:application/json;base64,` form.
- **Soulbound display.**
  - Ethereum has ERC-5192 (https://eips.ethereum.org/EIPS/eip-5192): `locked(tokenId)`, `Locked` and `Unlocked`
    events, detected through EIP-165. Its own discussion notes that marketplaces follow the events, not the view.
  - **No Starknet (SNIP or SRC5) equivalent was found.** A Starknet wallet therefore shows a game as an ordinary NFT,
    and a transfer started from the wallet reverts with `Collection: soulbound`.
  - Adding a `locked()` view with no recognised interface id would buy nothing today, so it is left out until a
    Starknet standard exists.

### Identity, leaderboard, quests, indexer, client

- **Identity is unchanged.** The player is the caller of `spawn` (a registered `Account`) and stays the token's
  owner. The leaderboard, the quests and achievements, and the `Account` names are unchanged.
- **Indexer.** It adds the `Collection` address and reads only its mints, `Transfer` with `from = 0`, which give the
  token id of each game. A `Transfer` with `from != 0` cannot happen; if one appears, the indexer halts, as for any
  event its rules exclude (a contract changed under it). "My games" is unchanged: by player, as today. The new
  event comes in the same lot as the contract (O-39).
- **Client.** Nothing is required. It may link a game to its token (contract address and token id).
- **`Lobby`.** It holds the mint, in `spawn`, and that is its only change. `Daily` and `Tutorial` hold nothing of it.

### As built: E5b (mint at spawn)

- **Registry.** `Account.set_collection(collection)` (owner, once, non-zero, event `CollectionSet`) and the view
  `collection()`, as `set_economy`.
- **Mint.** `Lobby.spawn` ends with the mint: `Collection.mint(caller, token_id)`, where `token_id` is the game id the spawn
  just drew (Daily) or `2^32 + game id` (Tutorial). It is the last step, after the purchase, so a paid spawn that fails
  keeps its earlier reason. The id is never an input: no entry point of `Daily`, `Tutorial` or `Lobby` takes one or calls
  `mint` for a caller (`tests::e2e::mint`). Without a collection in `Account` the spawn reverts with
  `'Lobby: collection not set'` and leaves no game.
- **Upgrade trust.** The owner can upgrade `Account`, so the one-shot `set_collection` and `set_economy` bind only within one
  class: an upgrade is an owner act (upgrade trust).
- **Minters.** `Collection.set_minters` refuses `daily == tutorial` (`'Collection: same minter'`), on top of its one shot.
- **Deploy.** `scripts/deploy.sh devnet` deploys `Collection(owner)`, then as the owner calls `Account.set_collection` and
  `Collection.set_minters(Daily, Tutorial)`; `devnet.json` gains `contracts.Collection`; the smoke reads `owner_of` and
  the decoded `token_uri` of a finished Daily game and a running Tutorial game.
- **Indexer.** See `docs/architecture/indexer.md`, "As built (P8 E5b)".
- **CLIENT.** A game's token is `(contracts.Collection, token_id)`, `token_id` from `GameRow.token_id`; `Daily.spawn` now
  needs the collection wired on the `Account` of the deployment (the devnet deploy does it).
- **Measures.** Class sizes, spawn gas and the budgets the mint raised: see the PR.

### Security audit (OPERATIONS)

D-11b removes the ownership checks, so the audit covers what remains:
- the minter check by id range (only `Daily` mints Daily ids, only `Tutorial` mints Tutorial ids);
- the one-shot owner setters (`Collection.set_minters`, `Account.set_collection`);
- no transfer path at all: the four entry points revert, and there is no internal transfer;
- no burn;
- no receiver callback at mint;
- `token_uri` is read-only and calls only the two game contracts' views;
- `Account`'s new storage does not overlap the player storage of the `paved` storage node.

### For the record: D-11 as first written

These were measured before D-11b, on the same base, and are kept in case transfers come back.

- **The owner check of Glitchbomb** (`owner_of` on every action, `Play.assert_caller_is_owner`) puts one external
  call into `build`. Measured:
  - +239,330 L2 gas on every move (a: 5,112,405 -> 5,351,735, +4.7 %; l: +3.9 %; two gas ceilings fail);
  - `Daily` +339 felts.
- **A cached owner** (the `Collection` rewrites `game.player_id` through a `Daily.transfer_game` hook at each
  transfer) kept every move identical to main, at a cost of `Daily` +333 felts (+241 for the hook's wrapper).
- D-11b makes both unnecessary.
