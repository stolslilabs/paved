# Contract ABIs

`Challenge.json`, `Setup.json`, `Token.json`, `Faucet.json`, `MockRouter.json`, `PavedToken.json`, `Vault.json`,
`Economy.json` and `Collection.json` are the ABIs (the `abi` array only) of the native Starknet contracts,
taken from `target/dev/paved_<Contract>.contract_class.json` and pretty-printed. The client imports them from here.
`Setup.json` is the quests and achievements system (D-24): the definitions, the reporter allowlist, the report `Challenge`
makes at each game over, the tutorial claim, and every quiver event (`docs/architecture/public-interface.md`,
"Breaking change D-24"); since D-25 E it also holds the wiring (`set_economy`, `set_collection`, `wiring`, with
`EconomySet` and `CollectionSet`). `Account.json` went with D-25 E (a player is the wallet address, `Account` left the systems;
"Breaking change D-25 (E)"): its history is in git (`git show aff59e06:contracts/abis/Account.json`). `Tutorial.json` and `Lobby.json` went with D-21 and D-24 (the tutorial is off chain, the
`Lobby` class ended): their history is in git (`git show 38f1c959:contracts/abis/Tutorial.json`). `Faucet.json` is the
ABI of the USDC that `Challenge` charges on devnet (`token` and `contracts.MockUSDC` in `deployments/devnet.json`);
`Token.json` is the old mock ERC20, not USDC. `MockRouter.json` is the Ekubo router stand-in, devnet only.
`Collection.json` is the soulbound game NFT. `Matchmaker.json` is the PvP matchmaker (#639, `docs/architecture/matchmaker.md`): the pool,
the opponent draws, the shields and the crowns, and since #644 the leagues and seasons (`docs/architecture/leagues.md`); no
deployment and no client reads it yet. `Setup.json` gains `ISetupLeague` (#644: the league credits, the PvP missions'
report and ledger). `Rewards.json` is the village rewards and tiers (#642, `docs/architecture/village-rewards.md`): the
grant, the offer drawn on the VRF, the claim (place, merge or Cobbles), the copies and tiers; no deployment yet, as
`Village`. `Setup.json` gains `ISetupRewards` (the grant's wiring, `credit_reward`) and the skins' minimum tier
(`set_skin_tier`, `skin_tier`). `Arena.json` is the PvP attacks (#643, `docs/architecture/pvp-attacks.md`): the start, each move
drawn on the VRF, the surrender, the attacks, decks and moves; no deployment yet, as `Matchmaker`. `Matchmaker.json` gains
the hold of an attack's 0-star cost (`held`, `CrownsHeld`, `CrownsReleased`), `Village.json` the snapshot's `parcel_of`.

Since #1182 (Contracts v2 A4) `Setup.json` is gone: `Account.json` is what a player owns (the purse: cobbles and XP, the
level, the packs, `IPurse` for the systems that credit or spend) and `Missions.json` the quests and achievements (the
definitions, the reports, the claims and credits, the league tallies). The skins are in `Avatar.json` (`IAvatarSkins`), and
`Challenge.json` holds its own wiring (`IChallengeWiring`). The old `Setup.json` is in git (`git show
c7af2293c:contracts/abis/Setup.json`); the old `Account.json` of D-18 to D-25 E is a different contract with the same name.

Since #1187 (Contracts v2 B3) `Rewards.json` is gone: the chests are `Account`'s (`IAccountChests`, the chest of
`ISpoils::grant`), and `Missions.json` loses `IMissionsRewards`. The old `Rewards.json` is in git (`git show
2b315198d:contracts/abis/Rewards.json`); `@paved/chain` keeps a frozen copy for the v1 village's client.

Since #1189 (Contracts v2 B5) `Village.json` is the village v2 (`save_layout`, `activate_layout`, `layout`, `active_layout`,
`set_estate`, `estate`, the `Engine` class's `set_engine_class`; `LayoutSaved`, `LayoutActivated`, `EstateSet`), and
`Arena.json`'s `Attack` loses `parcels`. The v1 files are in git (`git show bc65c550b:contracts/abis/Village.json`, and
`Arena.json`); `@paved/chain` keeps frozen copies of both for the v1 village's and attack's client.

Since #1193 (Contracts v2 C1) `Trial.json` is the seeded games and the Puzzle (`start(context)`, `build`, `discard`,
`surrender`, `deck_seed`; `IPuzzle`: `claim`, `open_game`, `best`, `leader`; the wiring `set_account`, `set_organiser`;
`TrialStarted`, `TrialOver`, `PuzzleRecorded`, `PuzzlePrizeClaimed`); no deployment and no client reads it yet (#1200,
D1).

Since #1197 (Contracts v2 C5) `Voyage.json` is the Expedition's week-long boards (`open(period)`, `play`, `claim`; the views
`board`, `bag`, `draw_salt`, the game views; the wiring `set_vrf_provider`, `set_account`, `set_engine_class`; the calendar's
`schedule`, `clock_at`, `set_schedule`; `BagDrawn`, `ExpeditionDrawn`, `ExpeditionPlayed`, `ExpeditionClaimed`), and
`Account.json` gains `credit_at_level` (`IPurseClaim`); no deployment and no client reads it yet (#1200, D1).

Since #1198 (Contracts v2 C6) `Masterpiece.json` is the weekly Masterpiece (`open(period)`, `play`, `claim`; the views `board`,
`cards`, `histogram`, `draw_salt`, the game views; the wiring `set_vrf_provider`, `set_account`, `set_engine_class`; the
calendar's `schedule`, `clock_at`, `set_schedule`; `DayBagDrawn`, `MasterpieceOpened`, `MasterpiecePlayed`,
`MasterpieceClaimed`), on `Voyage`'s components in a class of its own (`docs/architecture/masterpiece.md`, "On chain"), and
`Voyage.json` gains the event `DayBagDrawn` of their shared `RationComponent`; no deployment and no client reads it yet
(#1200, D1).

Since #1199 (Contracts v2 C7) `Colossus.json` is the weekly Colossus (`open(period)`, `raise`, `place`, `claim(periods)`; the
views `site`, `seed`, `board`, `cells`, `builder`, `top`, `hand`, `draw_salt`; the wiring `set_vrf_provider`, `set_account`; the
calendar's `schedule`, `clock_at`, `set_schedule`; `ColossusOpened`, `BoardRaised`, `TilePlaced`, `TierReached`,
`ColossusCompleted`, `ColossusClaimed`), a class of its own with no `Engine` call (`docs/architecture/colossus.md`, "On chain");
no deployment and no client reads it yet (#1200, D1).

Since #1194 (Contracts v2 C2) `Tournament.json` is the weekly Tournament (`register`, `draw`, `claim`; the views `entrant`,
`place_of`, `count`, `word`, `group_draw`, `duel`, `draw_salt`; `IOrganiser`'s `enter` and `record` for `Trial`; the wiring
`set_trial`, `set_matchmaker`, `set_account`, `set_vrf_provider`; the calendar's `schedule`, `clock_at`, `set_schedule`;
`TournamentRegistered`, `TournamentDrawn`, `TournamentEntered`, `TournamentRecorded`, `TournamentClaimed`); no deployment and no
client reads it yet.

Regenerate them after any change of the contract interface (functions, events, types):

```sh
scripts/abis.sh
```

Since #1195 (Contracts v2 C3) `Guild.json` is the allegiances (`IGuild`: `create`, `update_settings`, `disband`, `join`,
`accept_request` and `accept_invitation` with their signed `JoinRequest` and `Invitation`, `cancel_signed`, `kick`, `promote`,
`demote`, `make_leader`, `leave`, the rotation's `check_in`, `claim_rotation`, `contest_rotation`, `finish_rotation`, and the
views; `IRoster::member`; the wiring `set_account`, `set_matchmaker`), `docs/architecture/social.md` as built; no deployment
and no client reads it yet. Since #1196 (C4) it is the Joust too (`IJoust`: `register`, `pair`, `settle`, `claim`, the views
`pair_salt`, `joust_week`, `band_count`, `band_draw`, `team`, `top`, `jouster`, `rating`, `opponent_of`; `IOrganiser`'s `enter` and
`record` for `Trial`; the wiring `set_trial`, `set_vrf_provider`; the calendar's `schedule`, `clock_at`, `set_schedule`;
`JoustRegistered`, `JoustPaired`, `JoustEntered`, `JoustRecorded`, `JoustSettled`, `JoustClaimed`, `JoustTrialSet`),
`docs/architecture/joust.md`, "On chain".

The script builds `contracts/` with the toolchain of `.tool-versions` (scarb on the `PATH`) and
rewrites the nine files. CI runs it and fails on `git diff --exit-code contracts/abis` when the
committed files are stale.

A diff in this folder is an ABI change for the client: review it as such.
