# Contracts v2: ports, the contract map and the budgets (A1, design)

> Removed contracts (#1200): `Setup`, `Rewards` and `Tutorial` no longer exist (`Setup` was split into `Account` and `Missions` (A4, #1182), `Rewards` went into `Account` (B3, #1187), `Tutorial` left in D-21 (the tutorial is off chain)). Where this document names them, it describes those contracts as they were; the deployed set is section 23 below.

Issue #1179, first issue of the Contracts v2 plan (#1178). Every other issue of the set follows the rulings of this note.
It states the port pattern and proves it on a prototype, lists the ports, sets one rule for the access between contracts,
draws the contract map with its two budgets (size and calls), sets the file rules and the gas rules, and measures what a
call to another contract costs.

Sources read: #1178 and #1179; `contracts/src/` (systems, components, `quests.cairo`, `matchmaker/`, `avatar/`),
`contracts/tests/gas.cairo`, `scripts/class-sizes.sh`, `docs/architecture/{class-headroom,g7-gas-plan,structure-state,
puzzle-mode,social}.md`.

## Summary

- **The port pattern costs nothing.** A component asks its host for a trait (`impl Purse: PursePort<TContractState>`);
  the host implements it locally (a sibling component) or remotely (a dispatcher). Measured on a prototype: the remote
  port and the same call written by hand in the system cost the same, **-100 L2 gas in release (0.0 %)** and +3,500 in
  the test profile (+0.6 %, a function the `avoid` inlining keeps), and the same class size to the felt (738 against 739
  CASM felts).
- **A remote port costs one call.** Local against remote on the same claim: **+158,430 L2 gas in release** (+208,010
  in the test profile). Of it: the call itself 93,830, the address read 20,280, the callee's allow-list read 41,050,
  the arguments the rest.
- **A call to another contract, measured**: 115,410 L2 gas in release for a call carrying one felt, address read
  included (141,220 in the test profile). Five arguments instead of one felt: +8,920 in release, +43,580 in the test
  profile; packed into one felt and decoded by the callee, five values cost the same as five arguments in release
  (-100) and 32,200 less in the test profile.
- **A library call with the same payload costs 2,400 L2 gas less** than the contract call, in both profiles (113,010
  in release with one felt, class hash read included). The gas does not choose between them.
- **Open point 1 of #1179 is settled as its default**: remote ports are contract calls, because a library call runs the
  callee's code on the caller's storage. A port's owner holds the state the port changes (the Cobbles of every player,
  the quests' progress), and a library call cannot reach it. The library call stays the fallback of
  `class-headroom.md` for moving code (not state) out of a class that outgrows its cap, as the `Engine` of #1180 (A2).
- **The system-file rule has its check**: `scripts/check-system-files.sh` fails on a function of a system file that is
  not an entry point, the constructor or a port; today's 11 files that break the rule are listed and may only leave
  the list.
- **Open point 3 of #1178 is settled as its default**: `scripts/class-sizes.sh` takes its cap from one variable,
  `CLASS_CAP` (default 81,920, the Sierra and the CASM cap alike), with the 90 % line derived from it.
- **The contract map fits** under the 73,728 line with the move compiled in each playing class (the fallback of #1180
  (A2)), with three tight classes: `Trial` (about 70,000, an estimate), `Challenge` (about 69,000) and `Arena` (about
  65,000). The classes that do not play keep more than 40 % of the cap. With the `Engine` class of A2, every playing
  class drops 43,000 to 55,000 felts (measured by A2: the hosts weigh 15,005 to 27,439 on `Engine`, D-32).
- **The call budget holds on the code paths**, and cuts three paths of today that break the rules: an attack's move
  calls `Village` (a call on a move), an attack's end makes 3 + 2n calls, `Village.buy_parcel` calls `Setup` twice.
  Three transactions the plan's table missed are added (the Challenge's game over and free spawn, a purchase in
  `Avatar` or `Matchmaker`).

## 1. The port pattern

### The pattern

A **port** is what a component needs from another feature. It is a trait generic over the contract's state, declared in
`contracts/src/ports/<port>.cairo` next to the remote entry point that serves it:

```cairo
/// What a feature needs from the Cobbles ledger.
pub trait PursePort<TContractState> {
    fn credit(ref self: TContractState, player: ContractAddress, amount: u64);
}

/// The remote side: the entry point the ledger's contract exposes.
#[starknet::interface]
pub trait IPurse<T> {
    fn credit(ref self: T, player: ContractAddress, amount: u64);
}
```

The component takes the port as a generic impl of its implementation, as OpenZeppelin's hooks do, and calls it on its
contract's state:

```cairo
#[generate_trait]
pub impl InternalImpl<
    TContractState, +HasComponent<TContractState>, impl Purse: PursePort<TContractState>, +Drop<TContractState>,
> of InternalTrait<TContractState> {
    fn claim(ref self: ComponentState<TContractState>, player: ContractAddress, day: u32) {
        assert(self.claimed.read(player) < day, 'claimed');
        self.claimed.write(player, day);
        let mut contract = self.get_contract_mut();
        Purse::credit(ref contract, player, REWARD);
    }
}
```

The contract decides the wiring with one small implementation per port. **Local**, when the feature that owns the port is
a sibling component of the same contract (no syscall):

```cairo
impl PurseLocal of PursePort<ContractState> {
    fn credit(ref self: ContractState, player: ContractAddress, amount: u64) {
        self.ledger.credit(player, amount);
    }
}
```

**Remote**, when it lives in another contract (one call, at an address of the contract's wiring):

```cairo
impl PurseRemote of PursePort<ContractState> {
    fn credit(ref self: ContractState, player: ContractAddress, amount: u64) {
        IPurseDispatcher { contract_address: self.purse.read() }.credit(player, amount);
    }
}
```

Moving a feature to another contract is then: move its `component!` line, and swap each port it touches between
`<Port>Local` and `<Port>Remote`. A component is built and tested in a test host that implements its ports locally.

### The prototype (measured, not merged)

One component, `Rewardable` (a daily claim of 25 Cobbles), with one port, `Purse`, in three hosts:

- `LocalHost`: `Rewardable` and a `Ledger` component; `PurseLocal` calls the ledger.
- `RemoteHost`: `Rewardable` alone; `PurseRemote` calls `LedgerHost` (the `Ledger` component behind `IPurse`, its caller
  checked by one allow-list read).
- `HandHost`: today's way, the same rule and the same dispatcher call written in the system's entry point, no component
  and no port.

Each test claims day 1, then measures the L2 gas of the claim of day 2 (`get_available_gas` right before and right after
the call, as `contracts/tests/gas.cairo` does), so every host pays the same writes and the measured call includes the
call from the test into the host.

| Host | Sierra felts | CASM felts (release) | L2 gas, test profile | L2 gas, release |
|---|---:|---:|---:|---:|
| `LocalHost` (ledger included) | 405 | 858 | 338,370 | 255,950 |
| `RemoteHost` | 374 | 738 | 546,380 | 414,380 |
| `HandHost` | 388 | 739 | 542,880 | 414,480 |
| `LedgerHost` (the remote side) | 506 | 1,127 | | |

- **Remote port against the hand-written call**: -100 L2 gas in release (0.0 %), -1 CASM felt. In the test profile
  +3,500 (+0.6 %): its `inlining-strategy = "avoid"` keeps the port's implementation as a function of its own. The
  committed ceilings use the test profile, so a port moved from hand-written code to the pattern may raise a ceiling by
  that much; the declared code does not change. **The pattern costs nothing.**
- **Local against remote**: the same feature pays 158,430 L2 gas less in release when its port is local (208,010 in
  the test profile). That is the gain of putting two features that call each other in one class.
- **Size**: a remote port costs its dispatcher's serialisation, about 300 to 600 CASM felts per interface used (the
  dispatchers of `Arena` today: `Village` 622, `Story` 494, `Matchmaker` 334).

## 2. The cost of one call to another contract

A `Caller` contract with the callee's address and its class hash in storage, and a `Callee` whose entry points are
empty, except where said. Each figure is the L2 gas of one call from the test into `Caller`; the rows are read as
deltas. The `lib_` rows make the same calls as library calls (`ICalleeLibraryDispatcher`, the class hash read from
storage), so both kinds carry the same payload into the same entry points.

| `Caller` entry point | Test profile | Release | Read as |
|---|---:|---:|---|
| `noop` (nothing) | 87,330 | 82,930 | the call into `Caller` itself |
| `read_address` (the callee's address read) | 128,930 | 103,210 | **one address read: +41,600 / +20,280** |
| `call_empty` (read, then an empty call) | 223,950 | 197,040 | **the call: +95,020 / +93,830** |
| `call_packed` (one felt) | 228,550 | 198,340 | one felt more: +4,600 / +1,300 |
| `call_five` (`felt252`, `u64`, `u32`, `ContractAddress`, `u128`) | 272,130 | 207,260 | five arguments: +48,180 / +10,220 |
| `call_guarded` (the callee reads its allow-list for the caller) | 284,720 | 238,090 | **the access check: +60,770 / +41,050** |
| `call_empty_twice` (two calls to the same contract) | 325,880 | 292,370 | a second call: +101,930 / +95,330 |
| `call_five_used` (five `u64`/`u32` arguments, used by the callee) | 303,030 | 210,220 | |
| `call_five_packed_used` (the same five packed in one felt, decoded by the callee) | 270,830 | 210,120 | packed: -32,200 / -100 |
| `read_class` (the callee's class hash read) | 128,930 | 103,210 | one class hash read: +41,600 / +20,280 |
| `lib_empty` (read, then an empty library call) | 221,550 | 194,640 | **the library call: +92,620 / +91,430** (-2,400 against `call_empty`) |
| `lib_packed` (one felt) | 226,150 | 195,940 | -2,400 against `call_packed` |
| `lib_five` (the five arguments of `call_five`) | 269,730 | 204,860 | -2,400 against `call_five` |
| `lib_five_used` (the five arguments of `call_five_used`) | 300,630 | 207,820 | -2,400 against `call_five_used` |

- **A call carrying one felt, address read included: 141,220 in the test profile, 115,410 in release.** With the
  callee's access check: 201,990 and 156,460.
- **A library call carrying the same felt: 138,820 and 113,010**, 2,400 less in both profiles, whatever the payload. A
  library call needs no access check of its own (its code runs as the caller), but it reaches only the caller's
  storage, so it cannot serve a port whose owner holds the state. `class-headroom.md`'s 138,440 per move in release is
  a library call carrying a move's six arguments into the real `build` wrapper, not this empty entry point: the two
  figures are not compared.
- A second call to the same contract costs as much as the first: the rule "one call per contract reached" (section 7,
  rule 7) is worth about 95,000 L2 gas in release per call saved.
- Packing pays in the test profile (the committed ceilings) and is neutral in release. `class-headroom.md` measured the
  opposite on a move (six arguments packed in a `u128`: 255,040 against 213,740), where the arguments were bytes and
  orientation enums decoded one by one. The rule: **pass a felt as it is stored** (a packed record goes through as is),
  and pass separate arguments where the callee would only unpack them.

## 3. The ports

Each port has one implementation that owns it (local in its own contract, remote everywhere else). Arguments are packed
into one felt, low bits first; the felt of a port is the one its callee stores or decodes in one step. **One call carries
every effect meant for one contract**: a transaction that would make two calls to the same contract sends one, with the
fields of both.

| Port | Functions | Packed argument (low to high) | Owner (implements it) | Remote callers (the plan's map) |
|---|---|---|---|---|
| `Purse` | `spend(player, order) -> u32` (balance after), `credit(player, order) -> u32`, `level(player) -> u8` (as built, #1195: `PurseLevelPort::level -> u16`, a trait of its own, remote side `Account.player_level`) | `order`: cobbles `u32`, reason `u8`, minimum player level `u8` (0: none) | `Account` | `Avatar` (items, skins, rename), `Matchmaker` (`next`), `Missions` (claims), `Trial` (the Puzzle's day prize), `Voyage`, `Colossus`, `Guild`, `Tournament` (event claims) |
| `Stock` | as built by #1186 (B2): `add(player, plan, n) -> u16`, `add_plans(player, plans: u64, count)`, `has_all(player, counts: Span<felt252>) -> bool`, `inventory(player)`; no `take` (a layout uses tiles, it does not spend them), no remote side | `plans`: a plan code a byte, low first; `counts`: pages of the inventory | `Account` | none: the chests and the shop that add tiles live in `Account` |
| `Estate` | as built by #1186 (B2): `estate(player) -> Estate { level: u8, slots: u8, bought: u8, inventory: Span<felt252> }` | the inventory's pages: 20 counters of 12 bits per felt, by plan id (`village-v2.md`); the active slot is `Village`'s own (#1189) | `Account` | `Village` (save, activate a layout: one read of everything it checks) |
| `Spoils` | `grant(player, spoils)` | XP `u32`, chest kind `u8` (0 none, 1 basic, 2 rare, 3 epic), source `u8`, league `u8` (the caller's knowledge, for the chest's Cobble chance), cobbles `u32`; as built by #1185 (B1) and #1187 (B3, the chest) | `Account` | `Story`, `Arena`, `Voyage` |
| `Herald` | `report(player, outcome)` | mode `u8`, the tally of `quests::encode` `u128`, stars `u8`, flags `u8` (won, three stars, new star, surrendered, free game) | `Missions` | `Challenge`, `Trial`, `Story`, `Arena`, `Voyage`, `Colossus` |
| `Organiser` | `enter(player, entry) -> felt252` (the game's seed), `record(player, result)` | `entry`: event kind `u8`, period `u32`, round `u8`; `result`: the same, game id `u32`, score `u32` | `Tournament`, `Guild` (the Joust) | `Trial` (the event kind picks the address) |
| `Roster` | `member(player) -> felt252` | guild id `u32`, rank `u8`, week joined `u32` (as built, #1195: the second joined, `u48`) | `Guild` | none: the Joust lives in `Guild` |
| `Standing` | `standing(player) -> felt252` | league `u8`, crowns `u32`, season `u16` | `Matchmaker` | `Tournament` (register) |

- A free game's credit (`Missions`) is a port of its own only if `Challenge` keeps a call at `spawn_free`: it is
  `Herald`'s owner, so the credit rides on a second function of `IHerald`, `spend_credit(player, game_id)`.
- The bit layouts above are the ports' contract; the issue that builds a port may widen a field (it says so in its pull
  request), never split one felt into two calls.

## 4. Access between contracts

Today four allow-lists say who may call whom: `Setup`'s reporters (quiver's map) and spenders, `Matchmaker`'s operators,
`Village`'s placers. Each is a `Map<ContractAddress, bool>` with its own setter. One rule replaces them:

- **Who may call a remote port.** Every contract that owns a remote port embeds one component, `Callers`: one map
  `callers: Map<ContractAddress, u8>`, a bitmap of the ports each caller may call (`PORT_PURSE = 1`, `PORT_STOCK = 2`,
  `PORT_ESTATE = 4`, `PORT_SPOILS = 8`, `PORT_HERALD = 16`, `PORT_ORGANISER = 32`, `PORT_ROSTER = 64`,
  `PORT_STANDING = 128`). A remote port's entry point starts with
  `assert(self.callers.read(get_caller_address()) & PORT_X != 0, 'not a caller')`.
- **Read at one storage read**: measured +41,050 L2 gas in release (+60,770 in the test profile), the read and
  `get_caller_address` (section 2). Views are not checked.
- **Set at deployment**: by the owner, after every contract is deployed, one `set_callers(Span<(ContractAddress, u8)>)`
  per contract, in the deployment script's one batch. Constructors cannot take them: `Account` and `Missions` call each
  other, and an address depends on its constructor's arguments. Each change emits `CallersSet { caller, ports }`.
- **The caller's side**: the addresses a contract calls are its wiring, written by the owner's `set_wiring` and read
  once per transaction (section 6, rule 8).
- quiver's own reporter map stays as long as `Missions` embeds quiver; its setter is called by the same deployment step,
  and #1181 (A3) or #1182 (A4) decides whether `Callers` replaces its check.

## 5. The contract map and its two budgets

### Sizes

Today's sizes (`scripts/class-sizes.sh`, release, main at `7aac64b5a`), split by module with the method of
`class-headroom.md` ("Where the bytes go": `bytecode_segment_lengths` against the Sierra function names; inlined code
counts in its caller):

| Class | CASM | Its own feature code | The rest |
|---|---:|---|---|
| `Challenge` | 69,494 | system 8,656, `Playable` 3,671, `Hostable` 1,080, `Drawable` 510 | engine and its models, store, types, views: about 54,600 |
| `Arena` | 65,383 | system 13,636, `Deckable` 2,586, `Recordable` 1,527, `Drawable` 510; dispatchers 1,450 | engine: about 44,700 |
| `Story` | 58,837 | system 14,523 | engine: about 43,300 |
| `Village` | 58,019 | system 13,431 | engine: about 43,600 |
| `Setup` | 51,026 | quests, achievements, credits, tutorial 26,527; skins 5,689; PvP and league ledger 4,540; packs 1,938; XP 1,481; account 1,479; story credit 1,361; spend 1,266; rewards grant 1,247 | wiring and owner 2,545, shared 2,824 |
| `Matchmaker` | 35,059 | system 14,613, `Bucketable` 6,877, `Shieldable` 2,974, `Crownable` 2,028, `Leagueable` 1,978, `Seasonable` 838 | |
| `Avatar` | 18,854 | system 7,863, name 3,097, catalogue 2,864 | |
| `Rewards` | 10,771 | system 9,067 | |
| `Vault`, `Economy`, `Collection`, `PavedToken`, `Faucet` | 31,069, 29,975, 14,880, 8,055, 7,453 | unchanged by the plan | |

The engine of a playing class is 43,300 to 54,600 felts of non-feature code here; `class-headroom.md` measured the move
alone as a class of about 62,000. A feature component of the scope of `Matchmaker`'s is 840 to 6,900 felts.

**The map, with the move compiled into each playing class** (the fallback of #1180 (A2); estimates where the code does
not exist, with their basis). The line is 73,728 (90 % of 81,920):

| Contract | Components | Estimated CASM | Basis | Below the line |
|---|---|---:|---|---:|
| `Challenge` | Hostable, Payable, Playable, Drawable | 69,000 | today's 69,494, less `Setup.wiring`'s read and the report's entries, plus `HeraldRemote` | 4,700 |
| `Trial` | Playable, Drawable, Seeded games, the Puzzle's day | 70,000 | `Challenge` less `Hostable` (1,080), the purchase (443), the guardian (417) and the mint, plus the day's deck, the ranking and two remote ports (about 4,000) | 3,700 |
| `Story` | Campaigns, the replay | 59,500 | today's 58,837, plus `SpoilsRemote` | 14,200 |
| `Village` | Layouts | 54,000 | the engine (43,600) and a layout's save, check and score (about 10,000; v1's parcels and demolition go) | 19,700 |
| `Arena` | Attacks, Deckable, Recordable, Drawable | 65,000 | today's 65,383; the snapshot of a layout replaces the parcels' reads, `Spoils` and `Herald` replace nothing of size | 8,700 |
| `Voyage` | Rations, the Expedition, the Masterpiece | 62,000 | the engine (44,700) and three components of 4,000 to 7,000; two classes if C6 measures more | 11,700 |
| `Masterpiece` (as built, #1198) | `Voyage`'s components with the Masterpiece's in place of the Expedition's | 62,898 (measured) | the two events in `Voyage` measured 77,957: two classes (section 21) | 10,830 |
| `Colossus` | the shared site | 58,000 | the engine and its own placing rules (walls), about 10,000 | 15,700 |
| `Colossus` (as built, #1199) | the site, the calendar, the VRF | 59,589 (measured) | no engine: a board read whole into memory, its closings found by a walk, its tables constants (section 22) | 14,139 |
| `Account` | ledger, packs, XP and level, inventory, Town Hall, layout slots, chests, tile shop, `Callers` | 30,000 | from `Setup` 11,300 (account, spend, packs, XP, story credit, rewards grant, wiring and owner); chests about 10,000 (`Rewards`' 9,067); inventory, Town Hall, slots and shop about 8,000 | 43,700 |
| `Missions` | quests, achievements, milestones, the tutorial, free-game credits, `Callers` | 40,000 | from `Setup` 33,900 (quests to credits, the PvP ledger, the shared code); milestones and the tutorial about 4,000; owner and wiring about 2,000 | 33,700 |
| `Matchmaker` | Crownable, Bucketable, Shieldable, Seasonable, Leagueable, `Callers` | 35,000 | today's 35,059; the per-group reports leave, `Standing` comes | 38,700 |
| `Guild` | the guilds, the Joust, `Callers` | 25,000 | guilds about 10,000 (members, ranks, joining), the Joust about 12,000 (pairing, rating, claim) | 48,700 |
| `Tournament` | registration, the lazy bracket, the claim, `Callers` | 15,000 | | 58,700 |
| `Avatar` | catalogue, look, name, skins | 24,500 | today's 18,854, plus `Setup`'s skins 5,689 | 49,200 |

With the `Engine` class of #1180 (A2), each playing class drops its engine (43,000 to 55,000 felts) and keeps its
feature code and a library dispatcher, and the merges of A4 and #1189 (B5) become possible. Measured by A2 (D-32,
`class-headroom.md`, "The engine as one class (A2)"): `Engine` 64,168 with every entry point; on it `Challenge` 15,506,
`Story` 15,005, `Village` 15,124 and `Arena` 27,439 (today's attack, which keeps its fit check per move). Each issue measures its class against 73,728 in its pull request; an estimate above is replaced by the
measure.

**As built on `Engine`** (#1211, A7; `class-headroom.md`, "As built: `Story` and `Challenge` on `Engine`"): `Story`
15,592 (from 58,837) and `Challenge` 16,519 (from 70,526), release CASM at `208b976d9`; `Engine` 63,814. The rows of
`Challenge` and `Story` in the map above are the fallback's and are replaced by these: about 57,000 felts are free in
`Challenge` and 58,000 in `Story`, what may share their classes being the map's question (open point 2 of #1211). `Challenge`'s rules are
`ChallengeComponent`'s, behind five new ports (`ports/engine.cairo`, `draw.cairo`, `missions.cairo`, `purchase.cairo`,
`mint.cairo`) and `Access`; `Story`'s are `CampaignsComponent`'s, behind two (`ports/replay.cairo`, `stars.cairo`)
and `Access`. #1192 (B8) replaced `Stars` by `Spoils` (section 16).

### Calls

The call budget of each transaction, calls between the game's contracts (the VRF and the tokens apart), checked against
today's code paths:

| Transaction | Today (main) | Plan | How |
|---|---:|---:|---|
| a move that does not end a game (`Challenge`, `Trial`, `Voyage`, `Colossus`) | 0 | 0 | one library call to `Engine` (A2, D-32): -1.1 % in release on a simple move, the engine drawing after its one read of the game |
| a move of an attack, off the 9 start cells | 1 (`Village.parcel_of`) | 0 | the snapshot copies what the move checks at the start |
| open or claim a chest, buy a tile, upgrade the Town Hall, buy a layout slot | 1 (`Rewards` to `Setup` or `Village`) | 0 | all in `Account` |
| buy a parcel (v1), save or activate a layout (v2) | 2 (`Setup.player_level`, `Setup.spend_cobbles`) | 1 | `Estate` (v2) or `Purse.spend` with its minimum level |
| activate a village's first layout (v2, #1330) | none (v1: `Village` joined at the founding) | 1 | `Matchmaker.join`, once in a village's life (`Village` an operator of `Matchmaker`); a later activation 0 |
| `Challenge`'s game over (missing from the plan's table) | 3 (`Setup.wiring`, `Setup.report`, `Economy.record`) | 2 | `Herald`, `Economy.record`; `Economy`'s address kept locally (G7 C8) |
| `Challenge.spawn_free` (missing from the plan's table) | 1 (`Setup.spend_credit`) | 1 | `Missions` |
| a purchase in `Avatar`, `Matchmaker.next` (missing from the plan's table) | 1 | 1 | `Purse.spend` |
| start a Puzzle game; end one | none yet | 0; 1 | the end reports to `Missions` (`Herald`); the plan's 0 holds if the Puzzle reports nothing |
| start a Joust or Tournament game; end one | none yet | 1; 2 | `Organiser.enter`; `Organiser.record` and `Herald` |
| a move of the Expedition or the Masterpiece; a claim | none yet | 0; 1 | `Purse.credit` |
| start an attack | 2 (`Matchmaker.current_match`, `start_attack`) and the snapshot's reads (`Village.village`, `tiles`, or `Story.level`) | 2 | one `Matchmaker.start_attack` returns the opponent or cancels; one read of the defender's layout |
| end of an attack | 3 + 2n: `Matchmaker.settle`, which calls `Setup.report_league` and `Setup.credit_league` per group, and `Setup.report_pvp`, which calls `Rewards.grant` | 3 | `Matchmaker.settle` (returns the league); `Spoils` to `Account` (XP, chest, league); `Herald` to `Missions` |
| `Story.submit_run` | 2 (`Setup.credit_story`, which calls `Rewards.grant`) | 1 | `Spoils`: the stars' XP and chest in one felt (no Cobbles since #1192); 0 without a new star |
| claim a quest, a milestone, an event's Cobbles | 0 (quests in `Setup`) | 1 | `Purse.credit` |

The plan's "end of an attack: `Matchmaker.settle`, then one call to `Account` and one to `Missions`" holds; the caller of
the three is `Arena`, which knows the stars and the score and receives the league from `settle`. Today's per-group
reports of the leagues are a loop of calls; in v2 the league stays in `Matchmaker` (`Standing`) and leaves by events.

## 6. The file rules

- **A system file** (`contracts/src/systems/<contract>.cairo`) holds only the assembly: the `component!` lines, the
  storage and event enums, the embedded ABIs (`#[abi(embed_v0)] impl X = Component::Impl<ContractState>;`), the
  constructor, the owner's setters of the wiring and the callers, and one `<Port>Local` or `<Port>Remote` per port. An
  entry point written in the system file only composes components (each line a call), and holds no rule.
- **A feature** is a component in `contracts/src/components/<feature>.cairo`: its storage, its events, its internal
  functions, its embeddable entry points (`#[embeddable_as(...)]`), generic over its ports.
- **Its pure rules** (no storage) are plain modules in `contracts/src/<feature>/` (as `matchmaker/` and `avatar/` today),
  tested against game-core by the parity fixture. **Packing** (`StorePacking` of its records) lives in the same folder,
  in `packing.cairo`.
- **A port** is `contracts/src/ports/<port>.cairo`: the `<Port>Port` trait, the `I<Port>` interface of its remote side,
  the layout of its felt (pack and unpack), its `PORT_<PORT>` bit.
- **Tests**: a component's unit tests in `contracts/src/tests/<feature>/`, on a test host in `contracts/src/mocks/` that
  implements its ports locally; the gas tests in `contracts/tests/gas.cairo`.
- **Names**: a component is `<Feature>Component` (the `-able` names of today stay), embedded as `<feature>` with its event
  `<Feature>Event`; a port is a noun (`Purse`), its trait `PursePort`, its interface `IPurse`, its implementations
  `PurseLocal` and `PurseRemote`.

**The check**, `scripts/check-system-files.sh` (static, no build; run by the CI's `build` job with its tests,
`scripts/check-system-files.test.sh`), fails on any `fn` with a body in a system file outside an `#[abi(embed_v0)]`
impl, an impl `of <Name>Port<ContractState>`, `#[external(v0)]`, `#[constructor]` or `#[l1_handler]`, whatever its
visibility (`pub`, `pub(crate)`, ...) or qualifier (`const`, `extern`) (comments and strings removed first;
declarations of traits ignored). It found **175 such functions in 11 of the 13 system
files** at A1 (`Setup` 51, `Economy` 22, `Story` 17, `Vault` 16, `Arena` 15, `Matchmaker` 14, `Village` 13, `Challenge` 10,
`Collection` 8, `Rewards` 8, `Avatar` 1); `Setup` passes since #1181 (A3), which left 124 in 10; `Setup` is gone and `Avatar` passes since #1182 (A4), which leaves 123 in 9; `Story` and `Challenge` pass since #1211 (A7), which leaves 7; `Rewards` went with #1187 (B3) and `Village` passes since #1189 (B5), which leaves 5. Those 5 are listed in the script's `LEGACY`, each with the issue that thins
it where one is planned. Every other system file, and every new one, is checked. The check also fails when a listed
file passes or no longer exists, so the list only shrinks: the pull request that thins a file removes its line. It
cannot see a rule written inside an entry point's body; the review does.

## 7. The gas rules

The rules of #1178 (section 4), each with its measure where one exists. "Test" is the test profile, the one the
committed ceilings use.

| # | Rule | Measure |
|---|---|---|
| 1 | One packed felt per key; read once, write once | a storage read 76,840, a write 118,210 (test; `g7-gas-plan.md` 1.4); a new slot costs about 0.45M L2 gas in a receipt against about 0.03M for a rewritten one (`structure-state.md`, from Sepolia receipts) |
| 2 | No list in storage is walked; a loop states its bound | an empty loop turn 9,388, plus a read per item 76,840 (test) |
| 3 | A slot that resets by period carries its period | no reset transaction, no new key a day: the new slot's 0.45M avoided each period |
| 4 | Flags are bitmaps; small tables are constants | `Bitmap::set_bit_at` about 0.25M against a `bit(index)` product; table lookups with a computed shift 30k to 190k (`structure-state.md`) |
| 5 | No `u256` outside the ERC20 interfaces; no division in a loop | not measured on its own |
| 6 | One VRF draw per transaction, extended by Poseidon | a VRF draw about 1.0M on the devnet mock (`gas.cairo`, CHALLENGE-VRF); a Poseidon of 3 inputs 10,324 (test) |
| 7 | No call on a move; at most the call budget; one call per contract reached | a contract call 93,830 (release), 95,020 (test), a library call 2,400 less, and as much again for a second call to the same contract (section 2); a library call carrying a move 138,440 (release; `class-headroom.md`); on today's code 129,280, and -36,723 with the move's draw in the engine (A2) |
| 8 | An address used by a call is read once per transaction | 20,280 (release), 41,600 (test) per read (section 2) |
| 9 | Events carry what the indexer needs, packed, few keys | an event 32,800 to 37,000 (test; `g7-gas-plan.md` 1.4) |
| 10 | Measured, not estimated: a gas test with a ceiling per new or changed entry point; each touched class against 73,728 in its pull request | the template below |

**The template of a gas test** (`contracts/tests/gas.cairo`): the setup and the preparatory calls outside the window;
the window holds the one call measured; the ceiling is the measure + 5 %, rounded up, and the measure is printed so a
pull request can quote it.

```cairo
// <ENTRY POINT>: <what the scenario does>. Measured <figure> (<date>, test profile).
pub const CEILING_<SCENARIO>: u128 = <measured + 5 %>;

#[test]
fn test_gas_<scenario>() {
    let systems = setup::deploy();          // every contract, wired as deployed
    // The state the scenario needs, outside the window (earlier calls, cheats).
    <preparation>;
    let before = get_available_gas();
    <the one call measured>;
    let used = before - get_available_gas();
    println!("gas <scenario>: {}", used);
    assert(used <= CEILING_<SCENARIO>, '<scenario>: gas ceiling');
}
```

A pull request that changes an entry point quotes its figure in both profiles (`snforge test test_gas_<scenario>` and
`snforge test --release test_gas_<scenario>`); where two algorithms compete, both figures.

## 8. Open points of the plan settled here

- **#1179, open point 1 (remote ports by contract call or by library call)**: contract calls, the default. Measured
  with the same payload, a library call costs 2,400 L2 gas less (113,010 against 115,410 in release with one felt,
  section 2), so the gas does not decide; the state does. A port changes state its owner holds, and a library call
  runs on the caller's storage, so it cannot reach that state. The library call stays the fallback of
  `class-headroom.md` for code without state of its own.
- **#1178, open point 3 (the size cap on an L3)**: the default, Starknet's 81,920 with the 90 % line, as one variable of
  `scripts/class-sizes.sh`: `CLASS_CAP` (environment, default 81,920), the Sierra and the CASM cap alike; a run on an L3
  with a larger cap is `CLASS_CAP=<felts> scripts/class-sizes.sh`. A larger cap only merges contracts.
- Not settled here: #1178's open points 1, 2, 4, 5 (the owner's), 6 (#1180 (A2); since settled by D-32) and 7 (#1182
  (A4)).

## 9. The calendar: `Schedulable` (A5, #1183)

- **One packed felt per event kind** (`contracts/src/schedule/packing.cairo`, 248 bits): the schedule in force and the
  next one from period `until`. A schedule is `origin` and `period` in seconds, a window and up to four phase offsets in
  whole days, `every` and `phase_of_cycle` (a season calendar: the event runs where `period % every == phase_of_cycle`),
  and `since`, the index of the period at `origin`, so numbering carries over a change. In seconds a schedule takes 224
  bits, so two would not fit one felt; in days they do, and every calendar of the client and the design proposal is
  day-based. The next schedule starts at a boundary of the one in force, so its origin and `since` are derived.
- **Reads**: one storage read and the arithmetic of `schedule/clock.cairo`, no loop and no call, before and after a
  switch; an unset kind reads the client's test calendar. game-core's `clock.ts` holds the same functions, checked by
  `clock-parity.json`.
- **A change** (`set_schedule`, owner only) applies from a period that has not started, at a boundary of the schedule
  that applies now: a started period never moves, and the answers of the schedule in force stay.
- **The past beyond the felt** follows the owner's rules of #1178: "one packed felt per key", "no list in storage is
  walked", and "logs, rankings and histories are events, read by the indexer". A change made once the next schedule has
  started drops the one before it; a query before the schedule in force reverts. Each change emits `ScheduleSet` with
  the whole felt, so the indexer holds every past schedule.
- **Gas** (`contracts/tests/gas.cairo`, s0 to s7, through a call to a host):

  | Test | Entry point | Test profile | Release |
  |---|---|---:|---:|
  | s0 | `owner()`, the call and one felt read (the base) | 128,970 | 103,110 |
  | s1 / s3 | `period_at`, before / after a switch | 255,270 | 150,310 |
  | s2 / s5 | `phase_at`, before / after a switch | 275,320 | 155,420 |
  | s6 | `schedule` | 135,620 | 109,500 |
  | s7 | `clock_at` | 313,980 | 159,770 |
  | s4 | `set_schedule` | 838,530 | 364,280 |

  The release build of the whole package does not fit the VPS's 15 GB scope: the release column is measured on a
  package of the same sources alone (the schedule modules, `Ownable`, `Schedulable`, the test host and these tests),
  whose test-profile figures are the whole package's less 5,800 on every read. In release a read costs 47k over the
  call and its felt read.
- **The two strategies of the issue's proposal 3, measured** (2026-12-02, on that package, same host, same scenario:
  the season calendar from week 2,968 read in week 2,979; L2 gas through a call). The alternative is a prototype, not
  merged: one schedule a felt (144 bits: the low half's six fields, the four phases), a change refused while the
  period is open (`is_open(now)`), the felt replaced at once.

  | Entry point | Two schedules a felt (chosen), test / release | One schedule, refused while open, test / release |
  |---|---:|---:|
  | the base (call and felt read) | 123,170 / 103,110 | 123,170 / 103,110 |
  | `period_at` | 249,470 / 150,310 | 194,090 / 137,260 |
  | `phase_at` | 269,520 / 155,420 | 214,140 / 142,370 |
  | `schedule` | 129,820 / 109,500 | 129,820 / 109,500 |
  | `clock_at` | 308,180 / 159,770 | 252,800 / 146,720 |
  | `set_schedule` | 814,530 / 364,280 | 678,330 / 318,970 |

  The alternative reads 13,050 cheaper in release (55,380 in the test profile): it decodes eight fields where the
  chosen felt decodes ten and tests the switch. It is not taken, for what it cannot do: the default calendar (every
  event every week, open the whole week) is open at every second, so its change would be refused for ever; and once a
  change is written, the rest of the period it was made in reads with the new schedule, so that period's index becomes
  the new `since`. The chosen felt keeps the schedule in force until the boundary, so a change is accepted at any time
  and no started period moves. Decoding the chosen felt in one function (no helper calls) saved 8,970 a read in
  release and 21,390 in the test profile against the first version.

## 10. `Setup` split into `Account` and `Missions`, the skins to `Avatar` (A4, #1182)

`Setup` is replaced by two contracts built from the same components (no component file differs between the layouts below):

| Contract | Components | Ports |
|---|---|---|
| `Account` | `PurseComponent` (the purse: a player's cobbles, one slot; the reporters who credit, the spenders who spend), `LevelComponent`, `PackComponent` | `Ledger`, `Purse`, `Access` local; `Economy` remote (`Experience` until #1185) |
| `Missions` | quiver's quests and achievements, `MissionsComponent` (definitions, reports, tallies, claims, free-game credits, league groups, and a player's `Record`: credits, lifetime counts, claimed achievements; the XP until #1185) | `Access` local; `Purse` and `Spoils` (one call to `Account`) and `Rewards` remote |
| `Avatar` | the catalogue, the look, the name, and `SkinComponent` | `Access` local; `Purse` remote (a skin is spent like an item) |

- **The account slot is split by who writes it**:
  - The purse (`cobbles` [0, 64)) is in `Account`.
  - The record is in `Missions`: `credits`, `games`, `forests`, `wonders`, `big`, `high`, `achievements_claimed`, and `xp`
    [192, 219).
  - The XP sits with the lifetime counts because a game over and a Story star write it together with them. A game over
    then writes one slot and calls nothing, as under `Setup`.
  - A claim writes its own slot and makes one call to the purse (`IPurse::credit(player, cobbles)`).
- **The `Purse` port** replaces A3's `Ledger` for every feature outside `Account`:
  - `credit`, for a reporter of `Account`: `Missions`;
  - `spend`, for a spender: `Avatar`, `Matchmaker`, `Village`.

  These are two allow-lists, so a contract that may only spend can never raise a balance.
- **The `Experience` port** (`ports/experience.cairo`, `IExperience` on `Missions`) serves `Account`'s level. The level
  reads the XP with a view; the XP of PvP (`credit_xp`, no caller yet) goes through one call, with `Account` a reporter of
  `Missions`. Neither is on a game's path. **Replaced by #1185 (B1)**: the XP is in `Account`'s purse slot with the
  cobbles, the port and `Account.set_missions` are gone (`xp-level.md`, section 8).
- **Events** are their components' own now (`component!`, `#[flat]`):
  - the selectors, keys and data are unchanged;
  - the emitter is the contract that hosts the feature: `XpGained` is `Missions`' (`public-interface.md`, "Breaking change
    #1182").
- **`Challenge`** holds its own wiring (`economy` and `collection`, each set once) and reads it in its storage.
  `Setup.wiring()`, one call per spawn and per game over, is gone. `Challenge` reports to `Missions` and spends a free
  game's credit there.
- **The skins' tier gate** (`Rewards.tier`) is removed with the plan's tiers.
- **Allow-lists after the split** (who may credit, spend, report):
  - `Account.reporters` may credit cobbles without bound, and the XP of PvP. As deployed, only `Missions` is on it.
  - `Account.spenders` may lower any balance: `Avatar`, `Matchmaker`, `Village`.
  - `Missions`' quiver reporters may report, spend a credit, and make the bounded credits of Story, a season and a v1
    reward: `Challenge`, `Story`, `Matchmaker`, `Rewards`. (`Account` was on this list for the XP of PvP until #1185.)
  - `Missions.set_purse` and `Account.set_missions` (until #1185) can each be set once, and never to zero, so the purse a claim credits
    and the XP a level reads cannot be re-pointed.

### Sizes (`scripts/class-sizes.sh`, release, CASM felts; base `70bea6d8a`)

| Class | Before | After (two classes) | One class (measured, not merged) |
|---|---:|---:|---:|
| `Setup` | 50,998 | gone | gone |
| `Account` | | 9,291 | `AccountMissions` 45,796 (55.9 %) |
| `Missions` | | 39,412 | |
| `Avatar` | 18,854 | 23,225 | 23,225 |
| `Challenge` | 69,494 | 70,526 | 70,526 |

Every class is under the 73,728 line.

### Gas (`contracts/tests/gas.cairo`, test profile, L2 gas; base `70bea6d8a`)

| Scenario | Before | Two classes | One class |
|---|---:|---:|---:|
| m, a paid spawn | 19,168,149 | 19,004,359 (-163,790) | 19,004,359 (-163,790) |
| g, a game over in its day | 4,026,300 | 3,853,550 (-172,750) | 3,857,750 (-168,550) |
| l, a game over on a build | 7,753,795 | 7,581,045 (-172,750) | 7,585,245 (-168,550) |
| s, a game over on a discard | 4,568,121 | 4,395,371 (-172,750) | 4,399,571 (-168,550) |
| z5, a free spawn | 8,511,247 | 8,347,597 (-163,650) | 8,349,397 (-161,850) |
| z6, a free game over | 1,962,540 | 1,950,670 (-11,870) | 1,953,070 (-9,470) |
| z1, a quest claim | 929,531 | 1,023,086 (+93,555) | 793,526 (-136,005) |
| z2, an achievement claim | 571,573 | 934,796 (+363,223) | 705,236 (+133,663) |
| z20, an attack's settlement | 5,007,616 | 5,003,916 (-3,700) | 5,007,516 (-100) |
| z32, a settlement at a season's end | 6,179,528 | 6,358,838 (+179,310) | 5,904,718 (-274,810) |
| z11, a skin bought | 744,394 | 832,679 (+88,285) | 835,279 (+90,885) |
| z7, a pack bought | 11,029,171 | 10,886,066 (-143,105) | 10,891,366 (-137,805) |
| z22, the XP of PvP | 552,388 | 772,338 (+219,950) | 543,628 (-8,760) |
| z23, the level view | 275,078 | 427,408 (+152,330) | 269,628 (-5,450) |

The calls between the game's contracts:

- **A paid spawn**: before, `Setup.wiring` + `Economy` + `Collection`; after, `Economy` + `Collection` (the wiring read in
  place).
- **A game over**: before, `Setup.report` + `Setup.wiring` + `Economy.record`; after, `Missions.report` (no call of its own)
  + `Economy.record`, in both layouts.
- **A claim**: before, none; two classes, one (`Account.credit`); one class, none.
- **A season's reward**: one more call per credit in two classes (`Missions` to `Account`).

**Reading.**
- The paid spawn and every game over, paid or free, go down in both layouts, as #1182 asks. The paid spawn no longer calls
  for the wiring. The game over keeps one slot and no extra call, since the XP is the record's.
- What two classes cost is the claims, the season's rewards, a skin, the level view and the XP of PvP: each makes one call
  to the other contract, about 90,000 to 220,000 L2 gas. None is on a game's path.
- An achievement claim writes two slots (the record and the purse) in both layouts.
- Open point 7 of #1178 (one class or two) is the owner's. The default, two classes, is merged; the one-class system file is
  in the pull request, not merged.

## 11. The inventory, the Town Hall and the layout slots (B2, #1186)

In `Account`: `StockComponent` (the inventory) and `HallComponent` (the founding, the Town Hall, the layout slots bought); the
`Stock` port (local only) and the `Estate` port (`IEstate::estate`, `Village`'s one read). The storage, the measure that put the
Town Hall in the purse's felt, the gas and the sizes are in `docs/architecture/village-v2.md`. The two rows of section 3 above
are as built: the counters are 12 bits (the issue's), 20 a felt, not 16 bits and 15 a felt.

## 12. The chests in `Account`, `Rewards` removed (B3, #1187)

`ChestComponent` (`components/chest.cairo`, its rules and slot in `contracts/src/chests/`) and `DrawableComponent` in
`Account`; the chest field of the `Spoils` port (section 3) is read: `ISpoils::grant` grants the XP and the cobbles, then
queues the chest. `open_chest` and `claim_chest` use `Purse`, `Stock` and `Draw`, all local: the row "open or claim a
chest" of section 5's calls is as built (0 calls between the game's contracts, the VRF's one). `Rewards` is gone, with
`Missions`' `RewardsRemote` and `IMissionsRewards`. The design, the slot, the gas and the parity are in
`docs/architecture/village-rewards.md`.

- **Sizes** (release CASM, `scripts/class-sizes.sh`, main `2b315198d` against this change): `Account` 14,665 -> 22,097
  (27.0 % of the cap); `Missions` 37,849 -> 36,766; `Rewards` 10,771 -> gone. The map's estimate for the chests (about
  10,000) holds: they cost 7,432.
- **Gas** (test profile; release): grant with a chest 873,615 (474,785); open basic 1,736,089 (950,986), rare 1,935,110
  (1,021,725), epic 2,228,523 (1,266,373); claim 774,516 (442,206). `open_chest()` opens the oldest pending chest: the
  issue's `open_chest(index)` let a player send a revealed word to the chest of its choice (`village-rewards.md`, section 4). Every game over reporting to `Missions` 45,780 less (no v1 `rewards`
  read). A grant with no chest (z22) 471,828 -> 496,418 (release 289,138): the chest's code moves it though rank 0 returns at
  once (`village-rewards.md`, section 9).

## 13. The village v2 in `Village` (B5, #1189)

`LayoutComponent` (`components/layout.cairo`, its rules and packing in `contracts/src/village/`) and `EngineHostComponent` in
`Village`; the ports `Estate` (remote, `Account`), `Replay` (local, the `Engine` class) and `Access`. The row "save or activate
a layout" of section 5's calls is as built: a save makes 1 call (`Account.estate`) and one library call (`Engine.replay`), an
activation none (since #1330, the village's first activation 1: `Matchmaker.join`), a test proving both. The v1 village (parcels, placers, demolition) is gone, with `Arena`'s territory check and
its snapshot's parcels; `Arena` reads `Village.active_layout` once per start. `village.cairo` left the system-file check's
legacy list. The design, the order check and its proof, the parity and the measures are in `docs/architecture/village-v2.md`,
sections 6 to 12.

- **Sizes** (release CASM, main `bc65c550b` against this change): `Village` 58,019 -> 10,827 (13.2 % of the cap; the map's
  54,000 assumed the engine compiled in); `Arena` 65,383 -> 65,994.
- **Gas** (test profile; release): a save of 8, 16 and 26 tiles 52,456,284 (25,601,902), 89,668,415 (43,560,271) and
  147,825,940 (71,793,891); an activation 285,970 (216,110); the `active_layout` view of 26 tiles 478,949 (306,109).

## 14. The attack v2 in `Arena` (B6, #1190)

`AttacksComponent` (`components/attacks.cairo`, its rules and packing in `contracts/src/attack/`), the rewritten
`DeckableComponent`, `DrawableComponent` and `EngineHostComponent` in `Arena`; the ports `Matchup` (remote, `Matchmaker`),
`Snapshot` (remote, `Village` and `Story`), `Replay`, `Draw` and `Access` (local). `arena.cairo` left the system-file check's
legacy list. The rows "start an attack" and "end of an attack" of section 5's calls are as built: 2, and 1 from `Arena` then
2 from `Matchmaker` (`Spoils` to `Account`, `Herald` to `Missions`, the new `ports/herald.cairo`), not 3 from `Arena`: the
issue's text puts the two calls in `Matchmaker`, which knows the league. A league group reached rides on the `Herald`'s
call (its outcome carries both villages' new peaks); only a season's close keeps its own call (`credit_league`). The design and the measures are in `docs/architecture/pvp-attacks.md`.

- **Sizes** (release CASM, main `632c9b63a` against this change): `Arena` 65,994 -> 18,065 (22.1 % of the cap);
  `Matchmaker` 35,613 -> 36,512; `Missions` 36,766 -> 37,222.
- **Gas** (test profile): start 26,127,222, a move 7,729,529, the end 15,654,996 (v1's replay: 245,468,090), a surrender
  3,118,820.

## 15. Missions without the Challenge (B7, #1191)

Two new components in `Missions`: `MilestoneComponent` (the quests done of a day and of a week, the milestones' claims) and
`TutorialComponent` (the tutorial's eight steps); `MissionsComponent` gains the listed quests, the bonus Cobbles when the
deployment has no `Challenge` (`set_challenge_off`) and the `Herald`'s Challenge mode. The pure rules are
`contracts/src/missions/milestones.cairo` and `tutorial.cairo`. New ports: `Milestones` (a report that completes a quest counts
it), `Tutorial` (a step's action told once), `Games` (the lifetime games), all three local in `Missions`; `Facts` remote
(`Village`'s and `Account`'s facts, each by a view; `Account`'s with the credit at one address read once), so a step's claim
makes two calls at most but once in a player's life (three: the first to need both holders' facts), and a milestone's one. Every new slot that resets by period carries its period (section 7's rule 3): a player's
milestones are one slot a kind (`(player_id, kind)`), replaced by a later period's first quest done, and the live quests
one felt a kind, replaced by a later period's first computation. `Challenge` reports its game over through the `Herald`
(`MODE_CHALLENGE`, its tally), so the
rows "a game over" and "claim a quest, a milestone" of section 5 hold as planned: one call each. The design, the parity and the
measures are in `docs/architecture/quests.md`, "As built: milestones and the tutorial on chain".

- **Sizes** (release CASM, main `76aa8ada6` against this change): `Missions` 37,222 -> 49,410 (60.3 % of the cap); `Account`
  25,233 -> 25,735; `Village` 10,827 -> 11,168; `Challenge` 16,519 -> 16,234.

## 16. Story wired, with its XP and its chest (B8, #1192)

`Story`'s end of run makes one call: `CampaignsComponent` grants the stars gained through the `Spoils` port (remote in
`Story`, at the `Account` of its wiring), their XP and the level's chest on its first 3 stars, from the pure `run_spoils`; a
run with no new star calls nothing. Open point 1 kept its default: no Cobbles per star, so `Missions.credit_story`, its
interface and the `Stars` port are gone, and `Missions` loses its `Spoils` port (its only user). `Story` is a reporter of
`Account`, not of `Missions`. A campaign after the first opens once every level of the first holds `unlock_stars` stars (the
client's `campaignRequirement` at 1), in place of an average over the campaigns before. The rules, the parity fixture
(`contracts/fixtures/story.json`) and the deployment of the three campaigns are in `docs/architecture/story-mode.md`, section 10;
the client's wiring is part 2 (B8b).

- **Sizes** (release CASM, `scripts/class-sizes.sh`, main `c6a59e459` against this change): `Story` 15,592 -> 16,067 (19.6 %
  of the cap; the remote grant and `run_spoils` in, the `Missions` dispatcher out); `Missions` 49,611 -> 48,130 (58.8 %,
  `credit_story` and its port gone); `Account` 25,735, unchanged (its `ISpoils::grant` already took a Story chest).
- **Gas** (`contracts/tests/gas.cairo`, test profile, L2 gas, Tutorial level 1's best line on `Engine` and `Account`): z90,
  a run's first 3 stars, one grant with XP and a basic chest, 13,340,192; z91, the same run again, no star, no call,
  12,117,563; z92, a first star, one grant with XP only, 12,969,595; z93 `set_account` 280,150. Each ceiling is the figure
  + 5 %. The grant costs about 850,000 over a run with no call, the chest about 370,000 more. The 38-tile run of
  `tests::story` measures 163,769,421, under its ceiling.

## 17. `Trial`: the seeded games and the Puzzle (C1, #1193)

The Puzzle, the Joust's games and the Tournament's play one game: the 38 cards of the simple deck, the same for every player
of a context, each game drawing them in its own order. `Trial` runs the three on one engine: `SeededComponent`
(`components/seeded.cairo`) is the game, `PuzzleComponent` (`components/puzzle.cairo`) the Puzzle's rules, the pure rules and
slots in `contracts/src/trial/`. The Puzzle's "as built" is `puzzle-mode.md`, section 8.

- **The context** (`trial/context.cairo`): `(kind, period, sub)` in 48 bits of a `u64`, kind 1 the Puzzle (period: the UTC
  day, sub 0), 2 the Joust (its day: period its week, sub the day of its joust), 3 the Tournament (its round). A start takes
  it (`start(context)`), and the game keeps it in its `GameConfig` with its end and its boost, the high half of the config's
  felt (`Game.context`, `Game.ends_at`, `Game.boost`): a move reads nothing more.
- **The Joust's boost** is a parameter of the context's kind (`trial/context.cairo`, `boost_of`): a Joust's week doubles
  roads in an even week and cities in an odd one (game-core's `joustBoostOf`), any other kind nothing. The start writes it
  with the context (`Seeding.boost`), and the engine's scoring of a closed road or city reads it from the game it loaded
  (`structure::assessment::score_generic`): `roads`, a road on the city's base points; `cities`, a city's points doubled
  (game-core's `EngineConfig.boost`). A game with no boost takes the scoring path it had. The parity fixture plays a game of
  the day with each boost, and lists the boosts of four weeks.
- **The secret**: the context's deck seed is Poseidon(kind, period, sub, secret), the secret the VRF word of the context's first
  start, and the seed is written once (`seeds[context]`). No deck is known before its context's first game; from then on it is
  public (`deck_seed(context)`), as the owner wants the Puzzle's. The first start draws once, as every start: the same word is
  its game's random, and Poseidon keeps the two apart.
- **The engine**: `IEngine::start` takes a `Seeding` (the deck seed, the context, the end; the default for `Challenge`).
  `GameImpl::start_on(time, seed, deck_seed)` withdraws the deck's extra cards with the deck seed and keeps `seed` for the
  draws: game-core's `EngineConfig.deckSeed`. `expires_at` is the game's end when it has one, else its 24 h: a move at or after
  a context's end is refused (`'Game: expired'`), a surrender never. `ENGINE_VERSION` is `'PAVED_ENGINE_2'`: a host built for
  the old `start` refuses the new class (`set_engine_class`), and a new host the old one.
- **The port** (`ports/organiser.cairo`): `Organiser`, `enter(player, context, game_id) -> ends_at` and `record(player,
  context, game_id, score, time)`. `Trial` implements it by the context's kind: the Puzzle locally (`PuzzleComponent`, no
  call), any other kind by one call to the organiser of the kind's wiring (`set_organiser(kind, address)`; `IOrganiser`, its
  arguments in one felt each). A game that ends after its context's end is recorded nowhere: `record` is not called. The
  organiser answers the end, so `Trial` needs no calendar of its own: the Tournament and the Joust read theirs (`Schedulable`)
  where they run. The A1 table's `enter(player, entry) -> felt252` (the game's seed) changed: the seed is `Trial`'s. The
  record is part of the move that ends a game: an organiser whose `record` reverts, or a kind's organiser unset while its
  games are open, blocks those games' last move and their surrender until the context's end (a surrender then records
  nothing). An organiser must therefore never revert a `record`, and the owner changes a kind's organiser between contexts.
- **No payment, no token, no mint, no report**: the Puzzle reports nothing to `Missions`, so its end makes no call.

**Calls** (the row "start a Puzzle game; end one" of section 5 is as built: 0; 0): a Puzzle start, any move and a Puzzle end
call no contract (the VRF apart); a claim makes one call for its batch (`Account.credit`, `Trial` a reporter of `Account`); a
start and an end of another kind make one call each (`IOrganiser`). `tests::trial` plays a Puzzle game with no `Account` and
no organiser set, and shows each call with a mock organiser.

- **Sizes** (release CASM, `scripts/class-sizes.sh`, main `988f7387f` against this change): `Trial` 19,304 (23.6 % of the
  cap); before the boost it was 19,167, and 14,176 without the Puzzle (`PuzzleComponent` and its port branches out; measured,
  not merged), so the Puzzle costs about 5,000; `Engine` 63,814 -> 65,973 (80.5 %: the seeded start and the config's high
  half 1,118, the boost's scoring 1,041); `Challenge` 16,234 -> 16,562 (the `Seeding` it passes). `Challenge` was 69,494 before the `Engine` class: `Trial` is well under it, as the issue asks.
- **Gas** (`contracts/tests/gas.cairo`, t1 to t6, test profile, measured by CI's "Test game" job of #1275, run 47425929565,
  `Trial` at a fixed address so that its draws do not move with a class hash; each ceiling the figure + 5 %):

  | Test | Entry point | L2 gas |
  |---|---|---:|
  | t1 | `start`, the day's first (the deck seed written, the player's id given) | 8,268,848 |
  | t2 | `start`, a known player's next game | 7,472,369 |
  | t3 | `build`, a0's open move (a road east of the starter, the queue drawn) | 5,981,326 |
  | t3 | the same move on `Challenge`, same run | 5,792,000 |
  | t6 | `discard`, the queue drawn | 2,774,522 |
  | t4 | `surrender` of a game of 900 in its day (the order, the best, the lead) | 2,046,655 |
  | t5 | `claim` of one day (one call to `Account`) | 976,720 |

  A move of `Trial` makes no read or call that `Challenge`'s does not: both are one library call to `Engine`. The +189,326
  (+3.3 %) of t3 most likely comes from the queue's draw, whose walk of the deck bitmap (`slot_card`) depends on the game's
  deck and random, which differ between the two games; it is not proved here. The boost and the config's high half cost
  every game about 10,000 a move (a0 5,780,737 -> 5,792,000 between the first and the last run of #1275). The release figures
  were not measured: a Cairo test run of this crate does not fit the build machine's memory rule.
- **The engine host of the gas tests** (e1 to e6) is deployed at a fixed address too: at a deployed address, which hashes the
  class of `Engine`, a change of the engine moved its VRF draws and their cost (e3 2,458,542 -> 2,728,102 with no change to a
  discard); at the fixed address e3 measures 2,469,705, under its ceiling.

## 18. `Tournament`: the lazy bracket (C2, #1194)

The design and its figures are `tournament.md`, "On chain". In short: `Tournament` (`TournamentComponent`, `SchedulableComponent`,
`DrawableComponent`) is `Trial`'s organiser of kind 3; no bracket is stored, a seat is an affine shuffle of the player's index in their
block (`contracts/src/tournament/rules.cairo`, game-core's `tournamentShuffle`), a match is resolved from its two games when an entry
or a claim needs it.

- **Ports**: `Standing` (`ports/standing.cairo`), remote, built on `Matchmaker`'s `league` view: the section 3 table's
  `standing(player) -> felt252` is not built, the Tournament needs the league only and a view checks no caller, so `Matchmaker` does
  not change. `Purse`, remote (`Account`, `Tournament` a reporter). `Organiser`, served to `Trial` (`IOrganiser`, `enter` and `record`
  from the `Trial` of its wiring only).
- **Calls** (the row "start a Joust or Tournament game; end one" of section 5, for the Tournament): register 1 (`Matchmaker`), a start
  1 and an end 1 (`Trial` to `Tournament`), a claim 1 (`Account`); the week's draw is the VRF's only.
- **Size**: `Tournament` 26,630 CASM (32.5 %), against the map's estimate of 15,000 (section 5).
- **Gas**: `contracts/tests/gas.cairo` v1 to v6; each figure in `tournament.md`, "Constant cost".

## 19. The Joust in `Guild` (C4, #1196)

The design and its figures are `joust.md`, "On chain". In short: `JoustComponent` (`components/joust.cairo`, with
`SchedulableComponent` and `DrawableComponent`) is in `Guild`, `Trial`'s organiser of kind 2; it reads `Roster` locally. Nothing
walks the guilds or the members: a guild's opponent is computed from its index in its band (the Tournament's affine shuffle, its
inverse and the carry between the 32 bands, fixed by one pairing transaction), and a guild's top ten is kept sorted in two felts as
its games end. The Elo is integer: a table of 32 thresholds of the rating difference.

- **Ports**: `Roster` local (no call), `Purse` remote (`Account`, `Guild` a reporter: the claim), `Draw` local (the pairing),
  `Organiser` served to `Trial`.
- **Calls** (the row "start a Joust or Tournament game; end one" of section 5, for the Joust): register 0, a start 1 and an end 1
  (`Trial` to `Guild`), settle 0, claim 1 (`Account`); the week's pairing is the VRF's only.
- **Size**: `Guild` 59,152 CASM (72.2 %), against the map's estimate of 48,700 (section 5): under the 73,728 line, so the Joust
  stays in `Guild`.
- **Gas**: `contracts/tests/gas.cairo` j1 to j6; each figure in `joust.md`, "Constant cost".

## 20. `Voyage`: the Expedition (C5, #1197)

The design and its figures are `expedition.md`, "On chain". In short: `Voyage` (`ExpeditionComponent`, `RationComponent`,
`SchedulableComponent`, `DrawableComponent`, `EngineHostComponent`) keeps one engine game per `(kind, player, week)`, its
landmarks written at the board's first open, each move one replayed move on the `Engine` class (the tile given from the
hand, the map's bounds and the trail checked by the component), the objectives tested on the move just made, one felt a board.

- **Ports**: `Replay` and `Draw` local; `PurseClaim` (`ports/purse.cairo`, new), remote, `Account.credit_at_level`: the
  section 3 table's `Purse` order with its minimum level, as one call that reads the level from the slot it credits.
- **Calls** (the row "a move of the Expedition or the Masterpiece; a claim" of section 5): an open 0 (the VRF apart; one
  library call to `Engine` when it makes the board), a move 0 (one library call), a claim 1 (`Account`).
- **Size**: `Voyage` 51,722 CASM (63.1 %; the engine's forest scan 8,508 of it), against the map's estimate of 62,000 (with the engine compiled in); `Account`
  26,364. **Gas**: `contracts/tests/gas.cairo` x1 to x6; a move 6,202,718 against `Challenge`'s same move 5,792,000 (+7.1 %);
  each figure in `expedition.md`, "Measures".

## 21. `Masterpiece`: the week's best structure, ranked by a histogram (C6, #1198)

The design and its figures are `masterpiece.md`, "On chain". In short: `Voyage` with the Masterpiece measured 77,957 CASM, so
the Masterpiece is a class of its own on `Voyage`'s components (`MasterpieceComponent`, `RationComponent`, `SchedulableComponent`,
`DrawableComponent`, `EngineHostComponent`; `systems/masterpiece.cairo` the only new system file). One engine game per
`(player, week)`, each laid tile one replayed move on the `Engine` class, one felt a board. The best structure is read from the
move's closings only when the engine scored (its score or its forest count up): the size from the root record, the points by the
engine's formula, a forest's by the engine's scan. The ranking is a histogram of 96 buckets in 8 felts; the claim places a board
after the boards of the buckets above.

- **Ports**: `Replay` and `Draw` local; `PurseClaim` remote (`Account.credit_at_level`, level 0).
- **Calls** (the row "a move of the Expedition or the Masterpiece; a claim" of section 5): an open 0 (the VRF apart; one library
  call to `Engine` when it makes the board), a laid tile 0 (one library call), a discard 0 (none), a claim 1 (`Account`).
- **Size**: `Masterpiece` 62,898 CASM (76.8 %), `Voyage` 51,738. **Gas**: `contracts/tests/gas.cairo` mp1 to mp15 (mp14 and mp15
  the crowned wonder's worst constructs); a move closing nothing 5,325,685 against `Challenge`'s same move 5,792,000; the
  histogram 222,453 (one felt) or 719,286 (two) on the moves that move a bucket, nothing on the others; each figure in
  `masterpiece.md`, "Measures".

## 22. `Colossus`: the shared site (C7, #1199)

The design and its figures are `colossus.md`, "On chain". In short: a board (64 cells, 256 for the heart) is read whole into
memory from 3 felts (9), so every rule runs on memory and the class compiles no structure state and no `Engine` call: a closing
is found by a walk of the board from the tile laid, the wall and the sealed holes closing the edges that face them, and the
engine's wall option is not needed. A board's start is drawn on chain by `raise` from the week's VRF word (no trusted writer); a
hand is a Poseidon of the week's seed, the day and the address (no draw, the used cards' bits only); the two fair-play rules are
lookups in one constant table of 256 bits; the seals are applied inside `place`; the top ten is kept sorted in storage.

- **Ports**: `Draw` local; `PurseClaim` remote (`Account.credit_at_level`, level 0).
- **Calls**: an open 0 (the VRF apart), a raise 0, a place 0 (no library call either: the row "a move that does not end a game"
  of section 5 counts one to `Engine`, which the Colossus does not make), a claim 1 (`Account`, several weeks and tiers at once).
- **Size**: `Colossus` 59,589 CASM (72.7 %). **Gas** (test profile, release): a builder's first place, closing nothing, 26.5M, 9.3M; the worst
  closing (the heart's one forest, 256 stones) 157.8M, 49.8M; the heart's raise 174.3M, 53.2M; a claim 1.3M, 0.7M;
  `contracts/tests/gas.cairo` cl1 to cl10, each figure in `colossus.md`, "Measures".

## 23. The assembled set (D1, #1200)

The set as `scripts/deploy.sh` deploys it, from one command on a fresh devnet (`scripts/deploy.sh devnet`) or on
Sepolia, with or without the economy (`--no-economy`: no `Challenge`, `Collection`, `Economy`, `PavedToken`, `Vault`,
Faucet or `MockRouter`).

- **The wiring is data**: `contracts/deployments/set/wiring.json`, one row per address or allow-list (the contract, its
  setter and arguments, the view that reads it back, the group: `core`, `economy` or `no-economy`), 54 rows over 20
  contracts and the VRF provider. The script reads every row back, sends what is missing in one multicall and reads them
  all back again; the assembly test (`contracts/src/tests/assembly`) deploys and wires from the same table (its Cairo
  copy is generated, `scripts/wiring.py cairo`), then checks every row. `python3 -I scripts/wiring.py check` (the CI's
  build job) holds the table to the ABIs: every `set_*` that takes an address, on every contract, is a row or is listed
  under `elsewhere` with its reason (a deploy step of its own, the owner's, a test's).
- **The schedules are data**: `contracts/deployments/set/schedules.json`, the weekly calendar of each kind and its holders
  (Joust: `Guild`; Tournament: `Tournament`; Expedition: `Voyage`; Masterpiece: `Masterpiece`; Colossus: `Colossus`),
  set from the next week of the default calendar (open point 2 of #1178, the client's test calendar).
- **The PvP quests are data**: `contracts/deployments/set/quests.json`, the Weekly Raider and Weekly Stars of game-core
  (ids 20 and 21) and four PvP dailies (ids 22 to 25: an attack, three stars, a win, a three-star attack), defined and
  listed by the script's definitions step in both deployments, and by the assembly test from its generated copy.
  Without the economy the script defines none of the Challenge's quests (tasks 1 to 4, reported by the Challenge alone:
  never completed, a listed one would keep the week's credit out of reach), so the PvP quests are the ones its
  milestones and its credit count; the totals are first guesses to be calibrated.
- **The loop** (`paved::tests::assembly::player_loop`, three tests a deployment, each on a fresh one, both
  deployments): the days, found a village, save and activate a layout, attack (three stars), open and claim the
  chest, claim the day's milestone (the PvP dailies the attack completed), with the economy claim a quest (the
  Challenge's Daily Run, after a paid game surrendered), play the Puzzle (a build and a discard) and claim its day, buy
  a tile, buy a layout slot, upgrade the Town Hall; the cups, with the clock moved over a week, register to the
  Tournament, create a guild and register it to the Joust, the Tournament's draw, the Joust's pairing, the Joust's and
  the Tournament's games (a build and a discard each), and their claims; the boards, open and play the Expedition, the
  Masterpiece and the Colossus, and their claims. What a test cannot reach in a few steps (an attack's deck, the XP of
  earlier play, an event's bag, the Colossus's raised boards, a week's totals) is written in storage, as each
  feature's own tests do, and named where it is. One test for the whole loop ran at 11,180,912 Cairo steps, over
  snforge's ceiling of a test (the contracts' steps count in it): the CI's `test` job failed on it. The six tests run
  at 2.9 to 5.1 million steps each (the days with the economy the most: 5,103,771, with its paid game).
- **The loop on a fresh devnet** (`scripts/devnet-loop.sh [--no-economy]`, one command): it starts starknet-devnet,
  deploys the set with `scripts/deploy.sh devnet --unmerged` and plays the same loop with real transactions only
  (`scripts/signer/devnet-loop.mjs`, run by bun). Nothing is written in storage: the node's clock is moved
  (`devnet_setTime`); level 3 (300 XP: the Town Hall, a guild, the Expedition's claim) comes from fifteen three-star
  attacks, eight hours apart; the 13 Colossus boards are raised by the players. An attack's and a Trial game's moves are
  the first the node takes (its fee estimate passes). The Expedition and the Masterpiece are played every day of a
  week of the crowned wonder (`week % 4 == 2`), each move chosen on a copy of the board kept by game-core's rules
  (`Expedition`, `Masterpiece`, the bots of their parity fixtures) and its result checked against the chain's, so that
  both reach a tier: every claim of the week must pay, or the run fails. Each transaction's calls between the game's
  contracts are counted in its trace (`starknet_traceTransaction`) against the test's budgets. Both villages enter the
  pool at their first activated layout, through the wiring (#1330); the one stand-in left is the owner as `Matchmaker`'s
  operator to set the players' crowns (the assembly test sets them as a test shortcut).
- **The call budget is a test**: after each transaction the loop counts, in snforge's call trace, the contract calls
  between the game's contracts at any depth (the library calls to `Engine`, the VRF provider and the tokens apart), and
  fails on any other count than its budget. A call added to a transaction fails the CI's `test` job.
- **The CI's three checks**: a class over the cap fails `scripts/class-sizes.sh` (`CLASS_CAP`, the build job); a gas
  ceiling passed fails `contracts/tests/gas.cairo` (the test job); a call added fails the assembly test (the test job).

**One gap found, closed by #1330**: no contract of the set called `Matchmaker.join`, which is an operator's
(`set_operator`; the operator of v1 was the v1 `Village`, removed in #1189), so a founded village never entered the PvP
pool on a fresh deployment. Since #1330 (option (b), the default pending the owner's ruling) `Village` joins a village at
its first activated layout: a village with no layout has nothing to attack, so it does not enter the pool before then.
`Village` is an operator of `Matchmaker` and holds its address, two rows of the table; the loop drops its stand-in
operator, both players entering the pool through the wiring. The client's and the indexer's side of the Puzzle and the weekly events is #1329 (the village's and the
attack's are #742 and #743).

### Sizes (`scripts/class-sizes.sh`, release, CASM felts)

| Class | Sierra | CASM | Worst % of the cap | Margin |
|---|---:|---:|---:|---:|
| `Account` | 11,015 | 26,364 | 32.2 % | 55,556 |
| `Missions` | 21,778 | 48,130 | 58.8 % | 33,790 |
| `Village` | 4,990 | 11,168 | 13.6 % | 70,752 |
| `Matchmaker` | 15,259 | 36,512 | 44.6 % | 45,408 |
| `Arena` | 8,014 | 18,065 | 22.1 % | 63,855 |
| `Story` | 6,561 | 15,540 | 19.0 % | 66,380 |
| `Avatar` | 10,166 | 23,225 | 28.4 % | 58,695 |
| `Trial` | 8,051 | 19,304 | 23.6 % | 62,616 |
| `Tournament` | 10,689 | 26,630 | 32.5 % | 55,290 |
| `Guild` | 23,803 | 59,152 | 72.2 % | 22,768 |
| `Voyage` | 23,595 | 51,738 | 63.2 % | 30,182 |
| `Masterpiece` | 28,133 | 62,898 | 76.8 % | 19,022 |
| `Colossus` | 27,387 | 59,589 | 72.7 % | 22,331 |
| `Engine` | 29,731 | 65,973 | 80.5 % | 15,947 |
| `Challenge` | 6,634 | 16,562 | 20.2 % | 65,358 |
| `Collection` | 5,978 | 14,880 | 18.2 % | 67,040 |
| `Economy` | 10,645 | 29,975 | 36.6 % | 51,945 |
| `PavedToken` | 3,234 | 8,055 | 9.8 % | 73,865 |
| `Vault` | 12,077 | 31,069 | 37.9 % | 50,851 |
| `Faucet` | 2,798 | 7,453 | 9.1 % | 74,467 |
| `MockRouter` | 2,436 | 6,026 | 7.4 % | 75,894 |
| `MockVrfProvider` | 877 | 1,381 | 1.7 % | 80,539 |

The cap is Starknet's, 81,920 felts (open point of #1200: devnet and Sepolia, both with Starknet's cap); every class is
under the 90 % line (73,728). The largest are `Engine` (80.5 %, a class only), `Masterpiece` (76.8 %), `Colossus` and
`Guild` (72.7 % and 72.2 %). The test classes the build also lists (mocks and hosts) are left out of the table.

### Transactions: calls and gas (the loop, test profile)

The calls are the loop's assertion; the gas is the L2 gas of the one call, measured as `contracts/tests/gas.cairo`
measures it (`get_available_gas` around the call, after its cheats). Two figures where the two deployments' VRF words
drew other hands or decks. "-" in the plan's column: a transaction the plan's table did not list.

| Transaction | Calls | Plan (section 5) | L2 gas (test profile) |
|---|---:|---:|---:|
| found | 0 | 0 | 1,070,431 |
| save a layout | 1 | 1 | 1,192,344 |
| activate the first layout (#1330: `Matchmaker.join`) | 1 | 1 | 1,353,642 |
| activate a layout (a later one) | 0 | 1 | 348,240 |
| start an attack | 2 | 2 | 23,974,160 / 24,262,650 |
| an attack move | 0 | 0 | 7,659,645 |
| end of an attack | 3 | 3 | 15,792,148 / 15,994,066 |
| open a chest | 0 | 0 | 2,281,419 / 2,600,195 |
| claim a chest | 0 | 0 | 775,116 |
| claim a milestone | 1 | 1 | 970,935 |
| claim a quest (with the economy) | 1 | 1 | 986,343 |
| start a Puzzle game | 0 | 0 | 7,910,310 / 8,405,386 |
| a Puzzle build | 0 | 0 | 5,392,515 / 5,747,089 |
| a Puzzle discard | 0 | 0 | 2,516,125 / 2,616,266 |
| end a Puzzle game | 0 | 1 (0 if it reports nothing) | 2,046,655 |
| claim the Puzzle | 1 | 1 | 976,720 |
| buy a tile | 0 | 0 | 1,190,400 |
| buy a layout slot | 0 | 0 | 461,046 |
| upgrade the Town Hall | 0 | 0 | 496,350 |
| register to the Tournament | 1 | - | 1,469,896 |
| create a guild | 1 | - | 1,433,011 |
| register to the Joust | 0 | - | 1,469,851 |
| open the Expedition | 0 | - | 22,217,037 |
| an Expedition move | 0 | 0 | 6,300,248 |
| open the Masterpiece | 0 | - | 3,440,425 / 3,532,775 |
| a Masterpiece move | 0 | 0 | 5,386,175 / 5,441,585 |
| open the Colossus | 0 | 0 | 1,629,079 |
| raise a Colossus board | 0 | 0 | 49,358,700 / 50,629,215 |
| a Colossus tile | 0 | 0 | 20,823,525 / 21,083,924 |
| draw the Tournament | 0 | - | 3,040,864 |
| pair the Joust | 0 | - | 3,144,004 |
| start a Joust game | 1 | 1 | 8,816,741 / 8,956,942 |
| a Joust build | 0 | 0 | 6,498,971 / 6,850,132 |
| a Joust discard | 0 | 0 | 2,516,125 |
| end a Joust game | 1 | 2 | 3,106,145 |
| start a Tournament game | 1 | 1 | 10,123,767 / 10,276,793 |
| a Tournament build | 0 | 0 | 5,392,515 / 5,492,656 |
| a Tournament discard | 0 | 0 | 2,516,125 / 2,774,522 |
| end a Tournament game | 1 | 2 | 2,262,925 |
| claim the Tournament | 1 | 1 | 1,499,273 |
| settle the Joust | 0 | - | 879,920 |
| claim the Joust | 1 | 1 | 1,022,810 |
| claim the Expedition | 1 | 1 | 1,167,050 |
| claim the Masterpiece | 1 | 1 | 4,872,779 |
| claim the Colossus | 1 | 1 | 1,367,424 |

Three transactions make fewer calls than the plan's table: a later activation of a layout reads the slot `Village` holds
(0, plan 1: only saving one spends through `Account`; the first activation makes its 1, `Matchmaker.join`, #1330), and the end of a Puzzle, Joust or Tournament game reports nothing to
`Missions` (no task counts it), so it makes 0 (Puzzle) or 1 (`Organiser.record`) where the plan counted the `Herald`.

## How it was measured

- **Toolchain**: scarb 2.20.1 and snforge 0.64.0 (`.tool-versions`), on a Linux build machine on 2026-12-01, through its
  `scarb` wrapper (one heavy Cairo run at a time, an 8 GB memory scope). Peak RSS (`/usr/bin/time -v`): the prototype's
  release build 737,216 kB, its gas runs 654,656 to 851,236 kB; the release build of `contracts/` 5,347,644 kB.
- **The prototype**: a scratch Scarb package outside the repository (`starknet` 2.20.1, `snforge_std` 0.64.0, the dev
  profile's `inlining-strategy = "avoid"` copied from `contracts/Scarb.toml`), deleted after the measure; no Cairo of it
  is merged. Sizes from `scarb --release build` (`casm = true`), counted as `scripts/class-sizes.sh` counts them. Gas
  from `snforge test` (test profile) and `snforge test --release`, each figure the delta of `get_available_gas` around
  one call; both runs give the same figures on a rerun. The `lib_` rows of section 2 were added to `Caller` after the
  first run; in the run that measured them the test-profile figures of the other rows moved by 100 (the class grew)
  and the release figures did not move. Section 2 gives that run's figures.
- **Today's sizes**: `scripts/class-sizes.sh` on `7aac64b5a`, and the per-module split from the same build's class
  files.
- **Code paths** (section 5, calls): read from `contracts/src/systems/` on `7aac64b5a`.
- **Section 23** (2026-12-07, base `8785256c1`, the same toolchain and wrapper): the sizes from `scripts/class-sizes.sh`
  (peak RSS 7,063,516 kB); the calls and the gas from `snforge test paved::tests::assembly` (test profile), each
  transaction's line printed by the loop; the whole set deployed on starknet-devnet 0.10.0 by `scripts/deploy.sh devnet
  --unmerged`, and again with `--no-economy` on a fresh node, each through its smoke. Revised on 2026-12-08 (the six
  tests): the gas from `snforge test paved::tests::assembly --max-n-steps 5000000` (all six pass under half of the
  ceiling), the steps from the same tests run with `--tracked-resource cairo-steps --detailed-resources` (largest
  4,356,024, the days with the economy; the whole loop before the split, 11,180,912).
