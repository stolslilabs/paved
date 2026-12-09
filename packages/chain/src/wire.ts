// Generated from services/crates/protocol/src/wire (#1219) by its tests/wire.rs: do not edit. After a change of a
// wire type: PAVED_WIRE_WRITE=1 cargo test -p paved-protocol --test wire (in services/).

/**
 * The block every answer is read at.
 */
export type ApiHead = { number: number, hash: string, timestamp: number, };

export type IndexerState = "loading" | "ok" | "rewinding" | "halted";

/**
 * The non-`ok` states, the `status` of a 503.
 */
export type Unavailable = "loading" | "rewinding" | "halted";

export type OkStatus = "ok";

export type ErrorStatus = "error";

export type GameContract = "challenge";

/**
 * Every 200 answer carries these, then the rows of its route; `behind`: blocks between the served block and the tip.
 */
export type Envelope = { version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A 4xx or 500 answer.
 */
export type ErrorAnswer = { version: 1, status: ErrorStatus, error: string, state: IndexerState, head: ApiHead | null, };

/**
 * A 503 answer: the indexer is not `ok`.
 */
export type UnavailableAnswer = { version: 1, status: Unavailable, reason?: string, head: ApiHead | null, };

/**
 * `arena`, `vault`, `avatar`, `guild`, `matchmaker`, `village`, `trial`, `tournament`, `voyage`, `masterpiece` and
 * `colossus` are absent for a deployment without them.
 */
export type HeadContracts = { challenge: string, account: string, missions: string, economy: string, collection: string | null, arena?: string, vault?: string, avatar?: string, guild?: string, matchmaker?: string, village?: string, trial?: string, tournament?: string, voyage?: string, masterpiece?: string, colossus?: string, };

export type HeadChecks = { definitions_excluded: number, };

/**
 * `GET /v1/head`.
 */
export type HeadAnswer = { state: OkStatus, chain_id: string, from_block: number, contracts: HeadContracts, checks: HeadChecks, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type TournamentSummary = { id: number, start_time: number, end_time: number, games_spawned: number, players: number, best_score: number, };

/**
 * `GET /v1/tournaments`: `next` is the next page's `before`.
 */
export type TournamentsAnswer = { tournaments: Array<TournamentSummary>, next: number | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type TournamentDetail = { games_finished: number, id: number, start_time: number, end_time: number, games_spawned: number, players: number, best_score: number, };

/**
 * A UTC day of Economy; `mean` to `closed_at` are null until `DayClosed`.
 */
export type DayEconomy = { games_purchased: number, games_recorded: number, games_settled: number, unsettled: Array<number>, unsettled_count: number, rewards: string, closed: boolean, mean: number | null, weight: number | null, prior: number | null, ema_after: number | null, closed_at: number | null, };

/**
 * `GET /v1/tournaments/{day}`.
 */
export type TournamentAnswer = { tournament: TournamentDetail, economy: DayEconomy, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `name` is the cached Cartridge username, display only.
 */
export type LeaderboardEntry = { rank: number, player_id: string, best_score: number, best_game_id: number, games_played: number, games_finished: number, finished_at: number, free: boolean, name: string | null, };

/**
 * `GET /v1/tournaments/{day}/leaderboard`: `next_offset` is the next page's `offset`.
 */
export type LeaderboardAnswer = { tournament_id: number, start_time: number, end_time: number, total: number, entries: Array<LeaderboardEntry>, next_offset: number | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type PlayerInfo = { player_id: string, name: string | null, created: number, };

export type PlayerStats = { challenge_games: number, challenge_finished: number, best_score: number, paid_games: number, settled_games: number, rewards: string, };

export type UnsettledGame = { game_id: number, day: number, expired: boolean, };

/**
 * `GET /v1/players/{id}`: every field null for a player the indexer does not know.
 */
export type PlayerAnswer = { player: PlayerInfo | null, stats: PlayerStats | null, unsettled: Array<UnsettledGame> | null, unsettled_count: number | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `score`, `counted_day_id` and `end_time` are null while the game runs.
 */
export type GameRow = { contract: GameContract, game_id: number, player_id: string, mode: number, start_time: number, day_id: number, over: boolean, score: number | null, counted_day_id: number | null, end_time: number | null, economy: GameEconomy | null, token_id: number | null, free: boolean, };

/**
 * A bought game's terms; `threshold` and `reward` are null until settled.
 */
export type GameEconomy = { day: number, stake: number, price: string, referrer: string | null, referral: string, burned: string, factor: number, reference: string, purchased_at: number, recorded: boolean, expired: boolean, settled: boolean, threshold: number | null, reward: string | null, };

/**
 * `GET /v1/players/{id}/games`: `next` is `<start_time>:<contract>:<game_id>`.
 */
export type PlayerGamesAnswer = { games: Array<GameRow>, next: string | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/games/{contract}/{id}`.
 */
export type GameAnswer = { game: GameRow, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/players/{id}/tournaments/{day}`.
 */
export type EntryAnswer = { tournament_id: number, entry: LeaderboardEntry | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type TaskTarget = { task_id: number, total: number, };

export type CobblesKind = "daily" | "weekly";

export type QuestDefinition = { quest_id: number, start_time: number, end_time: number, duration: number, interval: number, tasks: Array<TaskTarget>, conditions: Array<number>, defined_at: number, retired: boolean, retired_at: number | null, cobbles: number, cobbles_kind: CobblesKind | null, };

export type AchievementDefinition = { achievement_id: number, start_time: number, end_time: number, tasks: Array<TaskTarget>, points: number, defined_at: number, retired: boolean, retired_at: number | null, cobbles: number, };

/**
 * `GET /v1/definitions`.
 */
export type DefinitionsAnswer = { quests: Array<QuestDefinition>, achievements: Array<AchievementDefinition>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type TaskProgress = { count: number, task_id: number, total: number, };

export type PlayerQuest = { quest_id: number, interval_id: number, tasks: Array<TaskProgress>, completed: boolean, completed_at: number | null, retired: boolean, };

/**
 * `GET /v1/players/{id}/quests`.
 */
export type PlayerQuestsAnswer = { player_id: string, day: number, start_time: number, end_time: number, quests: Array<PlayerQuest>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type PlayerAchievement = { achievement_id: number, points: number, tasks: Array<TaskProgress>, completed: boolean, completed_at: number | null, retired: boolean, };

/**
 * `GET /v1/players/{id}/achievements`.
 */
export type PlayerAchievementsAnswer = { player_id: string, points: number, achievements: Array<PlayerAchievement>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/players/{id}/cobbles`.
 */
export type PlayerCobblesAnswer = { player_id: string, cobbles: number, credits: number, credits_claimed: number, credits_spent: number, achievements_claimed: Array<number>, skins_bought: number, skins_spent: number, xp: number, level: number, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type Pack = { pack_id: number, cobbles: number, price: string, active: boolean, };

/**
 * `GET /v1/packs`.
 */
export type PacksAnswer = { packs: Array<Pack>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type PackPurchase = { pack_id: number, cobbles: number, price: string, balance: number, referrer: string | null, referral: string, block: number, tx: number, idx: number, purchased_at: number, };

/**
 * `GET /v1/players/{id}/packs`: `next` is `<block>:<tx>:<idx>`.
 */
export type PlayerPacksAnswer = { player_id: string, purchases: Array<PackPurchase>, next: string | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type SkinPrice = { theme: number, plan: number, cobbles: number, };

/**
 * `GET /v1/skins`.
 */
export type SkinsAnswer = { theme: number | null, prices: Array<SkinPrice>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type OwnedSkins = { theme: number, plans: Array<number>, };

/**
 * `GET /v1/players/{id}/skins`.
 */
export type PlayerSkinsAnswer = { player_id: string, owned: Array<OwnedSkins>, active: Array<number>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type ReferralTotal = { count: number, total: string, };

/**
 * `GET /v1/players/{id}/referrals`.
 */
export type PlayerReferralsAnswer = { player_id: string, total: string, games: ReferralTotal, packs: ReferralTotal, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type PvpAttack = { attacker: string, id: number, defender: string, npc: boolean, target: number, tiles: number, score: number, stars: number, surrendered: boolean, gained: number, lost: number, opened_at: number, finished_at: number, };

export type AttackSide = "attacker" | "defender";

/**
 * `GET /v1/players/{id}/attacks` and `/defences`.
 */
export type PlayerAttacksAnswer = { player_id: string, side: AttackSide, attacks: Array<PvpAttack>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/players/{id}/attacks/{n}`.
 */
export type PlayerAttackAnswer = { attack: PvpAttack, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type CobbleClaimKind = "quest" | "achievement";

export type CobbleClaim = { kind: CobbleClaimKind, id: number, period: number, cobbles: number, claimed_at: number, };

export type CreditClaim = { kind: CobblesKind, period: number, claimed_at: number, };

/**
 * `GET /v1/players/{id}/claims`.
 */
export type PlayerClaimsAnswer = { player_id: string, day: number, week: number | null, claims: Array<CobbleClaim>, credits: Array<CreditClaim>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type VaultClaimKind = "claim" | "collect";

export type VaultClaim = { kind: VaultClaimKind, amount: string, recipient: string | null, block: number, tx: number, idx: number, transaction_hash: string, claimed_at: number, };

/**
 * `GET /v1/players/{id}/vault/claims`: `next` is `<block>:<tx>:<idx>`.
 */
export type PlayerVaultClaimsAnswer = { player_id: string, claimed: string, count: number, collected: string, collected_count: number, claims: Array<VaultClaim>, next: string | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type NameSource = "chain" | "cartridge";

/**
 * `GET /v1/names/{name}`: `player_id` and `source` are null for nobody known.
 */
export type NameHolderAnswer = { name: string, player_id: string | null, source: NameSource | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A village's founding (#1228): its starter layout (0 to 63), its block and time.
 */
export type EstateFounding = { starter: number, block: number, time: number, };

/**
 * The copies of a plan in the inventory, 1 to 4,095.
 */
export type InventoryCount = { plan: number, count: number, };

/**
 * `GET /v1/players/{id}/estate` (#1228, Rust indexer only): `Account.estate`'s answer, `level` 0, `slots` 0 and
 * `bought` 0 before the founding; `bought` the layout slots open, bit `i` slot `i`; `inventory` by plan, none at 0.
 */
export type PlayerEstateAnswer = { player_id: string, founded: EstateFounding | null, level: number, slots: number, bought: number, inventory: Array<InventoryCount>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A pending chest (#1228): `rank` 1 basic, 2 rare, 3 epic; `league` the holder's when granted (0 to 22); `origin` 0 PvP,
 * 1 Story; its grant's block and time.
 */
export type PendingChest = { rank: number, league: number, origin: number, block: number, time: number, };

/**
 * The open chest: the plans it shows (`rank` of them, one to claim), the Cobbles it credited, its opening's block and
 * time.
 */
export type OpenChest = { rank: number, origin: number, plans: Array<number>, cobbles: number, block: number, time: number, };

/**
 * `GET /v1/players/{id}/chests` (#1228, Rust indexer only): `Account.chests` at the served block (`today` the PvP
 * chests granted on its day, `opened` the chests opened, `pending` oldest first, `open` or null) and the count of
 * chests dropped.
 */
export type PlayerChestsAnswer = { player_id: string, today: number, opened: number, pending: Array<PendingChest>, open: OpenChest | null, dropped: number, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A purchase of the daily shop: its offer's slot (0 to 2), the plan, its price in Cobbles, its block and time.
 */
export type ShopPurchase = { slot: number, plan: number, price: number, block: number, time: number, };

/**
 * `GET /v1/players/{id}/shop?day` (#1228, Rust indexer only): the player's purchases of `day` (today's by default) by
 * slot, and their bitmap `bought` (bit `i` slot `i`), at the served block.
 */
export type PlayerShopAnswer = { player_id: string, day: number, bought: number, purchases: Array<ShopPurchase>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A live guild at the served block (#1230, Rust indexer only), as `Guild.guild` and its creation's event give it: the
 * settings in force (`join_type` 1 Open, 2 By request, 3 Invite only; `emblem` its four bytes), the leader (the member
 * of rank 4), the member count and the creation time.
 */
export type GuildRow = { guild_id: number, name: string, emblem: number, join_type: number, min_level: number, min_crowns: number, leader: string, members: number, created_at: number, };

/**
 * A member: `rank` 0 Recruit to 4 Leader, `joined_at` their joining time (seconds).
 */
export type GuildMemberRow = { player_id: string, rank: number, joined_at: number, };

/**
 * `GET /v1/guilds/{id}`: the members by rank, then the earliest joined first; 404 for no live guild.
 */
export type GuildAnswer = { guild: GuildRow, members: Array<GuildMemberRow>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

export type GuildLogKind = "created" | "settings" | "disbanded" | "joined" | "left" | "kicked" | "promoted" | "demoted" | "leader" | "rotation_claimed" | "rotation_cancelled";

/**
 * A line of a guild's log, one of Guild's events: `actor` who did it (joined, left: the player; leader: the one
 * before), `target` on whom (joined: who let them in; kicked, promoted, demoted; leader: the new one; a rotation's
 * heir); `rank` a promotion's or demotion's new rank; `detail` a join's way (1 open, 2 request, 3 invitation) or a
 * leader change's cause (1 transfer, 2 rotation).
 */
export type GuildLogRow = { kind: GuildLogKind, at: number, block: number, actor: string | null, target: string | null, rank: number | null, detail: number | null, };

/**
 * `GET /v1/guilds/{id}/log`: the latest 100 lines, oldest first; 404 for a guild not created.
 */
export type GuildLogAnswer = { guild_id: number, log: Array<GuildLogRow>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A player's membership: their guild's name and emblem, their rank and joining time, the block of its last change.
 */
export type Membership = { guild_id: number, name: string, emblem: number, rank: number, joined_at: number, since_block: number, };

/**
 * `GET /v1/players/{id}/guild`: `membership` null in no guild. The head is the block the social service authorises a
 * write against.
 */
export type PlayerGuildAnswer = { player_id: string, membership: Membership | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * The layout saved last in a slot, as `Village.layout` gives it (its tiles' count, the Town Hall's slots when it
 * was saved, its score, its tiles `packed` as sent, `village/packing.cairo`), its block and time.
 */
export type VillageLayout = { slot: number, tiles: number, slots: number, score: number, packed: Array<string>, block: number, time: number, };

/**
 * `GET /v1/players/{id}/village` (#1228, Rust indexer only): the active slot (the layout attackers face; 0 until
 * an activation) and the slots with a layout saved, by slot, at the served block.
 */
export type PlayerVillageAnswer = { player_id: string, active: number, layouts: Array<VillageLayout>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A player's last attack as `Arena.attack` gives it (#1228, Rust indexer only): `status` 1 open, 2 finished, 3
 * surrendered, 4 skipped; `target` the snapshot's score (the stars' 100 %), `size` the deck's tiles, `played` the moves
 * so far, `score` the running score (the final one once ended), `started_at` the start's time. `game` is the engine's
 * game of its moves: null while open (no event carries it before the end), 0 when skipped.
 */
export type ArenaAttack = { id: number, status: number, defender: string, npc: boolean, target: number, game: number | null, size: number, played: number, started_at: number, score: number, stars: number, };

/**
 * `GET /v1/players/{id}/attack` (#1228, Rust indexer only): the player's last attack at the served block, null
 * before any.
 */
export type PlayerArenaAttackAnswer = { player_id: string, attack: ArenaAttack | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A move of an attack (`AttackPlayed`): `index` from 0, the tile's `plan`, discarded (orientation and cell 0) or
 * built turned to `orientation` (1 North to 4 West) at `(x, y)` on the engine's board, the running score after it,
 * its block and time.
 */
export type AttackMove = { index: number, plan: number, discard: boolean, orientation: number, x: number, y: number, score: number, block: number, time: number, };

/**
 * `GET /v1/players/{id}/attacks/{n}/moves` (#1228, Rust indexer only): the replay of the player's attack `n`, open
 * or ended, its moves in order at the served block; `game` null while open. 404 for an attack unknown or skipped.
 */
export type AttackMovesAnswer = { attacker: string, id: number, defender: string, game: number | null, moves: Array<AttackMove>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A player of the ranking by crowns (#1228, Rust indexer only): `place` from 1, the count `Matchmaker` keeps for
 * them (`crowns_of`), `name` on chain, else the cached Cartridge username (display only). Ties: who reached the
 * count first in the chain's order stands first.
 */
export type RankingEntry = { place: number, player_id: string, crowns: number, name: string | null, };

/**
 * `GET /v1/ranking/players?limit&offset` (#1228, Rust indexer only): a page of the players by crowns (no NPC), the
 * players ranked; `next_offset` is the next page's `offset`.
 */
export type RankingPageAnswer = { total: number, entries: Array<RankingEntry>, next_offset: number | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/ranking/players/{id}` (#1228, Rust indexer only): the player's place, null without crowns at the served
 * block, and the players ranked.
 */
export type RankingPlaceAnswer = { player_id: string, entry: RankingEntry | null, total: number, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/ranking/among?players=` (#1228, Rust indexer only): the listed players (comma-separated, at most 501:
 * the follows' cap and the viewer) that have crowns, ranked among themselves (`place` in the list).
 */
export type RankingAmongAnswer = { entries: Array<RankingEntry>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A structure type that scores, as the profile's Stats name it (`Scored`'s category: 3, 2, 1, 5).
 */
export type StructureCategory = "City" | "Road" | "Forest" | "Wonder";

/**
 * A structure type's figures over a span (#1228, Rust indexer only): the points its closings scored, the best
 * closing's points, the structures closed.
 */
export type StructureRecord = { category: StructureCategory, points: number, best: number, closed: number, };

/**
 * A player's figures over all time: the same three in all, then per structure type (City, Road, Forest, Wonder).
 */
export type RecordSpan = { points: number, best: number, closed: number, structures: Array<StructureRecord>, };

/**
 * A player's figures over a season of the Matchmaker's clock (0: before season 1, or no clock).
 */
export type SeasonRecord = { season: number, points: number, best: number, closed: number, structures: Array<StructureRecord>, };

/**
 * A season of the Hall of Fame: the crowns `Matchmaker.league` gave at its last second (the season under way's so
 * far) and their league (0 Unranked to 22 Grand Master).
 */
export type SeasonStanding = { season: number, league: number, crowns: number, };

/**
 * `GET /v1/players/{id}/records` (#1228, Rust indexer only): the profile's Stats from the structures the player's
 * Challenge games closed (`season` the one under way; `seasons` those with a closing, in order) and its Hall of Fame
 * (each season from 1 since the player's first count).
 */
export type PlayerRecordsAnswer = { player_id: string, season: number, seasons: Array<SeasonRecord>, all_time: RecordSpan, hall_of_fame: Array<SeasonStanding>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A guild as the search, the suggestions and the ranking list it (#1230, part 2): its settings in force, its member
 * count, `score` the sum of its members' crowns at the served time, `active` its Guild events of the last week.
 */
export type GuildListingRow = { guild_id: number, name: string, emblem: number, join_type: number, min_level: number, min_crowns: number, members: number, score: number, active: number, };

/**
 * `GET /v1/guilds?q=&join_type=&meets=&min_members=&max_members=`: by tag (`#` and its digits), the one guild; by
 * name, from a word's start whatever the case, those it starts first, then by ID; an empty query, every guild by
 * the ranking's order. Then the filters (`meets`: a player whose level and crowns meet the requirements), at most 30.
 */
export type GuildSearchAnswer = { guilds: Array<GuildListingRow>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/guilds/suggestions?player=`: the guilds the player may apply to (not theirs, not Invite only, not full,
 * the requirements met), the most active first, then by score, then the lowest ID; at most 30.
 */
export type GuildSuggestionsAnswer = { player_id: string, guilds: Array<GuildListingRow>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/guilds/ranking`: the first 30 guilds by score, then by members, then the lowest ID.
 */
export type GuildRankingAnswer = { guilds: Array<GuildListingRow>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/guilds/{id}/place`: the guild's place in the whole ranking (1 first), past its 30; 404 for no live guild.
 */
export type GuildPlaceAnswer = { place: number, guild: GuildListingRow, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A key an account had (#1230, part 3): OpenZeppelin's account's public key, added at `added_block` (its
 * initialisation or a `set_public_key`) and removed at `removed_block` (null: still its key at the served block).
 */
export type AccountKey = { key: string, added_block: number, removed_block: number | null, };

/**
 * `GET /v1/accounts/{address}/keys`: the account's keys at the served block in the order added, `current` the one in
 * force (null and no keys for an account with no key event, as one not deployed yet). The head is the block the
 * social service checks a session's key against.
 */
export type AccountKeysAnswer = { account: string, current: string | null, keys: Array<AccountKey>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A seeded game's end (#1229, Rust indexer only): its score, `recorded` when it ended before its context's end (a
 * late game ranks nowhere), its time.
 */
export type TrialGameEnd = { score: number, recorded: boolean, ended_at: number, };

/**
 * `GET /v1/trial/games/{id}` (#1229, Rust indexer only): a game of `Trial` at the served block, its player, its
 * context (`kind` 1 the Puzzle, 2 the Joust, 3 the Tournament; `period` the Puzzle's day; `round`), its context's deck
 * seed, its start and its end (null while open). 404 for a game unknown there.
 */
export type TrialGameAnswer = { game_id: number, player_id: string, kind: number, period: number, round: number, deck_seed: string, started_at: number, end: TrialGameEnd | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A prize claimed from `Trial` (`PuzzlePrizeClaimed`): the kind and period won, the Cobbles, the claim's block and time.
 */
export type TrialPrize = { kind: number, period: number, cobbles: number, block: number, time: number, };

/**
 * `GET /v1/players/{id}/trial/prizes` (#1229, Rust indexer only): the prizes the player claimed, the newest first.
 */
export type PlayerTrialPrizesAnswer = { player_id: string, prizes: Array<TrialPrize>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A player of a Puzzle day's ranking (#1229, Rust indexer only): their place (1 first), their best score of the day.
 */
export type PuzzleEntry = { place: number, player_id: string, name: string | null, score: number, };

/**
 * The viewer's place and best score of a Puzzle day.
 */
export type PuzzlePlace = { place: number, score: number, };

/**
 * `GET /v1/puzzle/standing?day&viewer&limit&offset` (#1229, Rust indexer only): a Puzzle day's ranking at the served
 * block (`day` absent: the served block's), each player's best by score, then the earlier time, then the completion
 * order (`comparePuzzle`, the contract's `leader`). `seed` is the day's deck seed, null before its first start;
 * `ends_at` its end, after which nothing ranks; `players` every player with a result; `me` the viewer's place.
 */
export type PuzzleStandingAnswer = { day: number, ends_at: number, seed: string | null, entries: Array<PuzzleEntry>, players: number, me: PuzzlePlace | null, next_offset: number | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/puzzle/games/{id}` (#1229, Rust indexer only): a finished Puzzle game's effect on its player's day, their
 * best and place before and after it (null: no result then), the day's players after it; `late`, it ended past its
 * day and ranks nowhere. 404 for a game unknown, open, of another kind, or of a day pruned to its final ranking.
 */
export type PuzzleResultAnswer = { game_id: number, player_id: string, day: number, score: number, best_before: number | null, best_after: number | null, place_before: number | null, place_after: number | null, players: number, late: boolean, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A Puzzle day the player won: ended at the served block, first of its final ranking (the claim's winner).
 */
export type PuzzlePrize = { day: number, score: number, players: number, top: Array<PuzzleEntry>, claimed: boolean, };

/**
 * `GET /v1/players/{id}/puzzle/prizes` (#1229, Rust indexer only): the days the player won, the newest first, each
 * with its first ten (`PUZZLE_PRIZE_TOP`) and whether its Cobbles were claimed.
 */
export type PlayerPuzzlePrizesAnswer = { player_id: string, prizes: Array<PuzzlePrize>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A game of the weekly Tournament (#1194; #1229, Rust indexer only): its round, its side of the round (the seat's
 * bits above the round's), its player, its id, and its score and end time once `Trial` recorded it (null: open, or
 * unfinished at the round's end, which counts as 0 after every finished game).
 */
export type KnockoutGame = { round: number, side: number, player_id: string, name: string | null, game_id: number, score: number | null, time: number | null, };

/**
 * One round of a player's run: `bye` when the other half of their match was left empty by the draw (the round is
 * skipped); else their game and the other half's (null: not entered), and whether theirs goes through as the games
 * stand (the contract's `beats`: the higher score, then the earlier time, then the lower side; no game loses). The
 * round's day, the calendar's, decides.
 */
export type KnockoutStep = { round: number, bye: boolean, own: KnockoutGame | null, theirs: KnockoutGame | null, leads: boolean, };

/**
 * Where a player plays a week, from its draw: the group played in (`into`, the lowest of the groups carried into
 * it), the bracket (0 first) and the seat (0 to 63), the bracket's players, the block's brackets and players.
 */
export type KnockoutSeat = { into: number, bracket: number, seat: number, size: number, brackets: number, players: number, };

/**
 * A run claimed (`TournamentClaimed`): the last round reached, whether the bracket was won, the Cobbles, the block.
 */
export type KnockoutClaim = { reached: number, champion: boolean, cobbles: number, block: number, };

/**
 * A player's run of a week: the group they registered in (0 Wood to 8) and their index there, their seat (null
 * before the draw), their rounds from the first to the first they do not lead (or the last), their claim.
 */
export type KnockoutRun = { player_id: string, group: number, index: number, seat: KnockoutSeat | null, steps: Array<KnockoutStep>, claim: KnockoutClaim | null, };

/**
 * `GET /v1/tournament/weeks/{week}?viewer` (#1229, Rust indexer only): the weekly Tournament's week at the served
 * block: each group's registrations (nine, Wood first), whether it is drawn, the viewer's run (null: no viewer, or
 * not registered).
 */
export type KnockoutWeekAnswer = { week: number, groups: Array<number>, drawn: boolean, run: KnockoutRun | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A player of a bracket, at their seat.
 */
export type KnockoutEntrant = { seat: number, player_id: string, name: string | null, };

/**
 * `GET /v1/tournament/weeks/{week}/brackets/{into}/{bracket}` (#1229, Rust indexer only): a bracket of a week's
 * draw, its players by seat and every game entered in it, by round then side. 404 for a bracket not drawn.
 */
export type KnockoutBracketAnswer = { week: number, into: number, bracket: number, entrants: Array<KnockoutEntrant>, games: Array<KnockoutGame>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A jouster of a side's top ten (#1196; #1229, Rust indexer only): their number in the guild's week, their best
 * and their games entered.
 */
export type JoustJouster = { player_id: string, name: string | null, member: number, best: number, games: number, };

/**
 * A guild's joust settled (`JoustSettled`): its outcome (1 a win, 2 a loss, 3 a draw, 4 a bye), its rating before and
 * after, the block.
 */
export type JoustSettlement = { outcome: number, before: number, after: number, block: number, };

/**
 * A guild's side of a week: its band and index there, its rating at registration, its score as its games stand (the
 * ten best members' bests, the 11th best, the members who finished a game), its games entered, its top ten (the
 * higher best first, then the earlier reached: the contract's order), its settlement.
 */
export type JoustSide = { guild_id: number, name: string | null, emblem: number | null, band: number, index: number, rating: number, total: number, eleventh: number, played: number, games: number, top: Array<JoustJouster>, settlement: JoustSettlement | null, };

/**
 * The Cobbles a jouster claimed, and the block.
 */
export type JoustClaim = { cobbles: number, block: number, };

/**
 * The viewer's games of a week: the guild they played for, their number there, their games, their best and its
 * place among the guild's jousters (null: no game finished), their game entered and not recorded, their claim.
 */
export type JoustMe = { player_id: string, guild_id: number, member: number, games: number, best: number | null, place: number | null, open_game: number | null, claim: JoustClaim | null, };

/**
 * `GET /v1/joust/weeks/{week}/guilds/{guild}?viewer` (#1229, Rust indexer only): a guild's joust of a week at the
 * served block: whether the week is paired and its guilds registered, the guild's side (null: not registered), its
 * opponent's (null: not paired, or a bye), `bye`, and the viewer's games (null: no viewer, or none that week).
 */
export type JoustWeekAnswer = { week: number, paired: boolean, guilds: number, side: JoustSide | null, opponent: JoustSide | null, bye: boolean, me: JoustMe | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A guild of the Joust ranking: its place, its rating, its last settlement's move (null: it did not settle in the
 * last week settled).
 */
export type JoustRankingEntry = { place: number, guild_id: number, name: string | null, emblem: number | null, rating: number, change: number | null, };

/**
 * A guild's place in the Joust ranking, its rating and its peak (at least 1,000).
 */
export type JoustPlace = { place: number, rating: number, peak: number, };

/**
 * `GET /v1/joust/ranking?limit&offset&guild` (#1229, Rust indexer only): the guilds that settled a joust, by rating
 * (then the lower id), a page of them; the weeks settled, the guilds ranked, and `guild`'s place (null: not given,
 * or not ranked).
 */
export type JoustRankingAnswer = { jousts: number, guilds: number, entries: Array<JoustRankingEntry>, own: JoustPlace | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * `GET /v1/joust/games/{id}` (#1229, Rust indexer only): a Joust game, its week, player, guild and number among the
 * player's games of the week; once `Trial` recorded it (ended before the week's end), its score, the player's best
 * and the guild's total before and after it (each null until then). 404 for no Joust game.
 */
export type JoustGameAnswer = { game_id: number, week: number, player_id: string, guild_id: number, game: number, recorded: boolean, score: number | null, best_before: number | null, best_after: number | null, total_before: number | null, total_after: number | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * An Expedition tier claimed (`ExpeditionClaimed`): the tier (1 Scout to 4 Cartographer), its Cobbles, the block.
 */
export type ExpeditionClaim = { tier: number, cobbles: number, block: number, };

/**
 * The viewer's board of a week: its engine game, its moves, the week's total and the objectives done (bit 0 the
 * crossroads, 1 the ruin, 2 the villages, 3 the season's landmark), the highest tier it reaches (0: none) and its
 * Cobbles, its claim.
 */
export type ExpeditionOwn = { player_id: string, game_id: number, moves: number, total: number, done: number, tier: number, cobbles: number, claim: ExpeditionClaim | null, };

/**
 * `GET /v1/expedition/weeks/{week}?viewer` (#1197; #1229, Rust indexer only): a week of the Expedition at the served
 * block: its season (0 winter to 3 autumn), its bag's 42 plan codes in card order (null before its first draw), its
 * explorers (the boards opened), how many completed each objective (by bit) and reached each tier or a higher one
 * (Scout first), the tiers claimed, the viewer's board (null: no viewer, or no board).
 */
export type ExpeditionWeekAnswer = { week: number, season: number, bag: Array<number> | null, explorers: number, objectives: Array<number>, tiers: Array<number>, claims: number, own: ExpeditionOwn | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A board's day drawn (`ExpeditionDrawn`): the cards held after it (bit `c` for card `c` of the bag), those it took
 * and those a full hand lost, the block.
 */
export type ExpeditionDraw = { day: number, hand: number, drawn: number, lost: number, block: number, };

/**
 * A board's move (`ExpeditionPlayed`), `n` from 1: the card, its plan, its orientation (0 a discard) and cell (the
 * contract's coordinates), the week's total and the objectives done after it, the block.
 */
export type ExpeditionMove = { n: number, card: number, plan: number, orientation: number, x: number, y: number, total: number, done: number, block: number, };

/**
 * `GET /v1/expedition/weeks/{week}/players/{player}` (#1229, Rust indexer only): a player's board of a week, its
 * draws and moves in order and its claim. A week over below the history's floor is `compacted`: its draws are gone
 * and its last move (its final total and objectives) is the only one kept. 404 for no board.
 */
export type ExpeditionBoardAnswer = { week: number, player_id: string, game_id: number, compacted: boolean, draws: Array<ExpeditionDraw>, moves: Array<ExpeditionMove>, claim: ExpeditionClaim | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A board of the week's standing: its place, its player, the week's total, the objectives done, its tier.
 */
export type ExpeditionStandingEntry = { place: number, player_id: string, name: string | null, total: number, done: number, tier: number, };

/**
 * The viewer's place in the week's standing and their total.
 */
export type ExpeditionPlace = { place: number, total: number, };

/**
 * `GET /v1/expedition/weeks/{week}/standing?limit&offset&viewer` (#1229, Rust indexer only): the week's boards by
 * total (then the earlier last move, then the lower player id), a page of them, the explorers and the viewer's place
 * (null: not given, or no board). No prize depends on a place: the tiers are absolute.
 */
export type ExpeditionStandingAnswer = { week: number, explorers: number, entries: Array<ExpeditionStandingEntry>, own: ExpeditionPlace | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A Masterpiece tier claimed (`MasterpieceClaimed`): the board's place among the counted boards (1 plus the counted
 * boards of the buckets above its own), the counted boards, the tier (5 the top 1 % to 1 a counted board), its
 * Cobbles, the block.
 */
export type MasterpieceClaim = { place: number, counted: number, tier: number, cobbles: number, block: number, };

/**
 * A tier's bar as the week stands: the tier (5 the top 1 % to 1 every counted board), its last place (its share of
 * the counted boards, rounded up; 0 with none) and the lowest score that holds it (the bound of the bucket of the
 * board at that place, as the claim places a board; null while no board is counted).
 */
export type MasterpieceBar = { tier: number, place: number, from: number | null, };

/**
 * A counted board of the week's ranking: its place (the claim's: the boards of one bucket share its best place), its
 * player, the masterpiece's size and points, the score (the points less 50 a discard).
 */
export type MasterpieceEntry = { place: number, player_id: string, name: string | null, size: number, points: number, score: number, };

/**
 * The viewer's board of a week: its engine game, the days opened (the last opened plus 1), the card in hand (`1 +
 * 12 d + c`, card `c` of day `d`; 0 none), its moves and discards, the masterpiece (size 0: none) and the score, its
 * bucket (plus 1; 0 not counted), its place and tier among the counted boards now (null, 0: not counted) and the
 * tier's Cobbles, its claim.
 */
export type MasterpieceOwn = { player_id: string, game_id: number, opened: number, hand: number, moves: number, discards: number, size: number, points: number, score: number, bucket: number, counted: boolean, place: number | null, tier: number, cobbles: number, claim: MasterpieceClaim | null, };

/**
 * `GET /v1/masterpiece/weeks/{week}?viewer` (#1198; #1229, Rust indexer only): a week of the Masterpiece at the served
 * block: its season (0 winter to 3 autumn) and kind (the engine's category: 3 the city, 2 the road, 5 the crowned
 * wonder, 1 the forest), the boards opened, the counted ones (`builders`), the tiers' bars (tier 5 first), the
 * week's best (null: none counted), the claims, the viewer's board (null: no viewer, or no board).
 */
export type MasterpieceWeekAnswer = { week: number, season: number, kind: number, boards: number, builders: number, bars: Array<MasterpieceBar>, master: MasterpieceEntry | null, claims: number, own: MasterpieceOwn | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * The viewer's place among the counted boards and their score.
 */
export type MasterpiecePlace = { place: number, score: number, };

/**
 * `GET /v1/masterpiece/weeks/{week}/ranking?limit&offset&viewer` (#1229, Rust indexer only): the week's counted
 * boards by score (then the earlier last move, then the lower player id), a page of them, each at the claim's place,
 * the counted boards and the viewer's place (null: not given, or not counted).
 */
export type MasterpieceRankingAnswer = { week: number, kind: number, builders: number, entries: Array<MasterpieceEntry>, own: MasterpiecePlace | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A day's cards (`DayBagDrawn`), the same for every board: their 12 plan codes in card order, the block.
 */
export type MasterpieceDay = { day: number, cards: Array<number>, block: number, };

/**
 * A day opened on a board (`MasterpieceOpened`): the day, the card in hand after it, the block.
 */
export type MasterpieceOpen = { day: number, hand: number, block: number, };

/**
 * A board's move (`MasterpiecePlayed`), `n` from 1: the card played (`1 + 12 d + c`), its plan, its orientation (0 a
 * discard) and cell (the contract's coordinates), the masterpiece after it (points, size), the discards, the score,
 * the bucket (plus 1; 0 not counted), the next card in hand, the block.
 */
export type MasterpieceMove = { n: number, card: number, plan: number, orientation: number, x: number, y: number, points: number, size: number, discards: number, score: number, bucket: number, hand: number, block: number, };

/**
 * `GET /v1/masterpiece/weeks/{week}/players/{player}` (#1229, Rust indexer only): a player's board of a week, the
 * week's days' cards, the board's opens and moves in order (its replay: the starter and the moves' tiles) and its
 * claim. A week over below the history's floor is `compacted`: its opens are gone and its last move (the final
 * masterpiece, score and bucket) is the only one kept. 404 for no board.
 */
export type MasterpieceBoardAnswer = { week: number, player_id: string, game_id: number, compacted: boolean, days: Array<MasterpieceDay>, opens: Array<MasterpieceOpen>, moves: Array<MasterpieceMove>, claim: MasterpieceClaim | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A tier of the Colossus's gauge: its index (0 to 3), its share in percent, the stones it asks, the Cobbles it pays
 * each builder, when it was reached (`TierReached`'s time; null: not yet).
 */
export type ColossusTier = { tier: number, share: number, stones: number, cobbles: number, reached_at: number | null, };

/**
 * The site completed (`ColossusCompleted`): the builder of the completing tile, its block's time, the block.
 */
export type ColossusCompletion = { capstone: string, at: number, block: number, };

/**
 * A board of the site, raised (0 the heart): the stones its start set (nobody's), its stones now (the sealed holes
 * counted), its holes left, the tiles laid on it.
 */
export type ColossusLot = { board: number, raised: number, stones: number, holes: number, tiles: number, };

/**
 * A builder of the week by stones set (then the earlier total, then the lower address): their place (1 first), the
 * tiles laid, the stones set, when that total was reached (or their first tile, with no stone), the Cobbles the
 * place pays once the week is over (150, 100, 75, then 50 to the 10th; 0 past it).
 */
export type ColossusBuilder = { place: number, player_id: string, name: string | null, tiles: number, stones: number, at: number, cobbles: number, };

/**
 * A claim of a week (`ColossusClaimed`): the tiers claimed by it (bit `t`), the top ten's place it claimed (0: none),
 * the Cobbles, the block.
 */
export type ColossusClaim = { tiers: number, place: number, cobbles: number, block: number, };

/**
 * The viewer's week: their place among the builders (null: no tile), tiles, stones and when reached, the cards used
 * (bit `3 d + s`), the tiers claimed (bit `t`), whether their top ten's Cobbles are claimed, the Cobbles of the tiers
 * reached and not claimed (`to_claim`) and of their place in the top ten not claimed (`top_cobbles`, paid once the
 * week is over), their claims.
 */
export type ColossusMe = { player_id: string, place: number | null, tiles: number, stones: number, at: number | null, used: number, claimed: number, top_claimed: boolean, to_claim: number, top_cobbles: number, claims: Array<ColossusClaim>, };

/**
 * `GET /v1/colossus/weeks/{week}?viewer` (#1199; #1229, Rust indexer only): a week's site at the served block: its
 * season (0 winter to 3 autumn), rings and seed (the hands and the boards' starts are drawn from it), its cells, the
 * boards raised, the gauge (its stones), the builders, whether the heart is open, the tiers, the completion (null: not
 * complete), each board raised, the top ten and the viewer's week (null: no viewer). 404 before the site's open.
 */
export type ColossusWeekAnswer = { week: number, season: number, rings: number, seed: string, cells: number, raised: number, stones: number, builders: number, heart_open: boolean, tiers: Array<ColossusTier>, completed: ColossusCompletion | null, boards: Array<ColossusLot>, top: Array<ColossusBuilder>, own: ColossusMe | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * The viewer's place among the builders and their stones.
 */
export type ColossusPlace = { place: number, stones: number, };

/**
 * `GET /v1/colossus/weeks/{week}/builders?limit&offset&viewer` (#1229, Rust indexer only): every builder of the week by
 * stones (the top ten's order), a page of them, the builders and the viewer's place (null: not given, or no tile).
 * 404 before the site's open.
 */
export type ColossusBuildersAnswer = { week: number, builders: number, entries: Array<ColossusBuilder>, own: ColossusPlace | null, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A tile laid (`TilePlaced`): its builder, the card of their hand (`3 d + s`), its plan, orientation and cell ((0, 0)
 * the south-west), the stones it set (the builder's), its block and the block's time.
 */
export type ColossusTile = { player_id: string, card: number, plan: number, orientation: number, x: number, y: number, stones: number, block: number, time: number, };

/**
 * A hole sealed (no card fits it any more), and the block of the tile that sealed it.
 */
export type ColossusCell = { x: number, y: number, block: number, };

/**
 * `GET /v1/colossus/weeks/{week}/boards/{board}` (#1229, Rust indexer only): a board of the site (0 the heart): its
 * side, the stones its start set, its stones and holes now, the tiles laid and the holes sealed, in order. The start's
 * tiles are drawn from the week's seed (not in the events). A week over below the history's floor is `compacted`:
 * its tiles and seals are gone, its counters kept. 404 for a board not raised.
 */
export type ColossusBoardAnswer = { week: number, board: number, size: number, raised: number, stones: number, holes: number, compacted: boolean, tiles: Array<ColossusTile>, sealed: Array<ColossusCell>, version: 1, status: OkStatus, head: ApiHead, behind: number, };

/**
 * A refusal's stable code (`services.md` 5): game-core's refusals (`ChatRefusal`, `FollowRefusal`, `BlockRefusal`,
 * `GuildRefusal`, the sources' `unknown-player`), then the service's own. A code is never renamed, only added.
 */
export type ErrorCode = "empty" | "too-long" | "level-low" | "too-fast" | "per-minute" | "repeat" | "not-in-guild" | "not-yours" | "blocking" | "blocked" | "declined" | "not-author" | "rank-not-above" | "deleted" | "self" | "reported-already" | "reason" | "not-a-request" | "not-found" | "limit" | "unknown-player" | "in-guild" | "member-already" | "name-length" | "name-chars" | "name-taken" | "description-length" | "emblem" | "join-type" | "requirements" | "full" | "crowns-low" | "open" | "by-request" | "invite-only" | "request-pending" | "no-request" | "message-length" | "rank" | "kick-cooldown" | "reason-length" | "top-rank" | "bottom-rank" | "leader-must-transfer" | "announcement-empty" | "announcement-length" | "invited-already" | "invite-expired" | "create-too-soon" | "unauthenticated" | "chain-behind" | "chain-unavailable" | "invalid" | "rate-limited" | "no-key" | "epoch-taken" | "epoch-stale" | "internal" | "challenge-expired" | "challenge-unknown" | "wrong-origin" | "wrong-chain" | "bad-signature" | "banned" | "muted";

/**
 * Every refusal of the social service (a 4xx or 5xx, and the socket's `error` frame): `code` is stable, `detail`
 * is for a human and never parsed; `retry_at` (seconds) when a rate limit lets the player try again, or when their ban
 * or World mute ends.
 */
export type SocialError = { code: ErrorCode, detail: string, retry_at?: number, };

/**
 * `POST /v1/session/challenge`: the challenge to sign under `'Paved Social'` on `chain_id`, once, before its expiry.
 */
export type LoginChallenge = { chain_id: string, challenge: Login, };

/**
 * `POST /v1/session`, answered with a `Session`: `chain_id` the chain the client signed for; `public_key` only for an
 * account not deployed yet (`social.md` 5.3), checked against the counterfactual address.
 */
export type LoginRequest = { account: string, chain_id: string, challenge: Login, signature: Signature, public_key?: string, };

/**
 * The bearer token, and its expiry (seconds), renewed while it is used. `POST /v1/logout` ends it.
 */
export type Session = { token: string, expires_at: number, };

/**
 * The lowest guild rank (0 Recruit to 4 Leader) each right needs (game-core's `GUILD_RIGHTS`).
 */
export type GuildRights = { invite: number, answer: number, post: number, kick: number, promote: number, settings: number, };

/**
 * `GET /v1/config`: the figures a client draws with (`services.md` 5); lengths in characters, times in seconds;
 * a client reloads the word list (`GET /v1/words`) when `word_list_version` changes.
 */
export type SocialConfig = { chat_message_max: number, chat_world_min_level: number, chat_world_interval_s: number, chat_world_per_minute: number, chat_interval_s: number, chat_page_size: number, follow_limit: number, guild_max_members: number, guild_name_min: number, guild_name_max: number, guild_description_max: number, guild_announcement_max: number, guild_request_message_max: number, guild_kick_reason_max: number, guild_kick_cooldown_s: number, guild_invite_ttl_s: number, guild_rights: GuildRights, online_window_s: number, word_list_version: number, 
/**
 * How long the service keeps a conversation's messages (`social.md` 5.2): the World's, a guild's, a private one's.
 */
chat_retention_world_s: number, chat_retention_guild_s: number, chat_retention_private_s: number, };

/**
 * `GET /v1/words`: the word list the World's filter and the readers' clients apply, with its version.
 */
export type WordList = { version: number, words: Array<string>, };

/**
 * A page of a list: `next` is the cursor of the following page (`?cursor=`), null at the end.
 */
export type Page<T> = { items: Array<T>, next: string | null, };

/**
 * A frame the client sends on the socket (`GET /v1/socket`): `auth` first, with the session's token (a socket whose
 * first frame is another reads the World only, as a guest); then the conversations it follows, `null` for every
 * conversation of the player (the overview's badge). `after`: the last `seq` the client holds of that conversation,
 * to be sent what came since (a resume); absent, only what comes from now on.
 */
export type ClientFrame = { "type": "auth", token: string, } | { "type": "subscribe", conversation: string | null, after?: number, } | { "type": "unsubscribe", conversation: string | null, };

/**
 * A frame the service sends on the socket: a subscription taken, from `seq` on; a new message, one deleted (each
 * with its conversation's `seq`, one higher than the last, and the conversation's head after it, as `me` sees it);
 * `resync` when a resume's gap is too large (read the latest page over HTTP, then subscribe again); a new guild
 * epoch, or a refusal.
 */
export type ServerFrame = { "type": "subscribed", conversation: string, seq: number, } | { "type": "message", message: ChatRow, seq: number, head: ChatHead, } | { "type": "deleted", conversation: string, id: string, seq: number, head: ChatHead, } | { "type": "resync", conversation: string, } | { "type": "epoch", guild: number, number: number, } | { "type": "error", error: SocialError, };

/**
 * A Stark ECDSA signature, as starknet.js's `{r, s}`.
 */
export type Signature = { r: string, s: string, };

/**
 * The preset `u256`: two `u128` halves; its JSON is starknet.js's, `{"low": "0x..", "high": "0x.."}`.
 */
export type U256 = { low: string, high: string, };

/**
 * The login's challenge (`social.md` 5.3): the service's origin, its random nonce, an expiry 5 minutes ahead.
 */
export type Login = { origin: string, nonce: string, expiry: string, };

/**
 * A World message (`social.md` 5.4): `text_hash` is `string_hash` of the text as written, before the word filter;
 * `reply_to` the answered message's id, 0 for none; `counter` the sender's own.
 */
export type WorldMessage = { conversation: string, sender: string, text_hash: string, reply_to: string, at: string, counter: string, };

/**
 * An encrypted message's envelope (`messaging-encryption.md` 3.2): `epoch` 0 in a private conversation,
 * `reader_version` 0 in a guild; `sealed` the SHA-256 of the nonce and the ciphertext, `commitment` the franking one.
 */
export type Message = { conversation: string, sender: string, epoch: string, sender_version: string, reader_version: string, at: string, counter: string, sealed: U256, commitment: U256, };

/**
 * A guild's epoch (`messaging-encryption.md` 3.2 and 6): `members` the SHA-256 of the sorted addresses, `wraps` of the
 * wraps in the members' order, `key_commitment` section 6.4's.
 */
export type Epoch = { guild: string, number: string, block: string, members: U256, wraps: U256, key_commitment: U256, creator: string, at: string, };

/**
 * A messaging key bound to its account (`messaging-encryption.md` 3.1), with game-core's field names
 * (`keyBindingTypedData`): the X25519 public key, its version, the time.
 */
export type MessagingKey = { account: string, public_key: U256, key_version: string, time: string, };

/**
 * A request to join a guild (`social.md` 6.3), signed by the player, redeemed by `Guild.accept_request`: `guild` the
 * contract's address, `nonce` the player's.
 */
export type JoinRequest = { guild: string, guild_id: string, player: string, nonce: string, expiry: string, };

/**
 * An invitation (`social.md` 6.3), signed by an Officer or the Leader, redeemed by `Guild.accept_invitation`: `nonce`
 * the invitee's.
 */
export type Invitation = { guild: string, guild_id: string, inviter: string, invitee: string, nonce: string, expiry: string, };

/**
 * A follow (`social.md` 2 and 5.3, #1232): signed by the follower, kept with its signature by the service, so that it
 * can be checked and moved elsewhere later. `at` is the follow's time, within 5 minutes of the service's clock.
 */
export type Follow = { follower: string, followed: string, at: string, };

/**
 * A player as anyone sees them: the service's names and presence beside the indexer's chain facts. `look` the
 * saved avatar (a felt, decimal), `league` 0 Wood to 22 Grand Master; `last_seen` (seconds) is null for a player
 * who hides their presence (`services.md` 8.1). `GET /v1/players/{address}`.
 */
export type PublicProfile = { address: string, name: string | null, look: string | null, level: number, crowns: number, league: number, score: number, last_seen: number | null, };

/**
 * `GET /v1/players?q=&cursor=`: by name from the start of a word, whatever the case, or the one player of an
 * address; a `Page<PublicProfile>`. `GET /v1/me/suggestions` and `GET /v1/me/mutes` answer the same page.
 */
export type PlayerQuery = { q: string, cursor: string | null, };

/**
 * A player's place in the ranking (1 first, past the list too) and their profile.
 */
export type PlayerPlace = { place: number, profile: PublicProfile, };

/**
 * `GET /v1/ranking/players`: the first 100 players by crowns, then level, then ID (game-core's `rankPlayers`), and
 * the session's player's place (`me`, null for a guest).
 */
export type PlayerRanking = { players: Array<PublicProfile>, me: PlayerPlace | null, };

/**
 * A player on a follow list: since when (the follow, the later of a friendship's two, the block); `is_new` a
 * follower who came after `POST /v1/me/followers/seen`.
 */
export type FollowRow = { profile: PublicProfile, since: number, is_new: boolean, };

/**
 * `GET /v1/me/follows`: the player's own lists, online first then the latest seen; `blocked` the latest first.
 */
export type FollowLists = { friends: Array<FollowRow>, following: Array<FollowRow>, followers: Array<FollowRow>, new_followers: number, blocked: Array<FollowRow>, };

/**
 * `GET /v1/players/{address}/follow`: another player as `me` sees them; never says whether they block `me`.
 */
export type FollowStatus = { following: boolean, follows_you: boolean, friend: boolean, blocking: boolean, followers: number, followed: number, };

/**
 * `POST /v1/me/follow`: the follow, signed by the session's player (`follower`) with the session's key.
 */
export type FollowRequest = { follow: Follow, signature: Signature, };

/**
 * The player a write is about: `POST /v1/me/block`, `/unfollow`, `/remove-follower`, `/unblock`,
 * `/mute` and `/unmute`.
 */
export type TargetRequest = { target: string, };

/**
 * `PUT /v1/me/presence`, and `GET` the same: a hidden player is served as never online, to everyone.
 */
export type PresenceSetting = { hidden: boolean, };

export type ReportReason = "spam" | "scam" | "harassment" | "other";

/**
 * A message of an encrypted conversation as its reporter reveals it (`messaging-encryption.md` 8): its text and
 * its franking key (hexadecimal), checked by the service against the commitment its sender signed.
 */
export type RevealedMessage = { id: string, text: string, franking_key: string, };

/**
 * `POST /v1/reports`: a message and why; in a guild's or a private conversation, `revealed` holds it and the 5
 * before it, opened by the reporter (empty in the World, whose texts the service holds).
 */
export type ReportRequest = { conversation: string, message: string, reason: ReportReason, revealed: Array<RevealedMessage>, };

export type ChatKind = "world" | "guild" | "private";

/**
 * A private conversation's standing for `me` (game-core's `PrivateStanding`).
 */
export type PrivateStanding = "open" | "request" | "declined" | "none";

/**
 * A message's author as a conversation shows them; `guild_tag` null in no guild.
 */
export type ChatAuthor = { address: string, name: string | null, look: string | null, level: number, league: number, guild_tag: string | null, };

/**
 * A sealed message (`messaging-encryption.md` 5 and 6.5): the signed `Message` (its `sealed` the SHA-256 of the
 * nonce and the ciphertext), the answered message's id in clear, 24 bytes of nonce and 1,040 of ciphertext.
 */
export type SealedEnvelope = { message: Message, reply_to: string | null, nonce: string, ciphertext: string, signature: Signature, };

/**
 * What a message holds: the World's filtered text, or a sealed envelope its readers open.
 */
export type ChatBody = { "kind": "text", text: string, reply_to: string | null, } | { "kind": "sealed", envelope: SealedEnvelope, };

/**
 * One message as `me` is served it, oldest first in a page: `body` null once deleted; `may_delete` and
 * `may_report` by the service's rules for `me`.
 */
export type ChatRow = { id: string, conversation: string, author: ChatAuthor, at: number, body: ChatBody | null, may_delete: boolean, may_report: boolean, };

/**
 * A conversation as the Chat tab lists it: its guild's id, or the other player of a private one.
 */
export type ConversationSummary = { id: string, kind: ChatKind, guild: number | null, other: PublicProfile | null, last: ChatRow | null, unread: number, };

/**
 * `GET /v1/chat`: the World, the guild's, the open private conversations by their last message; the strangers'
 * requests, the latest first; the badge; whether `me` saw the encryption notice (`POST /v1/me/notice-seen`).
 */
export type ChatOverview = { conversations: Array<ConversationSummary>, requests: Array<ConversationSummary>, badge: number, notice_seen: boolean, };

/**
 * `GET /v1/conversations/{id}?before=`: the latest `chat_page_size` messages before the cursor, oldest first;
 * `before` the older page's cursor. `write_refusal` why `me` may not write here at all; `next_send_at` (seconds)
 * when the rate limits let `me` write. A conversation `me` may not read is `not-found`.
 */
export type ConversationPage = { conversation: ConversationSummary, messages: Array<ChatRow>, before: string | null, standing: PrivateStanding | null, awaits_reply: boolean, write_refusal: ErrorCode | null, next_send_at: number, };

/**
 * A conversation's head as a page gives it, without its messages (`ChatPageHead`): what a socket's event carries,
 * as the conversation stands after it.
 */
export type ChatHead = { conversation: ConversationSummary, standing: PrivateStanding | null, awaits_reply: boolean, write_refusal: ErrorCode | null, next_send_at: number, };

/**
 * `POST /v1/conversations/world`, answered with the `ChatRow` kept: the signed message, the text whose
 * `string_hash` is its `text_hash`, the signature.
 */
export type WorldPost = { message: WorldMessage, text: string, signature: Signature, };

/**
 * `POST /v1/conversations/{id}` for a guild's or a private conversation, answered with the `ChatRow` kept; a
 * first message to a stranger becomes their request.
 */
export type SealedPost = { envelope: SealedEnvelope, };

/**
 * `POST /v1/conversations/{id}/answer`, a private request's; `POST /v1/guilds/{id}/requests/{player}/answer`
 * and `POST /v1/me/invitations/{guild}/answer`, a guild's.
 */
export type AnswerRequest = { accept: boolean, };

/**
 * A messaging key bound to its account (`messaging-encryption.md` 3.1); `POST /v1/keys` publishes one,
 * `accepted_at` (seconds) is the service's when served.
 */
export type KeyBinding = { binding: MessagingKey, signature: Signature, accepted_at: number | null, };

/**
 * `GET /v1/keys/{address}`: the account's bindings, the latest version last.
 */
export type KeyBindings = { address: string, bindings: Array<KeyBinding>, };

/**
 * An epoch key wrapped for one member's messaging key version (`messaging-encryption.md` 2.3): HPKE's `enc` and
 * ciphertext.
 */
export type Wrap = { member: string, key_version: string, enc: string, ciphertext: string, };

/**
 * `POST /v1/guilds/{id}/epochs` (refused `epoch-taken` when another came first), and each item of
 * `GET /v1/guilds/{id}/epochs?from=`, a `Page<EpochRecord>`: the signed epoch, its wraps in the members' order.
 */
export type EpochRecord = { epoch: Epoch, wraps: Array<Wrap>, signature: Signature, };

/**
 * `POST /v1/guilds/{id}/requests`: the player's signed request and its message; one pending at a time,
 * `POST /v1/me/request/cancel` withdraws it.
 */
export type JoinRequestPost = { request: JoinRequest, message: string, signature: Signature, };

/**
 * A pending request as the ranks that answer it see it (`GET /v1/guilds/{id}/requests`, a `Page`), and as its
 * player does: the signed request an officer redeems with `Guild.accept_request`.
 */
export type GuildRequestRow = { applicant: PublicProfile, message: string, sent_at: number, request: JoinRequest, signature: Signature, };

/**
 * `POST /v1/guilds/{id}/invitations`: an officer's or the leader's signed invitation.
 */
export type InvitationPost = { invitation: Invitation, signature: Signature, };

/**
 * An open invitation: what its invitee redeems with `Guild.accept_invitation` (`GET /v1/me/invitations`), and
 * what the guild sent (`GET /v1/guilds/{id}/invitations`, the ranks that invite), each a `Page`.
 */
export type InvitationRow = { guild: number, inviter: PublicProfile, invitee: PublicProfile, sent_at: number, expires_at: number, invitation: Invitation, signature: Signature, };

/**
 * `GET /v1/guilds/{id}/description`; `PUT` writes it with an `AnnouncementPost` (the ranks with the settings'
 * right).
 */
export type GuildDescription = { text: string, edited_at: number | null, };

/**
 * An announcement, plain text, pinned at the top of the guild's page; `author_name` as when posted.
 */
export type Announcement = { id: number, author: string, author_name: string | null, text: string, at: number, edited_at: number | null, };

/**
 * `GET /v1/guilds/{id}/announcements`: the latest 20, newest first, for its members; `unread` `me`'s, until
 * `POST /v1/guilds/{id}/announcements/read`.
 */
export type Announcements = { announcements: Array<Announcement>, unread: number, };

/**
 * A guild text signed by its author (`social.md` 6.3): `POST /v1/guilds/{id}/announcements`, answered with the
 * `Announcement`, `PUT .../{n}` an edit by its author or the Leader, `POST .../{n}/delete` a deletion (`text` ""),
 * and `PUT /v1/guilds/{id}/description`. `message` is a `WorldMessage` whose `conversation` is
 * `guild:<id>:announcements` (`guild:<id>:description` for the description), `sender` the author, `text_hash`
 * the `string_hash` of `text`, `reply_to` the announcement's id for an edit or a deletion (0 otherwise), `at`
 * within 5 minutes of the service's clock, and `counter` rising for each author and guild. The service keeps the
 * text as signed: an announcement is trimmed before it is signed (spaces around it are refused).
 */
export type AnnouncementPost = { text: string, message: WorldMessage, signature: Signature, };

/**
 * `GET /v1/me/guild`: `me`'s guild state on the service's side: the pending request, the open invitations newest
 * first, the unread announcements, and the Guild tab's badge (for the ranks that answer, the requests too).
 */
export type MyGuild = { request: GuildRequestRow | null, invitations: Array<InvitationRow>, unread: number, badge: number, };

/**
 * `GET /v1/guilds/{id}` of the social service: the joined read of a guild's page, the client's one call. The
 * indexer's `GuildAnswer` as it served it (its envelope, the card, the members), then the service's parts as the
 * bearer (if any) may see them: the description; the announcements, for its members; the invitations sent, for
 * the ranks that invite; the pending requests, for the ranks that answer them; and `badge`, the viewer's Guild tab
 * badge as `MyGuild`'s when the page is their guild's (0 otherwise).
 */
export type GuildPage = { description: GuildDescription, announcements: Announcements | null, invitations: Array<InvitationRow> | null, requests: Array<GuildRequestRow> | null, badge: number, guild: GuildRow, members: Array<GuildMemberRow>, version: 1, status: OkStatus, head: ApiHead, behind: number, };
