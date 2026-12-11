# Chain integration conventions

How a contract of Contracts v2 reaches the client: its module in `@paved/chain`, its keys in the deployment file, its events in
the indexer, its source in the app. Written with the Puzzle's and the weekly events' integration (#1329). The village's (#742)
and the attack's (#743) integrations follow the same steps.

## 1. One module per contract in `@paved/chain`

- **The module.** A contract `Foo` gets one module, `packages/chain/src/foo.ts`, named after the contract and not after the mode.
  For example, `voyage.ts` is the Expedition's and `guild.ts` covers the guilds and the Joust. The module holds:
  - `FooViews extends ContractReader`: one method per view, each decoding to a named TypeScript type;
  - `FooWrites extends ContractWriter<FooRefusal>`: one method per write, each answering what its receipt says;
  - the pure helpers of its packed words, such as `trialContext`, `bagPlans`, `masterpieceHand` and `colossusCell`;
  - the receipt readers, `fooThingOf(events)`.

  The shared base is `contract.ts`.
- **The ABI.** It is imported in `abis.ts`, added to `ABIS` and to `createCodecs`, and its name goes in `ContractName`. The event
  contracts are also listed in `EVENT_CONTRACTS`.
- **The client.** The modules are grouped on `PavedClient`:
  - `client.play` holds the views (`EventViews`, in `event-client.ts`);
  - `client.playWrites(writer)` holds one account's writes (`EventWrites`).

  A new group, such as the village's, gets its own pair in the same way (for example `client.village` and
  `client.villageWrites(writer)`). It never adds methods to `PavedWriter`.
- **Naming:**
  - methods are the entry point in camelCase (`draw_salt` becomes `drawSalt`);
  - a write keeps the contract's verb (`open`, `play`, `claim`);
  - the views of a calendar are `clock(now)`, read through `clockAt(reader, SCHEDULE_KIND.x, now)`.
- **Errors:**
  - A view's failure is a `ViewError`: `not-configured` for a contract absent from the deployment, `rpc` for the node.
  - A write's revert that the player can cause is a typed refusal. The module lists them as
    `FOO_REFUSALS: Refusals<FooRefusal>`, each with the contract's revert text and the text shown to the player. The base
    throws `RefusedError { contract, reason, message, txHash }` when the revert holds one, either as a string or as its
    short-string hex. Any other failure stays the writer's `WriteError`. A screen tests `error instanceof RefusedError` and
    reads `error.reason`, never the revert text.
- **Receipts.** A write answers `WriteResult` plus what its receipt says (`gameId`, `cobbles`, `tier`, ...), read from the
  decoded events with `eventOf` and `eventsOf`. A write that needs an event the receipt lacks throws, so it never answers a
  guess.
- **Randomness.** A drawing write passes its salt to `send(build, salt)`. The salt is read from the contract's own view
  (`spawn_salt`, `draw_salt`, `pair_salt`, or `draw(game).draws`). The base puts `request_random` on the deployment's VRF
  provider first. With no provider, or a null salt, the write goes alone.
- **Tests:**
  - a unit test with fakes (`test/play-contracts.test.ts`): the packed words, the calls' order and arguments, refusals and
    receipts;
  - a devnet loop gated by `PAVED_E2E=1` (`test/events-devnet.test.ts`, run with `bun run test:events`) that plays the contract
    through the module, moving the clock with `devnet_increaseTime` as the contracts' assembly tests move it.

## 2. The deployment file: every v2 key optional

- `deployment.ts` reads the contracts the client calls from `contracts.<Name>.address`, and an absent or zero key reads `""`.
  The v2 keys are all optional:
  - `Account`, `Missions`, `Avatar`, `Village`, `Rewards`, `Matchmaker`, `Arena`, `Story`;
  - the event contracts `Trial`, `Tournament`, `Guild`, `Voyage`, `Masterpiece`, `Colossus`.
- A module whose key is `""` refuses its reads with `not-configured` and its writes with a `WriteError`, without sending
  anything. A new contract adds its key to `OPTIONAL` and to `Deployment["addresses"]`.
- **No economy (`--no-economy`).** The file has no `token` and no `Challenge`. Such a deployment is still configured when it
  names an RPC URL and a `Trial`:
  - `tokenDecimals` is null;
  - `resolveEconomyDeployment` is not configured, so the economy's hooks answer null.

  `missing` still names "Challenge address" when there is neither a Challenge nor a Trial.
- **No VRF provider.** `vrfProvider` is `""` (any network but devnet, without `VITE_VRF_PROVIDER` or `vrf_provider`). The
  drawing writes then go without their request.

## 3. Indexer events: tables and routes

### Rust (`services/crates`, the indexer of #1216)

Each mode is one domain of the indexer crate, made of `<domain>.sql` and `<domain>.rs`. Examples: `trial`, `puzzle`,
`tournament`, `joust`, `expedition`, `masterpiece` and `colossus`. A new domain is added in these steps:

1. **The source.** The contract's address is read from the deployment file (`chain/src/deployment.rs`, optional). Its events'
   names go in `chain/src/events/names.rs`; the follow loop filters them by the contract's address.
2. **Decoding.** `indexer/src/decode.rs` dispatches each event of the domain's contract to `<domain>::decode`. The decoder
   reads the fields by their ABI order into a typed event.
3. **Applying.** `indexer/src/apply.rs` dispatches to `<domain>::apply(tx, fields, event, [block, tx, idx])`, which writes
   the domain's tables. Every row carries its `block`, so a rewind deletes `WHERE block > ?`: add each table to `store.rs`'s
   rewind list and to its key list. A domain whose history may be pruned implements `prune` (as the Expedition and the
   Puzzle do): it keeps the final results of the periods over.
4. **Tables.** The tables are declared in `<domain>.sql` and included in `store.rs`'s schema. Each table answers one read
   of a screen: a week's state, a player's board or game, a ranking ordered as the contract orders its ties.
5. **Routes.** `api.rs` matches `["", "v1", "<domain>", ..]` to `<domain>::route`. Answers are read as of the served block.
   The paths are `/v1/<mode>/weeks/{week}...` for a weekly event and `/v1/<mode>/games/{id}` for a game, with
   `/v1/players/{id}/<mode>/...` for a player's own list.
6. **Wire types.** Each answer is a struct in `protocol/src/wire/indexer.rs`, exported with ts-rs into
   `packages/chain/src/wire.ts`; that file is generated and never edited by hand. After a change to `services/crates/protocol`,
   rebuild the WASM (`packages/protocol/scripts/build-wasm.sh`) and commit it.
7. **Tests.** Add the domain's store tests in `indexer/tests/`, then a devnet comparison of the routes against the contract's
   views, as `packages/indexer/test/devnet/joust.test.ts` does.

`services.md`, section 8.2, lists every route with its tables.

### TypeScript (`packages/indexer`)

- The TypeScript indexer is frozen since #1216: it serves only its v1 routes, and new domains are the Rust indexer's alone.
- A new contract appears in `packages/indexer` only through its conformance types:
  - its address in `HeadContracts`, marked "read by the Rust indexer only";
  - the wire types the conformance tests hold against the Rust answers.
- In `@paved/chain`, a Rust route is read through `IndexerClient.wire<T>(path, params)`: the envelope is checked there and the
  body is typed by `wire.ts`. Each group of routes gets a small reader that builds the paths and parameters, as
  `EventIndexer` (`event-indexer.ts`) does for the Puzzle's and the events' routes. On a TypeScript indexer, those reads
  answer `not-found`.

## 4. The app: from the mock to the chain, network by network

- **The data source.** It is set per build (`data/source-of.ts`):
  - `VITE_DATA_SOURCE` set to `mock` or `chain` wins;
  - otherwise the networks of `MOCK_BY_DEFAULT` (Sepolia) are `mock` and every other network is `chain`.

  On `mock` every source is the device's ledger (`data/mock/app.ts`) and nothing is read from a node.
- **A mode on `chain`.** Each mode's source implements the interface its mock implements (`data/<mode>-source.ts`), in
  `data/chain/<mode>.ts`. It is built from a `PlayChain` (`data/chain/play.ts`), which holds:
  - the views;
  - the signer's writes;
  - the event indexer;
  - the chain's time.

  Its builder is registered in `data/play-client.ts` (`BUILDERS`), together with the contracts it needs (`PLAY_CONTRACTS`).
- **Network by network.** `routes/sources.ts`' `lazyPlay(mode, signer)` loads the chain's chunk at the first call and serves
  either source:
  - the chain's, when the deployment names every contract of the mode;
  - the mock's, when it does not. That is a network whose classes predate the mode, so the mock answers only there.

  No flag is needed: deploying the classes on a network switches it.
- **The signer.** `DataSources.play(signer)` gives the modes' sources again with the wallet's signer, and `WalletProvider`
  spreads them over the sources whenever the account changes. The writes need a `PavedWriter` signer. A mode with no source
  in the sources (a test's) keeps its hooks `unavailable`.
- **Games on the device.** A game played on chain is replayed on the device as the mock's:
  - its spawn comes from its seed;
  - every later tile is the chain's draw, given as `PuzzleGameRecord.drawn` and supplied to `SeededChallenge` with
    `supplyDrawn`;
  - each move's answer (`SeededPlayAnswer`) names the tiles the move drew.

  A source of another engine (the village's, the attack's) gives its records in the same way: everything the device cannot
  derive comes from the chain, in the record and in each move's answer.
- **Tests:** each chain source gets a test in `packages/app/__tests__/chain-<mode>.test.ts` on fakes of `PlayChain`. The fakes
  are a game-core engine standing for the chain where a game is replayed.
