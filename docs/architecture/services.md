# The off-chain services in Rust: one workspace, two processes, a protocol crate shared with the clients (#1217, design)

Design note for #1217 (F1 of the Services v1 plan, #1216). **Documents only**: no Rust, no TypeScript, no Cairo. It fixes the
layout and the rules the plan's work issues (#1218 to #1238) follow, and it amends four older notes where the plan changes them
(section 10).

The owner's decisions bind (2026-12-03, #1216 and #1217; entries in `docs/programme/DECISIONS.md`):

- **Rust for the off-chain services**: the indexer, for its performance, and the social service (chat, follows, guild requests,
  moderation) with it.
- **One Cargo workspace, two processes**: the indexer and the social service are deployed apart; the social features are not
  split further.
- **The social rules are the backend's**: the clients (the web one today, a Swift one later) show what the service answers and
  carry no copy of the rules.
- **What a client must do itself** (sign a message, encrypt and decrypt) lives in **one shared Rust crate**, built for the
  services, for the web (WASM) and for Swift.

The note's own open points keep their defaults until the owner answers on #1217 (section 12).

Sources: #1216, #1217; `social.md` (#956), `messaging-encryption.md` (#998), `indexer.md`, `docs/client/indexer-hosting.md`,
`accounts.md` (#918); `packages/indexer/src/server.ts` (the routes, main at `bc65c550b`), `packages/game-core/src/social/`
(`chat.ts`, `follow.ts`, `guild.ts`, `presence.ts`, `search.ts`, `ranking.ts`, `e2e.ts`) and
`packages/app/src/data/social-source.ts` (`SocialSource`, `FollowSource`, `GuildSource`, `ChatSource`).

## 1. Summary

- **One Cargo workspace, `services/`**, at the repository's root: the crates `protocol`, `chain`, `indexer` and `social`, and one
  binary, `paved-services`, started with a role: `indexer`, `social` or `all`.
- **Two processes in production**, one per role. The indexer's database is rebuilt from the chain and may be dropped; the social
  one is not and carries retention, deletion on request and backups. A redeploy or a rebuild of one never cuts the other.
  `all` is for development and the tests only.
- **The social service reads the chain through the indexer's API** (membership, rank, level, crowns, names, key history), not
  through the node. The node's RPC is kept for one thing: the signature check of a deployed account at login.
- **The rules' authority is the social service.** It refuses with stable codes, and `GET /v1/config` serves the figures a client
  needs to draw its interface. game-core's social rules stay the mock's and the source of the parity fixtures, never a runtime
  dependency of the service.
- **What a client must hold** (SNIP-12 typed data and signatures, the end-to-end encryption, the wire types) is the `protocol`
  crate: WASM for the web client, UniFFI for the Swift one.
- **The databases**: SQLite in WAL mode for both, one file each, as measured today (open point 1).
- **Presence** gets a writer: the service writes `lastSeen` on an authenticated request or socket frame, at most once a minute per
  player.

## 2. The workspace

```
services/
  Cargo.toml            the workspace: members, shared versions, lints (unsafe_code = "forbid", clippy unwrap_used and
                        expect_used denied outside tests)
  Cargo.lock            committed: every dependency pinned
  rust-toolchain.toml   the toolchain, pinned (as .tool-versions pins Scarb)
  crates/
    protocol/           pure, no I/O
    chain/              the RPC reader and the decoders
    indexer/            the indexer: store, follow loop, read API
    social/             the social service: store, login, rules, API, socket
  bin/
    paved-services/     the one binary: parses the role and the options, starts the role's tasks
```

Each crate, with its reason:

| Crate | Holds | Depends on | Why apart |
|---|---|---|---|
| `protocol` | SNIP-12 typed data (Paved's domains and types: `Paved Social` login, `Message`, `Epoch`, the directory's binding, the guild's signed requests and invitations), the Stark signature check against a public key, the end-to-end encryption of `messaging-encryption.md` (X25519, HKDF, XChaCha20-Poly1305, HPKE wraps, franking), the wire types of the social API and the socket, the stable refusal codes, the word filter applied to a served list | nothing of the workspace; no I/O, no clock, no randomness of its own (the caller passes the random bytes and the time) | It is the one crate built three ways (native, `wasm32-unknown-unknown`, the Swift targets). Pure, it is tested with vectors only, and the same vectors run in game-core and in `Guild`'s Cairo tests |
| `chain` | The JSON-RPC 0.10 reader (blocks, `starknet_getEvents` by range, the L1-accepted block, `call`), the strict event decoders checked against `contracts/abis/`, the deployment file of `contracts/deployments/` | `protocol` (felts, addresses) | The indexer's input, as `packages/indexer`'s `chain.ts`, `events.ts` and `deployment.ts` are today. The social service uses only its `call`, for `is_valid_signature` |
| `indexer` | The store (tables, schema version, rewinds), the follow loop (by range below the L1-accepted block, block by block above it, the reorgs), the derived tables, the read API, the names' lookup, the rate limit | `chain`, `protocol` | Its database is disposable: everything in it comes from `chain` |
| `social` | The store (follows, blocks, mutes, reports, messages, envelopes, the directory, epochs, requests, invitations, descriptions, announcements, sessions, presence), login and sessions, the rules, the HTTP API, the socket, moderation, retention and backups | `protocol`, `chain` (the login's `call` only), and the indexer's API over HTTP | Its database cannot be rebuilt (section 3) |
| `paved-services` | `main`: the role, the options, the logs, the signals | `indexer`, `social` | One build, one artefact to ship and pin; the role picks what runs |

**The binary with a role.** `paved-services --role indexer|social|all`, with each role's own options (the indexer's mirror
`packages/indexer`'s: `--deployment`, `--rpc`, `--db`, `--port`, `--range`, `--concurrency`, `--depth`; the social service's:
`--db`, `--port`, `--indexer-url`, `--rpc`, `--origin`, the session key's file). `all` runs both in one process on two ports, the
social service pointed at the local indexer: one command for a developer and for the end-to-end tests. In production each systemd
unit runs one role (section 3).

**The folder's name** is `services/` (open point 2): what it holds is the off-chain services, as `contracts/` holds the contracts
and `packages/` the TypeScript packages. `crates/` is a level inside it.

**The repository's rules for the Rust code** (#1216's constraints, set in #1218): `cargo fmt --check`, `cargo clippy -- -D
warnings` and `cargo test` of the touched crates in the check and in CI; no `unsafe` outside generated bindings (UniFFI's); no
`unwrap` or `expect` on a path that handles a request or a block; every dependency pinned by `Cargo.lock`, named in its pull
request with its licence, and added to the third-party notices; nothing fetched at run time from a third party but the chain's
RPC and the names' lookup the indexer already has.

## 3. Two processes, not one

| | Indexer | Social service |
|---|---|---|
| Its data | Derived from the chain, rebuilt by `rebuild` | Players' own: messages, follows, reports; not on chain, not rebuildable |
| Losing the database | A rebuild (minutes, section 9) | Data lost: backups each day, restored by hand |
| Its pace | The blocks' | The players' (sockets, writes) |
| Its surface | Read-only `GET` | Public writes, logins, a socket |
| A redeploy | Often with a schema change and a rebuild, during which it answers 503 `loading` | Must keep the sockets short: a restart drops them and the clients reconnect |

So the two never share a process in production: a rebuild of the indexer (503 for minutes) must not take the chat down, and a
restart of the social service (sockets dropped) must not set the indexer back. They share the host (`social.md`, open point 7),
the TLS proxy and the allowed origin, each with its own subdomain, unit, user, database file and memory cap.

**While the indexer is down**, the social service keeps serving what it holds (messages, follows) and refuses only what needs a
chain fact it cannot read: a guild action, a World message from a player whose level it has not cached (section 5,
`chain-unavailable`). It caches the facts it read for a short time (a player's level and guild, a minute), never as the truth.

## 4. The social service reads the chain through the indexer

Every chain fact the service checks is one the indexer already serves or will serve (I8, #1230): a player's guild and rank, the
guild's members and join type, a player's level and crowns, the player names, the accounts' key history (`OwnerAdded`,
`OwnerRemoved`). Reading them from the indexer:

- is **cheaper**: one local HTTP request instead of one or more `call`s to the node, which is rate-limited and paid;
- gives **one view of the chain**: the client lists the guild's members from the indexer, and the service checks a rank against
  the same rows; through the node they could disagree for the blocks the indexer has not read yet;
- keeps the **service small**: no event follower of its own, no reorg handling.

The service passes the indexer's served block with each check it makes; a fact older than the block the client acted on (the
client sends the block it read, as `head.number` of the indexer's envelope) is read again, then refused with `chain-behind` if the
indexer is still behind it.

**The fallback is the RPC, for one check**: a deployed account's signature at login, `is_valid_signature` (`social.md`, 5.3). It
cannot come from the indexer, which reads events, not account classes. An account not deployed yet keeps the counterfactual check
of `social.md` (5.3), in `protocol`, with no call at all.

## 5. The rules' authority

- **The service decides.** Every rule of `chat.ts`, `follow.ts` and `guild.ts` that a write must pass is enforced in `social`,
  in Rust. A refusal is an HTTP 4xx (or a socket frame) with a **stable code**: `{ "code": "rate-limited", "detail": "..." }`.
  The codes are those of game-core's refusal types where one exists (`ChatRefusal`, `FollowRefusal`, `BlockRefusal`,
  `GuildRefusal`: `self`, `blocking`, `blocked`, `limit`, `rank`, `rank-not-above`, `top-rank`, `bottom-rank`, ...), so a client
  maps them to the same texts it shows today; the new ones are the service's (`unauthenticated`, `chain-behind`,
  `chain-unavailable`, `not-found`, `invalid`, and `internal` for the service's own failure, S1 #1231). The list is
  `protocol`'s, an enum with its strings; a code is never renamed, only added.
- **`GET /v1/config`** serves the figures a client draws with, so the interface shows a counter, a disabled button or a wait
  before it asks: the lengths (`CHAT_MESSAGE_MAX` 200, `GUILD_DESCRIPTION_MAX` 150, `GUILD_ANNOUNCEMENT_MAX` 500,
  `GUILD_REQUEST_MESSAGE_MAX` 100, `GUILD_KICK_REASON_MAX` 100, the guild name's 3 and 20), the intervals (`CHAT_WORLD_INTERVAL_S`
  5, `CHAT_WORLD_PER_MINUTE` 10, `CHAT_INTERVAL_S` 2, `GUILD_KICK_COOLDOWN_S`), the caps (`FOLLOW_LIMIT` 500,
  `GUILD_MAX_MEMBERS` 50), the levels (`CHAT_WORLD_MIN_LEVEL` 2), the ranks and their rights (`GUILD_RIGHTS`), `ONLINE_WINDOW_S`,
  the word list's version, the page sizes, and the messages' retention (the World 7 days, a guild 90, a private
  conversation a year: `social.md` 5.2). The figures are the service's configuration; a client that shows a figure
  shows the served one. A client that draws before the answer uses none (the control is enabled, the service refuses).
- **game-core's social rules stay**, for two uses only: the mock the client's pages and stories run on (`SocialSource` and its
  fakes), and the **parity fixtures**. They are never a runtime dependency of the service, and the client's real source (S7,
  #1237) does not call them to decide anything.
- **The parity fixtures**: `contracts/fixtures/social.json` (`social.md`, section 7) gains the follow and chat cases beside the
  guild ones. The same file is replayed by game-core's tests (against the mock's rules), by `social`'s tests (against the
  service's) and by `Guild`'s snforge tests (the guild cases). A rule changed in one place fails the others' replay in CI. The
  `protocol` crate has its own vectors (SNIP-12 hashes, signatures, envelopes), replayed by game-core's `e2e.ts` tests while the
  mock keeps its TypeScript copy.
- **What the clients still check** before sending, for the interface only: the length counter and the wait, from `/v1/config`.
  A check skipped or wrong in a client is caught by the service; no rule is enforced only in a client (#1216's acceptance). The
  one exception is the text of an encrypted message, which the service cannot read (`messaging-encryption.md`, section 7): the
  readers' clients check its length and filter its words after opening it, with `protocol`'s code and the served word list.

## 6. What the clients hold: the `protocol` crate

A client must sign (the login's challenge, each message, each signed request) and must seal and open the encrypted messages; a
service cannot do it for them. That code is written once, in `protocol`:

- **The web client** loads it as WASM (`wasm-bindgen`), in the chat's lazy chunk (the bundle rule of the client), from F5
  (#1221). It replaces game-core's `e2e.ts` in the client's real source; the mock keeps `e2e.ts` until S7 (#1237) decides whether
  it uses the WASM too.
- **The Swift client** links it through UniFFI, built in CI from F6 (#1222).
- **The services** link it natively: the social service checks the signatures and the envelopes' format with the same code the
  clients sign and seal with.

What `protocol` does not hold: the rules (section 5), the HTTP client, the storage of keys. It holds one mechanism a reader
needs after opening an encrypted message, which the service cannot read: the length check and the word filter, applied with the
limit and the list the service serves (`/v1/config`), never with figures of its own. Each client keeps its keys in its own
store (the browser's, the keychain) and passes the bytes; the crate takes the random bytes from the caller, so it has no platform
dependency.

## 7. The databases

Default (open point 1): **SQLite in WAL mode for both, one file each**, as the TypeScript indexer runs today (`node:sqlite`, about
130 MB resident on Sepolia, `indexer-hosting.md`). One replica of each process is the plan's assumption: a few thousand sockets
at once at most for 10,000 daily players (`social.md`, 5.2), which one process holds.

- The **indexer's** file keeps the schema version and the refusal of an older schema, as today; `rebuild` empties it.
- The **social service's** file is named by `--social-db` (`PAVED_SOCIAL_DB`), required with `--role social` or `all`
  (S1, #1231). Its schema moves by numbered migrations (`crates/social/src/migrations/`, `PRAGMA user_version`), applied
  in one transaction at start and never edited once merged; a file of another program (its `application_id` is not the
  service's) or of a newer version is refused before the ports open. One writer connection; the reads use a small pool.
- The **social service's login** (S1 part 2, #1231) also needs `--social-origin` (`PAVED_SOCIAL_ORIGIN`), its origin as
  the clients reach it, which each challenge names, and `--deployment`, whose `chain_id` the signatures are checked on; the
  node is `PAVED_RPC_URL` (or the devnet file's local node), called only for a deployed account's `is_valid_signature` and
  its key (`get_public_key`, at the login and at each session's renewal, at most every 10 minutes per player: a rotated key
  ends the account's sessions; a key that cannot be read leaves the session to its expiry, unrenewed). The key a session
  keeps is the one that made the login's signature. `POST /v1/session/challenge` gives a nonce for 5 minutes, kept in
  the file and taken once; `POST /v1/session` trades the signed challenge for a session. Both count 20 a minute per client address. The units on
  the host and their values are #1238's (the owner's act).
- The **World's levels and word list** (S3, #1233 part 2) need `--social-indexer` (`PAVED_SOCIAL_INDEXER`, required with
  `--role social` or `all`), the indexer's origin, read for a writer's level (`GET /v1/players/{id}/cobbles`, kept a
  minute; the indexer down and the level not kept: `chain-unavailable`), and take `--social-words` (`PAVED_SOCIAL_WORDS`),
  the word list's file, one word a line, blank lines and `#` comments skipped (none: nothing is filtered, and the version in
  `/v1/config` is 0). `GET /v1/words` serves the list and its version. Writing (part 3):
  `POST /v1/conversations/world` takes a signed `WorldMessage` (its key the session's, its counter rising, its time within
  5 minutes of the service's), then game-core's rules in their order, then the reply's target; the filtered text is served,
  the text as signed kept for the moderators, and a message's repeat key outlives its deletion. Reading, deleting and
  reports (part 4): `GET /v1/conversations/world?before=` serves a page of 50, oldest first, to anyone, a guest included
  (its `write_refusal` is `unauthenticated` for a guest, `chain-unavailable` for a player whose level cannot be read);
  `POST /v1/conversations/world/messages/{id}/delete` is the author's (the texts and signature go, unless a report holds
  the message); `POST /v1/reports` takes a World report, once per player and message (20 a minute per player). Mutes,
  read marks and the overview (part 10): the mutes of `POST /v1/me/mute` (S2) are the one mute store, which hides an
  author from the muter's World page, sockets and counts; `POST /v1/conversations/world/read` keeps the World's last
  message id as the player's read mark, and a message after it, another's, not deleted and not hidden, is unread;
  `GET /v1/chat` serves the overview (the World with its last message and unread count, which never badges: the badge
  and the requests are 0 until S4, #1234), and the page and each socket head carry the same count;
  `POST /v1/me/notice-seen` and `POST /v1/me/chat-visited` keep when the player first saw the private messages'
  notice and opened the Chat tab. The units' values on the host are the owner's act.
- The **key directory** (S4, #1234 part 1, `messaging-encryption.md` 3): `POST /v1/keys` takes a `KeyBinding` of the
  session's account, signed by its key (the session's, or the account's contract for one that tells no key) within 5
  minutes of the service's clock, when its version rises, or for the same version and public key signed again (a login
  added, 4.2), which replaces that version's signature; a version never goes back. `GET /v1/keys/{address}` serves every
  version, oldest first, each with when the service took it (a re-signing anew), to anyone (none for an account that published none).
  Private messages (part 2, `messaging-encryption.md` 5 and 7): `POST /v1/conversations/dm:<a>:<b>` takes a
  `SealedPost` from one of its two players (any other is `not-found`). The checks, in this order (the first that fails is
  the answer): the form (a 24-byte nonce and a 1,040-byte ciphertext that give the signed `sealed`, a time within 5
  minutes, a counter and key versions from 1; else `invalid`), the sender's signature over `Message` (`bad-signature`),
  a block either way (`blocking`, `blocked`), a declined request (`declined`), a reader with no key (`no-key`), the two
  key versions the directory's (`invalid`), 2 seconds since the sender's last message there (`too-fast`), the counter above the sender's last there
  (`invalid`), and a reply's target in the conversation (`not-found`). The envelope is kept as signed, never a text.
  Requests and reading (part 3, `chat.ts`'s `PrivateStanding`): friends (a mutual follow) talk directly, guildmates too
  once the indexer serves the guilds (#1230); a stranger's first message waits as the other's request until they write
  or accept it (`POST /v1/conversations/dm:<a>:<b>/answer`, `not-a-request` for anything else), and once declined it
  refuses the stranger's next (`declined`). `GET /v1/conversations/dm:<a>:<b>?before=` serves one of the two players a
  page of 50, oldest first, without the authors they block, with the standing, `awaits_reply`, the `write_refusal` and
  `next_send_at`. The envelopes are kept a year, then dropped; an unanswered request lapses with them. Migration 13
  counts a message kept from before it as its author's acceptance.
  Guild epochs and conversation (part 4, `messaging-encryption.md` 6 and 7), each route a member's at the indexer's head
  (`GET /v1/guilds/{id}` and `/log?kinds=membership`, #1230, both answers of one served block, number and hash;
  `not-in-guild` otherwise): `POST /v1/guilds/{id}/epochs` takes an
  `EpochRecord` signed by its creator within 5 minutes, epoch N+1 once (`epoch-taken` after; a number skipped is
  `invalid`), when its block is not past the indexer's head (`chain-behind`) nor before the guild's last joining, leave
  or kick (`epoch-stale`), its wraps are the members at the head, in order, as signed (so the set at its block: no change
  lies between), and each wrap names the member's current key version (`invalid`; `no-key` for a member with none).
  `GET /v1/guilds/{id}/epochs?from=` serves them in pages of 50, oldest first, and
  `GET /v1/guilds/{id}/epochs/current` the latest (`not-found` before the first). `POST /v1/guilds/{id}/epochs/request`
  keeps when a member asked for the next (a change their client saw first, part 4a2). The next epoch falls due (6.2) at
  the first of: a joining, a leave or a kick after the latest's block (the indexer's membership log), a binding taken of
  a member it wraps (a new key version, or the same key signed again by a rotated account key; marked on the epoch as
  the directory takes it, migration 15) and a member's request; a guild with no epoch has its first due from its last
  change. A membership change seen is marked too, so its time stays once the log (its latest 100) drops it; one the log
  dropped unseen, with nothing marked, counts from the earlier of the epoch's acceptance and the oldest change served.
  `GET /v1/conversations/guild:<id>?before=` serves a member a page of 50, oldest first, without the authors they block
  or mute (`not-found` for another; `chain-unavailable` while the indexer cannot be read). While the next epoch is due,
  its `write_refusal` is `epoch-stale` (also with no epoch yet), so that a member's client starts the next. `POST /v1/conversations/guild:<id>` (part 4b) takes a `SealedPost` with the private
  form checks, sealed under the latest epoch (an older one is `epoch-stale`) by a member holding a wrap of the version it
  names, at most one each `chat_interval_s`; once the next is due it is still taken 60 seconds (#1234's open point 1),
  then refused `epoch-stale`. The envelopes are kept 90 days; the socket does not serve the guild's or the private
  conversations' events yet.
- **Moderation** (S6, #1236 part 1, `social.md` 5.2, `messaging-encryption.md` 8). `POST /v1/reports` also takes a
  guild's or a private conversation's message, from a reader of it (any other is `not-found`), with `revealed`: the
  reported message and up to the 5 before it, each with its text and franking key. Every one must give the commitment
  its sender signed (the stored envelope, whose signature the service checked when it took it), the reported one
  included, none outside that window nor twice; one that does not refuses the whole report (`invalid`), so nothing forged
  enters the queue. The queue keeps the revealed texts, never the keys, and nothing else of the conversation. A World
  report reveals nothing: the service holds the original signed text. The rows of those conversations now say
  `may_report` for another's message. The moderators' tools are a command line on the host, on the database file
  (`paved-services admin --social-db <file> --moderator <name> ...`, never over the network), answering JSON lines:
  `reports [--all]` and `report <id>` (a World message's original text, its signature and signed fields, its filtered
  text and the 5 messages on each side; a sealed report's revealed messages only), `handle <id>`,
  `delete <conversation> <id>` (served "Message deleted"; a reported World message keeps its original, filtered text and
  signature for review, which only the report shows), `mute <address> --for <duration>` and `unmute` (the World refuses the account's messages, `muted`, with the
  end as `retry_at`; its page says `write_refusal` `muted` and `next_send_at` the end), `ban <address> [--for <duration>]`
  and `unban` (its sessions end, a login is refused `banned` with the end, none for a ban with no end), `words`,
  `words add <word>` and `words remove <word>` (the World's list is the database's from migration 18: `--social-words`
  seeds it once, while it holds no word and no moderator changed it), and `log`. Each action is appended to the
  moderation log with its moderator in the same transaction; the database refuses to edit or delete a log entry. The
  running service reads the changes from the file: a ban at the next request, a mute and the word list at the next
  message. A World deletion is numbered as the World's event in the file, which no broadcast carries: a socket sends the
  events it skipped before the next one it is broadcast, and one left behind the file's head for a whole tick (2 seconds;
  the head read at most once a second for every socket together) reads them from the file; a resume replays them.
- The **social service's** file is backed up each day, encrypted, off the host, kept 7 days (`social.md`, 5.2), with SQLite's
  online backup; restored by hand once before the service opens (S6, #1236).
- **PostgreSQL for the social service** is the alternative if more than one replica is wanted. The store is behind a trait in
  `social`, so the move is one implementation, not a rewrite; it is not built now.

## 8. The API's rules

- **Versioned under `/v1`**, both processes; a breaking change is a `/v2` beside it.
- **The indexer's envelope is kept** answer for answer (`version`, `status`, `head`, `behind`, then the rows; 503 with the state
  while `loading`, `rewinding` or `halted`), so `IndexerClient` does not change (#1216's acceptance, I4 #1226).
- **The social service's errors** are `{ "code", "detail" }` (section 5): `code` stable, `detail` for a human, never parsed.
- **The wire types** (#1219) are `protocol`'s `wire` module, as `serde` types: the indexer's answers (`indexer`), and the
  social service's frame (`social`: `SocialError`, its codes one `ErrorCode` enum, the login, `/v1/config`, the pages and
  the socket's frames), its players' routes (`players`: profiles, search, follows, blocks, mutes, presence, reports), its
  messages' (`chat`: the World, the sealed envelopes, the key directory, the guilds' epochs) and its guilds'
  (`guild`: the signed requests and invitations, the description, the announcements). Each type's doc names its route.
  Their TypeScript declaration is generated with `ts-rs` and committed as `packages/chain/src/wire.ts` (exported as
  `wire`); `protocol`'s tests fail when the two differ, `@paved/indexer`'s typecheck holds the indexer's answers identical
  to its `api.ts` until I5 (#1227), and `@paved/chain`'s holds the codes and kinds against game-core's. S1 to S6 build
  these routes; a route they change or add changes its types there.
- **Lists use cursors**: an opaque `cursor` in, `next` out (null at the end), with a `limit` capped by the route. The indexer's
  existing `before` and `offset` parameters stay where they are, for `IndexerClient`.
- **One WebSocket, for messages only**: the World, the player's guild and private conversations, the typing and read marks if
  they come. Everything else, presence included, is polled or fetched, as today.
- **Authentication**: the session token of `social.md` (5.3) as a bearer header, and as the socket's first frame.
- **The same allowed origin and TLS** as the indexer's (`indexer-hosting.md`, section 3); the social service adds its rate limits
  per player and per address.

### 8.1 Presence

`ONLINE_WINDOW_S = 300` in game-core reads a `lastSeen` nobody writes. The service writes it:

- on an **authenticated request or socket frame**, at most **once a minute per player** (a write skipped when the stored value is
  under 60 seconds old), so presence costs one small write a minute per active player;
- "online" is `now - lastSeen < ONLINE_WINDOW_S`, served with the profile and the friends' list; the window is in `/v1/config`;
- **a player can hide it** (open point 3): a setting stored in the service; a hidden player is served as never online, to
  everyone, and their `lastSeen` is not served.

### 8.2 Who serves what

Each feature of `social.md`'s table (section 2), with its crate and process:

| Feature (`social.md`, section 2) | Crate | Process | Note |
|---|---|---|---|
| The guild, its members, ranks, join type, requirements, leader (on chain) | `chain`, `indexer` | indexer | The `Guild` source (I8, #1230); the writes are the client's transactions |
| Join requests and invitations (signed, held while they wait) | `protocol` (typed data), `social` | social | S5 (#1235); the signature checked by the service and redeemed by `Guild` |
| The guild's name and emblem (on chain) | `indexer` | indexer | From the creation's and settings' events |
| The guild's tag | `protocol` | the clients | A pure function of the id |
| The guild's description and announcements | `social` | social | S5; the author's rank read from the indexer |
| Follows | `social` | social | S2 (#1232) |
| Blocks, mutes, reports | `social` | social | S2, S6 (#1236) |
| Messages: the World | `protocol` (signature), `social` | social | S3 (#1233), the socket |
| Messages: the guild, private (end-to-end encrypted) | `protocol` (sealing, in the clients), `social` (envelopes) | social | S4 (#1234), with the directory and the epochs |
| The guild's log | `indexer` (the events), `social` (the announcements' lines) | both | The client merges the two lists, as the mock does |
| Search, suggestions, ranking of guilds | `indexer` | indexer | I8 |
| Search of players, suggestions of players to follow | `indexer` (names, levels), `social` (who follows whom) | both | S2: the service asks the indexer for the names and adds its own |
| Presence | `social` | social | S2, section 8.1 |
| Login and sessions | `protocol` (SNIP-12), `chain` (`call`), `social` | social | S1 (#1231) |
| `GET /v1/config` | `social` | social | S1 |
| The key history (`OwnerAdded`, `OwnerRemoved`) | `chain`, `indexer` | indexer | I8; read by the service and by the clients' directory checks |
| The word filter: World / encrypted | `social` / `protocol` in the readers' clients | social / clients | `messaging-encryption.md`, section 7 |

Each route of today's indexer (`packages/indexer/src/server.ts`, main at `bc65c550b`) is served by the `indexer` crate in the
indexer process, answer for answer (I4, #1226), from the tables of I3 (#1225):

| Route | Data from |
|---|---|
| `GET /v1/head` | the follow loop's state |
| `GET /v1/names/{name}` | the player names (`PLAYER-RENAME`) |
| `GET /v1/tournaments`, `/v1/tournaments/{day}`, `/v1/tournaments/{day}/leaderboard` | the Challenge's games and scores by day |
| `GET /v1/packs`, `GET /v1/skins`, `GET /v1/definitions` | Cobbles' packs, skins' prices, the quests' and achievements' definitions |
| `GET /v1/players/{id}` | the player (level, XP, name, totals) |
| `GET /v1/players/{id}/quests`, `/achievements`, `/cobbles`, `/skins`, `/packs` | the progression and the Cobbles ledger |
| `GET /v1/players/{id}/games`, `/tournaments/{day}` | the player's games |
| `GET /v1/players/{id}/attacks`, `/defences`, `/attacks/{n}` | the PvP attacks |
| `GET /v1/players/{id}/referrals`, `/claims`, `/vault/claims` | the economy: referrals, claims, the Vault's USDC claims |
| `GET /v1/games/{contract}/{id}` | one game |

I6 (#1228) adds `GET /v1/players/{id}/estate` (`Account.estate`: the Town Hall, the slots bought, the founding, the
inventory), from tables only the Rust indexer has (`services/crates/indexer/src/estate.sql`), and
`GET /v1/players/{id}/chests` (`Account.chests`: the pending queue, the open chest, the PvP chests of the day, and the
count dropped), and `GET /v1/players/{id}/shop?day` (the day's purchases and their bitmap), from `chests.sql`.
`GET /v1/players/{id}/village` (`Village.layout` of each slot saved, and the active slot) comes from `village.sql`, of
`Village`'s `LayoutSaved` and `LayoutActivated` (`Village`, optional in the deployment file, a source only the Rust
indexer reads, filtered to those two: its engine's game events are not a game's). Part 3c compares it on a devnet against
`Village.layout` and `Village.active_layout` (`packages/indexer/test/devnet/village.test.ts`).
`GET /v1/players/{id}/attack` (`Arena.attack` at the served block: the last attack, open, ended or skipped; its game null
while open, no event carrying it before the end) and `GET /v1/players/{id}/attacks/{n}/moves` (the replay: `Arena`'s
`AttackPlayed`, read by the Rust indexer only) come from `attacks.sql`. The v1 routes `/attacks`, `/defences` and
`/attacks/{n}` keep the TypeScript indexer's bytes. Part 4c compares both on a devnet against `Arena.attack`, `Arena.queue`
and the moves sent (a skip, an attack played to its end, a surrender: `packages/indexer/test/devnet/attack.test.ts`).
The players' ranking by crowns (part 5) is `ranking.sql`'s table, kept as the Matchmaker's events are applied (one row
per player village, no NPC), read as of the served block: each player at the crowns `Matchmaker.league` gives at its time
(a season ended since a village's last roll resets it), ties by the chain order of the event that brought each to its
count, then by address. `GET /v1/ranking/players?limit&offset`, `GET /v1/ranking/players/{id}` and
`GET /v1/ranking/among?players=` (at most 501 players ranked among themselves: the friends' ranking) read it.
A player's records (part 5b, `GET /v1/players/{id}/records`) are the profile's Stats and Hall of Fame. The Stats come
from `records.sql`'s `scores`, one row per structure a Challenge game closes (`Scored`, read from Challenge by the Rust
indexer only; Arena's are an attack's replay, skipped), for the game's player, in the season of its block: by season and
in all, the points, the best closing and the structures closed, per structure type. The Hall of Fame comes from
`crowns`: each season's crowns at its last second (a `time` column places each count in its season) and their league.
Part 5c compares the four routes on a devnet (starknet-devnet 0.10, `packages/indexer/test/devnet/ranking.test.ts`)
against `Matchmaker.league` and the receipts' `Scored` and crowns events. Setup:
- five players and an NPC village get crowns, with ties set in one transaction and in separate ones;
- the node's time crosses four seasons, one with no transaction, so a count that no call rolls is reset;
- whole Challenge games are played in seasons 0, 1 and 2;
- a block is replaced, and a second indexer is rebuilt from block 0.

The contract's views are read at the tip as the steps go: the node runs a call at a past block with its current time.
It also gives a replacement block the replaced block's hash, so the test waits for the indexer to go back to the parent
first. On 2026-12-07 every answer was equal, the rewind took 1.7 ms, and the rebuild answered every route in 2.7 s.

I7 (#1229, part 1a) reads `Trial`'s `TrialStarted`, `TrialOver` and `PuzzlePrizeClaimed` (`Trial`, optional in the
deployment file, a source only the Rust indexer reads, filtered to those three: its engine's game events are not a
Challenge's) into `trial.sql`: per game one row at its start and one at its end, per prize claimed one row. A game's end is
its start's player's in its context, once, and a period's prize is claimed once; anything else is a halt. `GET
/v1/trial/games/{id}` gives a game's context, deck seed, start and end (`recorded` false: it ended past its context's end
and ranks nowhere); `GET /v1/players/{id}/trial/prizes` the prizes the player claimed.

Part 1b adds `PuzzleRecorded` to the source's filter, into `puzzle.sql` (one row per Puzzle game that ranks: the contract
allows any number of tries a day). A day's ranking is each player's last `best` record, by score, then the earlier time,
then the completion order (`comparePuzzle`). Each record is checked as it is applied: its order above every order before
it, its `best` and `leader` those the ranking gives. A Puzzle game's end is `recorded` exactly when it has a record of its
score, and a claim is by the ranking's first of an ended day. A disagreement is a halt, so the ranking's winners are those
the contract's claims accept. A day ended by the time of the final block (`Store::prune`) keeps its final ranking only:
each player's best record and its game, its context's first game (the deck seed), the games still open or ended above
the final block (a rewind may reopen them); the other records and ended games go (`/v1/trial/games/{id}` is then 404 for
those games). `GET /v1/puzzle/standing?day&viewer&limit&offset` serves a day's ranking (the served block's day when
`day` is absent), its deck seed and the viewer's place; `GET /v1/puzzle/games/{id}` a game's best and place before and
after it (404 once its day is pruned); `GET /v1/players/{id}/puzzle/prizes` the days the player won, each with its first
ten and whether it was claimed. Schema `r13`.

Part 1c compares the five routes on a devnet (starknet-devnet 0.10, `packages/indexer/test/devnet/puzzle.test.ts`) against
`Trial.game`, `deck_seed`, `best` and `leader` and the receipts' `PuzzleRecorded` and `PuzzlePrizeClaimed`: three players
play one day's Puzzle (five games, one a second try, one ended after the day, late and not recorded), a loser's claim is
refused, the winner's claim block is replaced and the claim sent again, and a second indexer keeping one block of history
rebuilds the ended day: the same standing and prizes, its other games 404. On 2026-12-07 every answer was equal; the
rebuild caught up in about 4 s. The devnet executes a transaction with a time a few seconds before its block's (3 s at
most there): the routes give the blocks' times, and the indexer's check of a claim against the day's end reads the
block's time, never earlier than the one the contract read. A Trial game's `end_time` in `Trial.game` stays 0.

Part 2 reads the weekly Tournament (`Tournament`, #1194, optional in the deployment file, a source only the Rust indexer
reads, filtered to `TournamentRegistered`, `TournamentDrawn`, `TournamentEntered`, `TournamentRecorded` and
`TournamentClaimed`) into `tournament.sql`. The contract stores no bracket; the indexer draws it at `TournamentDrawn` with
the contract's rules (`tournament.rs`: the groups' carry, the shuffle from `Poseidon(word, block)`, the seats), checked
against the parity fixture `contracts/fixtures/tournament.json`, whose three weeks replay through the fake node. An entry's
seat must be the draw's, its round a match and its previous match won (the contract's `beats`: the higher score, then the
earlier time, then the lower side; an unrecorded game counts 0 after every finished one); a claim's round reached, title and
Cobbles must be those the games give. A disagreement is a halt, so the brackets are those the contract plays and the
winners those its claims accept. Rows: per player and week one registration, one seat (at the draw), at most six games (one
per round entered, the result on the same row) and one claim; per week one draw. A past week keeps every row: its bracket
is its final result, bounded by those rows. `GET /v1/tournament/weeks/{week}?viewer` serves the groups' registrations,
whether the week is drawn and the viewer's run (seat, rounds up to the first not led, claim); `GET
/v1/tournament/weeks/{week}/brackets/{into}/{bracket}` a bracket's players by seat and its games. The round's day is the
calendar's (`clock_at`): a run's steps are the games as they stand. Schema `r16`.
Part 2c compares the two routes on a devnet (starknet-devnet 0.10, `packages/indexer/test/devnet/tournament.test.ts`)
against `Tournament.count`, `word`, `entrant`, `place_of`, `group_draw` and `duel`, `Trial.game` and the receipts'
`TournamentClaimed`, the byes and the leads read through game-core's rules and the seats checked against game-core's draw.
Twenty players register (two in Wood, who meet in the final only; sixteen in group 2 and two in group 5, carried down
into a bracket of 18), the week is drawn on Tuesday and each round played on its day: games surrendered at once or after
tiles, three no-shows (one a match nobody played), a game left unfinished and surrendered the day after (not recorded).
Each run is claimed when it is over, the champions' on the next Monday; a champion's claim block is replaced and the
claim sent again; eight refusals (a second registration, a draw on Monday, a registration on Tuesday, a start on a bye
and after a loss, a claim before the run's end, without a game, twice). Then a second indexer keeping one block of
history rebuilds the week. On 2026-12-08 every answer was equal, and the rebuild answered the same in 2.3 s.

Part 3 reads the weekly Joust (#1196), which lives in `Guild`: its source's filter adds `JoustRegistered`, `JoustPaired`,
`JoustEntered`, `JoustRecorded`, `JoustSettled` and `JoustClaimed` (not `JoustTrialSet`), into `joust.sql`. The decoder
reads the `i32` ratings (a negative one is the prime less it). The contract stores no opponent; the indexer pairs the week
at `JoustPaired` with the contract's rules (`joust.rs`: the bands from the highest, each guild at the Tournament's shuffle
of its index from `Poseidon(word, band)`, the odd pool's last carried down to meet the next band's first, the last
carried a bye) and keeps each guild's score as its games end (its ten best members' bests, the 11th best, the members who
finished a game; the earlier of two equal bests ranks first, as the contract's top ten). Every event is checked: a
registration's rating (1,000, then its last settlement's after) and band and index, an entry's guild and game number (the
player's next, none open, the week paired, the guild registered), a result's best and the guild's total, a settlement's
opponent, total, outcome (`rules::outcome`) and ratings (`rules::rating_change`, the contract's 32 thresholds), a claim's
Cobbles (50 a win or a bye, else 15) for a player who finished a game. A disagreement is a halt, so the standings are those
the contract settles and the winners those whose claims it pays. The rules are checked against the parity fixture
`contracts/fixtures/joust.json` (its bands, rating table, outcomes, scores and seven pairings), whose two whole weeks
replay through the fake node. Rows: per guild and week one registration, one pair (at the pairing) and one settlement;
per player and week at most three games (the result on the same row) and one claim; per week one pairing. A guild's week
whose settlement is at or below the history's floor (no rewind reaches it) is compacted to its final standing
(`joust::prune`, from `Store::prune`): each player's best game (the first that reached it, with their games counted) and
their last game when it was never recorded; its registration, pair, settlement and claims stay. Kept depth: every past
week, at most those rows; every route answers as before but a deleted game's (404). The guild's log
(`/v1/guilds/{id}/log`) reads the guilds' own events only: a Joust event's first key is a week. `GET /v1/joust/weeks/{week}/guilds/{guild}?viewer`
serves whether the week is paired and its guilds registered, the guild's side and its opponent's (rating at registration,
score, games, top ten, settlement) and the viewer's games (best, place, open game, claim); `GET
/v1/joust/ranking?limit&offset&guild` the guilds that settled a joust by rating (then the lower id), each with its last
settlement's move when it settled in the last week settled, the weeks settled and a guild's place and peak; `GET
/v1/joust/games/{id}` a game's score, the player's best and the guild's total before and after it. The calendar's times
(the joust's opening and end, the day's deck) are the contract's and `Trial`'s, not in these answers. Schema `r17`.
Part 3c compares the three routes on a devnet (starknet-devnet 0.10, `packages/indexer/test/devnet/joust.test.ts`) against
`Guild.joust_week`, `band_count`, `team`, `top`, `jouster`, `rating` and `opponent_of` and the receipts' `JoustRegistered`,
`JoustEntered`, `JoustRecorded`, `JoustSettled` and `JoustClaimed`. Two weeks: five guilds (12, 3, 3, 2 and 2 members, one
registered by an Officer) paired in one band (a bye), their members playing Friday to Sunday (one player's three games, a game
left open a day, one left open past the week's end and surrendered late), every joust settled and claimed on the next Monday;
then four of them again at their new ratings (two bands, one guild carried down). Fifteen refusals (a Recruit's registration, a
second one, a pairing before the opening, a registration after it, a game on another day, from no guild, joined after the draw,
with a game open, a fourth, a settlement early and twice, a claim early, without a game and twice, a registration before the
last settlement). A claim's block is replaced and the claim sent again; then a second indexer keeping one block of history
rebuilds both weeks, compacted. On 2026-12-08 the 114 answers were equal, and the rebuild answered the same (10 games compacted
away, 404) in 9.3 s.

Part 4 reads the Expedition (#1197), whose boards live in `Voyage` (optional in the deployment file, a source only the Rust
indexer reads): its filter is `BagDrawn`, `ExpeditionDrawn`, `ExpeditionPlayed` and `ExpeditionClaimed` (not its calendar's,
VRF's or engine's events), into `expedition.sql`. The decoder refuses a bag of another kind than the Expedition's (3) or not of
42 cards of plans 1 to 19, a day outside the week, a hand outside the bag, a card, plan, orientation or objectives out of range,
a tier and Cobbles that are not `rules::tier_of`'s pair. Every event is checked (`expedition.rs`): a draw's game (the board's),
its day (after the last drawn), its rations (`rules::due`: 6 a day since the last drawn, at most the bag's cards left, the
hand's room taken, the rest lost) and its hand (the cards held kept, the new ones never held before); a move's card (held), plan
(the bag's at that card), cell (on the 11 by 12 map), total and objectives (a discard takes 50 at most and completes nothing; a
build keeps the objectives done and adds at least the bonuses of those it completes: the engine's points are not recomputed); a
claim's tier, of the board's last total, once. A disagreement is a halt, so a board's total is the one the contract stores and
the tiers those its claims pay. The rules are checked against the parity fixture `contracts/fixtures/expedition.json` (its
tiers), whose four weeks (one of each season) replay through the fake node with their claims. Rows: per week one bag; per
player and week one board (the first draw), at most seven draws, at most 42 moves and one claim. A week whose next week's bag is
drawn at or below the history's floor is over (the contract takes no draw or move for it) and is compacted
(`expedition::prune`, from `Store::prune`) to each board's last move, its final total and objectives (its moves counted); its
bag, boards and claims stay. Kept depth: every past week, at most three rows per player. `GET
/v1/expedition/weeks/{week}?viewer` serves the week's season, its bag's plan codes, its explorers, how many completed each
objective and reached each tier or a higher one (the client's shares), the tiers claimed and the viewer's board (moves, total,
objectives, tier, claim); `GET /v1/expedition/weeks/{week}/players/{player}` a board's draws and moves (a compacted week's last
move only) and its claim; `GET /v1/expedition/weeks/{week}/standing?limit&offset&viewer` the boards by total (then the earlier
last move, then the lower player id) and the viewer's place. No prize depends on a place: the tiers are absolute. The
calendar's times (the week's opening and end, today) are the contract's, not in these answers. Schema `r18`.
Part 4c compares the three routes on a devnet (starknet-devnet 0.10, `packages/indexer/test/devnet/expedition.test.ts`)
against `Voyage.board` and `bag` and the receipts' `BagDrawn`, `ExpeditionDrawn`, `ExpeditionPlayed` and `ExpeditionClaimed`.
The explorers play with a greedy bot on game-core's `Expedition`, fed the chain's draws, and every total is game-core's too.
Week 1 has four explorers: one lays every card and discards on Sunday; one stops at 4,000 points; one keeps its hand from
Monday to Thursday (Thursday's draw loses cards) and stops at 6,000; one discards a card and stops. On the next Monday the
tiers are claimed, one claim first refused at level 2. In week 2, two explorers play again (its bag drawn ends week 1), and
one tier is claimed the Monday after. There are thirteen refusals: a move with no board, an open of another week, a second
open of a day, a card not held, a cell off the map, a cell off the trail, a move before the day's draw, and five claims
(before the week's end, without a tier, at level 2, twice, without a board), plus an open of a week over. A claim's block
is replaced and the claim sent again. Then a second indexer keeping one block of history rebuilds both weeks: week 1 is
compacted to each board's last move, and week 2 is kept whole. On 2026-12-08 the 36 answers were equal, and the rebuild
answered the same in 2.8 s (112 draws and moves of week 1 compacted away).

Part 5 reads the Masterpiece (#1198), its own class `Masterpiece` (optional in the deployment file, a source only the Rust
indexer reads): its filter is `DayBagDrawn`, `MasterpieceOpened`, `MasterpiecePlayed` and `MasterpieceClaimed` (not its
calendar's, VRF's or engine's events, nor `BagDrawn`, which this class never emits), into `masterpiece.sql`. The decoder refuses
a day's cards of another kind than the Masterpiece's (4), of a day outside the week, or not twelve cards of plans 1 to 19 in plan
code order; a day or a card in hand outside the week; a move's orientation, plan or card in hand out of range, a score above its
points, a size of 0 with points, a bucket that is not `bucket_of` of its score (plus 1, 0 under the floor of 8); a claim whose
tier and Cobbles are not `rules::tier_of` of its place and counted boards. Every event is checked (`masterpiece.rs`): a day's
cards drawn once; an open's game (the board's), its day (after the last opened, every day up to it drawn) and its card in hand
(the card held kept; with none held, a card of the first day opened with a card left, never taken before, or 0 when none is
left: the pick within the day is the board's seed's, which no event gives); a move's card (the one in hand) and plan (the day's
card), its masterpiece (a discard keeps it, a build keeps it or betters it: more points, or as many and larger), its score
(the points less 50 a discard) and the next card in hand (as an open's); a claim's place (1 plus the boards whose last bucket
is above its own) and counted boards (those with a bucket), once, of a counted board; no open or move of a week claimed. The
engine's points are not recomputed. A disagreement is a halt. The rules are checked against the parity fixture
`contracts/fixtures/masterpiece.json`: its buckets and tiers, its four weeks (one of each kind) replayed through the fake node
with their claims, and its eight histograms (up to 1,001 boards) replayed as boards whose claim gives the fixture's place. **The
tie rule at the claim is the histogram's**: the boards of one bucket share the bucket's best place (owner, 2026-12-07); the
ranking lists them by score, then the earlier last move, then the lower player id. Rows: per week at most seven days' cards;
per player and week one board (the first open), at most seven opens, at most 84 moves and one claim. A week with a later
week's cards drawn at or below the history's floor is over and is compacted (`masterpiece::prune`) to each board's last open
and last move (its days opened, its card in hand, its final masterpiece, score and bucket), the board marked `compacted`; its
days' cards, boards and claims stay. Kept depth: every past week, seven rows a week and at most four rows per player. `GET
/v1/masterpiece/weeks/{week}?viewer` (`MasterpieceWeekAnswer`) serves the week's season and kind, the boards opened, the
counted ones, the tiers' bars (each tier's last place, the share of the counted boards rounded up, and the bound of the bucket
of the board at that place: the lowest score the claim places within the tier), the week's best, the claims and the viewer's
board (game, days opened, card in hand, moves, discards, masterpiece, score, bucket, place and tier now, claim); `GET
/v1/masterpiece/weeks/{week}/ranking?limit&offset&viewer` (`MasterpieceRankingAnswer`) the counted boards, each at the
claim's place, and the viewer's; `GET /v1/masterpiece/weeks/{week}/players/{player}` (`MasterpieceBoardAnswer`) the week's
days' cards, the board's opens and moves (the replay: the starter and each move's plan, orientation and cell; a compacted
week's last ones only) and its claim. Not served, the chain gives none: the board's random (the VRF word of each open: the
order within a day), the prospect (the engine's open structures), the calendar's times. Schema `r19`.

Part 6 reads the Colossus (#1199), `Colossus` (optional in the deployment file, a source only the Rust indexer reads): its
filter is `ColossusOpened`, `BoardRaised`, `TilePlaced`, `TierReached`, `ColossusCompleted` and `ColossusClaimed` (not its
calendar's or VRF's), into `colossus.sql`. The decoder refuses rings outside 1 to 20, a board past the largest site's 1,760
districts or a start's stones past its cells, a tile's card outside the week's 21, its plan outside 1 to 19, its orientation
outside 1 to 4, its cell off its board, as many sealed holes as the board's or a sealed cell off it, a tier past the fourth, a
claim of no Cobbles or whose Cobbles are not its tiers' (10, 15, 20, 30) and its place's (150, 100, 75, then 50 to the 10th).
Every event is checked (`colossus.rs`): an open once a week, its rings `rules::rings_for` of the builders of the last site
opened; a board raised once, of the site's, before any tile; a tile once every board is raised, the site not complete, the
heart once the gauge reaches 50 %, its card never used by its builder and its plan the card of their hand (`rules::hand_plan`:
`Poseidon(seed, day, player)` and the base deck, checked against the fixture's cells), its hole neither laid nor sealed, its
sealed holes distinct and free, the board's holes and cells enough, the gauge after it the one before plus its stones and its
seals; after each tile or raise, the tiers recorded exactly those the gauge reaches (their time the block's) and the completion
recorded exactly when the gauge fills the cells, by the tile's builder; a claim's tiers exactly those reached and not claimed,
of a builder with a tile, and its place (when not 0) theirs in the top ten, once; no tile of a week whose top ten is claimed.
The stones a tile sets and the seals (the grid's fair-play rules) and the starts' tiles are not recomputed. A disagreement is
a halt. The rules are checked against the parity fixture `contracts/fixtures/colossus.json`: its week (558 tiles by 30
builders, every seal, the gauge after each) replayed through the fake node at its times with the tiers it reaches and each
builder's claim, the end's boards, top ten and claims compared. **The tie rule of the top ten** (at the claim as in every
list): more stones, then the earlier total (the block's time of the builder's last tile that set stones, or of their first
tile with none), then the lower address as a number. Rows: per week one site, one row a board raised (13 for one ring, 1,761
for twenty), at most four tiers and one completion, one row a tile laid and a hole sealed (the site's holes at most); per
builder and week at most 21 tiles and five claims. A week whose next site is opened at or below the history's floor is over and
is compacted (`colossus::prune`) to one row a builder (their tiles, stones, time, cards used) and each board's counters; its
tiles and seals are deleted, its site, boards, tiers, completion and claims stay. Kept depth: every past week, its boards and at
most six rows per builder. `GET /v1/colossus/weeks/{week}?viewer` (`ColossusWeekAnswer`, 404 before the site's open) serves
the season, rings, seed (the client draws the hands and the starts from it), cells, boards raised, gauge, builders, the heart,
the tiers (share, stones, Cobbles, time reached), the completion (capstone, time), each board raised (start's stones, stones,
holes left, tiles), the top ten and the viewer's week (place, tiles, stones, time, cards used, tiers claimed, the Cobbles of
the tiers reached and not claimed, of their place not claimed, their claims); `GET
/v1/colossus/weeks/{week}/builders?limit&offset&viewer` (`ColossusBuildersAnswer`) every builder by stones and the viewer's
place; `GET /v1/colossus/weeks/{week}/boards/{board}` (`ColossusBoardAnswer`, 404 for a board not raised) a board's counters,
its tiles laid (builder, card, plan, orientation, cell, stones, block and time) and its sealed holes (a compacted week's: none).
Not served, the chain gives none: the starts' tiles (drawn from the seed), the stones a placement would set and the hard holes
(the grid's), whether the week is over (the calendar's). Schema `r20`.

I8 (#1230, parts 1a and 1a') reads `Guild`'s events (`Guild`, optional in the deployment file, a source only the Rust indexer reads):
each is decoded against the contract's ranges (a name, an emblem, a join type, a rank, a cause outside them is refused) and
applied to the tables of `services/crates/indexer/src/guilds.sql` after the contract's checks (one that fails is a halt).
Part 1a'' adds the `Matchmaker` (optional too, Rust only), of which only the Crowns events, the calls that roll a village
into a season (`OpponentDrawn`, `SeasonClosed`) and the season clock (`SeasonClockSet`) are fetched: each village's count,
hold and last roll go to `crowns.sql`. An open join or an accepted request halts when the contract's view at the join,
`league(player).crowns` (the count reset to 5,000 if a season ended since its last roll, `seasons.rs` with the contract's
own table of seasons), is under the guild's minimum. With no Matchmaker in the file the crowns are not checked.
Part 1b serves them (`guild_routes.rs`, their wire types in `packages/chain/src/wire.ts`): `GET /v1/guilds/{id}` (the guild
live at the served block, its settings in force, its members by rank; 404 otherwise), `GET /v1/guilds/{id}/log` (its latest
100 events, oldest first, read from the `events` table: no table of its own; `?kinds=membership` keeps only its
creation, joinings, leaves and kicks, so its last membership change is always served) and `GET /v1/players/{id}/guild` (the
membership and rank at the served head, which the social service authorises a write against). Part 1b-c
compares them on a devnet against `Guild.guild` and `Guild.membership` (`packages/indexer/test/devnet/guild.test.ts`).
Part 2 serves the search (`guild_lists.rs`, by game-core's rules in `social/guild.ts`, at most 30 guilds): `GET /v1/guilds`
with `q` by a word's start whatever the case, or by tag (an empty `q` lists the guilds by the ranking's order), then the
filters `join_type`, `meets` (a player whose level and crowns meet the requirements), `min_members`, `max_members`. A query by
name reads its candidates from an index kept at write time, `guild_words` (one row per word start of the name, from there
to its end, lowercased; a prefix range on its key, rewound by block), then only those guilds through the tables' indexes,
100 first then twice as many each time, in the index's order, until 30 pass the filters; a tag reads its one guild. A
guild's score is the sum of its members' `league(member).crowns` at the served time. On 100,000 generated guilds of one
member each (a debug build on a database file, 2026-12-06), `q=Guild` answers in 231 ms, `q=Guild99999` in 0.4 ms,
`q=Guild&min_members=2` (every candidate read, none kept) in 2.0 s and an empty query, which scores every guild, in 1.0 s.
Part 2b serves the other lists, at most 30 guilds each, which read every live guild as the ranking's order needs:
`GET /v1/guilds/suggestions?player=` (the guilds the player may apply to, the most active first), `GET /v1/guilds/ranking`
and `GET /v1/guilds/{id}/place` (past the 30 too). A guild's activity is its Guild events of the last 7 days, counted on
`guild_activity` (one row per Guild event with its block's time, kept at write and rewound by block, read by time: the
block headers are pruned below the final block, so `events` alone cannot date them). Part 2c compares the four routes on a
devnet against the contracts' state (`Guild`, `Matchmaker.league`, `Account.player_level`, each Guild event's block time)
put through game-core's rules: four guilds of every join type, a join, a leave, a disband, crowns changed and a week passed
(`packages/indexer/test/devnet/guild-lists.test.ts`).
Part 3 reads the accounts' key history (`messaging-encryption.md` 3.3) when the deployment file says `"key_history": true`
(a network whose accounts are the game's; off by default, so a public network's other accounts are never read): one more
`starknet_getEvents` filter, with no address, on the keys `OwnerAdded` and `OwnerRemoved` (OpenZeppelin's account
component), the source `accounts` of `paved-chain`, each event with its emitter. One that is not of OpenZeppelin's shape
(any contract may emit those names) is skipped, not a halt; the rest go to `keys.sql`, one row per event, unchecked (an
account's events are its own code's). `GET /v1/accounts/{address}/keys` (`keys.rs`) gives the account's keys at the served
block in the order added, each with the block it was added and removed at, and `current`; no event, no key (not a 404:
the account may not be deployed yet). With the key history the indexer reads from the chain's first block, not `deployed_block`: an account
deployed before the game keeps its first key (the game's contracts have no event before their deployment). Part 3c compares the route on a devnet
(starknet-devnet 0.10) against the receipts' `OwnerAdded` and `OwnerRemoved` and each account's `get_public_key`: two accounts
of the node's own class (OpenZeppelin's), one deployed before the game, rotate their keys, one back to its first key, that
block is replaced, and a second indexer rebuilt from block 0 answers the same (`packages/indexer/test/devnet/keys.test.ts`). The
node accepts the filter with no address: on 2026-12-06 it read 237 blocks' 8 key events in one page in 2 ms, and the rebuild
caught up in 1.6 s. The node's predeployed accounts are written into its genesis with no event, so they have no key.

The routes the app does not call are ported as they are by default (#1216, open point 7, settled in I4). The new routes of I6 to
I8 (v2 village, ranking, records, weekly events, Puzzle, guilds, key history) are the indexer's too.

## 9. The measures the plan owes

Each with its command, machine and date when taken, against today's figure where one exists:

| Measure | Today (TypeScript, Sepolia) | Taken in |
|---|---|---|
| The workspace's build and test peak memory, before any cap goes in `AGENTS.md` (`/usr/bin/time -v cargo build`, `cargo test`) | none | #1218 (F2) |
| The cost of a signature check and of a SNIP-12 hash in `protocol`, native and WASM | none; taken: see below | #1219 (F3) |
| The cost of sealing and opening an envelope and a guild's epoch, native and WASM (against `messaging-encryption.md` 6.6's 110 to 204 ms in `@noble`) | 110 to 204 ms per epoch | #1220 (F4), #1221 (F5) |
| **The WASM chunk's size**, gzip, against the chat chunk's budget (`bun run budget`) | the `@noble` code in the chat chunk | #1221 (F5) |
| The Swift binding's size per target | none | #1222 (F6) |
| **The indexer's catch-up speed**: blocks a minute by range and above the L1 block, RPC calls per 1,000 blocks | 29,460 blocks/min by range, 81 blocks/min one at a time above the L1 block (`indexer-hosting.md`, 2026-10-14) | #1225 (I3) |
| **The indexer's memory**: peak RSS of a catch-up and of a long run | about 131 MB (`indexer-hosting.md`) | #1225 (I3), again in #1227 (I5)'s shadow run |
| The answers' latency and rate, against `indexer-hosting.md`'s load figures | `indexer-hosting.md`, section 4 | #1226 (I4) |
| **The social service's memory**, idle and with sockets | none | #1231 (S1), #1233 (S3) |
| **The sockets held** by one process at a given memory and CPU | none (`social.md` estimates a few thousand) | #1233 (S3), the load measure of #1238 (Z1) |
| Both processes on the production host under load | none | #1238 (Z1) |

**Taken in #1219** (2026-12-03, the VPS, 8 cores, load average 14 to 16 from other work, so upper bounds): a release build of
a small harness over `protocol`, three runs each; a hash is one `WorldMessage`'s message hash, its text's `string_hash`
included, a check one `verify` of a fixture's signature. Native: 136 to 256 µs a hash, 0.62 to 0.73 ms a check. WASM
(`wasm32-unknown-unknown`, release, in Node v24.21.0): 0.42 to 0.54 ms a hash, 3.0 to 3.3 ms a check. The harness is not
committed; F5 (#1221) measures the WASM in the browser.

## 10. The notes this one amends

Each amended paragraph carries "Amended 2026-12-03 (#1217)":

- `social.md`, sections 1, 5.2, 5.3 and 7: the service is Rust, the rules are its own (game-core keeps the mock and the
  fixtures), and it reads the chain through the indexer.
- `messaging-encryption.md`, sections 2.4 and 7: the `protocol` crate replaces `e2e.ts` in the clients and in the service.
- `indexer.md`: its opening says what is built and names the Rust rewrite; the sponsors' route and table, gone since D-20, are
  marked removed.
- `docs/client/indexer-hosting.md`: points at Z1 (#1238), which hosts the two Rust processes and replaces the Node unit.

## 11. The guild ranks: 3 or 5

`social.md`'s contract (sections 3.3 and 6.1) has three ranks; game-core and the validated client have five since GUILD-PAGE (the
owner's choice of 2026-11-05):

| `social.md` (`members.rank`) | Rights |
|---|---|
| 0 none | |
| 1 Member | joins, leaves, accepts an invitation |
| 2 Officer | accepts requests, invites, kicks a Member (20 minutes between kicks), posts announcements |
| 3 Leader | all, the settings, promote and demote, `make_leader`, `disband` |

| game-core (`GUILD_RANK`) | Rights (`GUILD_RIGHTS`) |
|---|---|
| 0 Recruit | joins, leaves |
| 1 Member | invites |
| 2 Veteran | answers the requests, posts announcements |
| 3 Officer | kicks and promotes up to Veteran (strictly below their own rank) |
| 4 Leader | all, the settings and the Officers' ranks |

Not the same numbering either: game-core's 0 is a rank (Recruit), `social.md`'s 0 is "no guild". **For the owner to settle before
`Guild` (#1195) is built** (open point 5). Default: five, since the client is validated on them; `social.md`'s contract section is
then corrected in #1195 (a `u8` rank has the room; "no guild" moves to the member felt's `guild = 0` alone).

## 12. Open points (defaults until the owner answers on #1217)

1. **The databases.** Default: SQLite in WAL mode for both, one file each, one replica each. Alternative: PostgreSQL for the
   social service, if more than one replica is wanted.
2. **The folder's name.** Default `services/`. Alternative: `crates/`.
3. **Presence can be hidden** by a player's setting. Default: yes, stored in the service.
4. **Push notifications** (a native client needs them for private messages). Default: out of this plan, designed with the Swift
   client.
5. **Guild ranks**: three (`social.md`) or five (game-core, the client). Default: five; `social.md`'s contract section corrected
   in #1195. Built with five (#1195, `social.md` section 11).

Out of this note: the key service of the accounts (`accounts.md`, as designed), and the engine's rules for a Swift client (#1216,
open point 4).
