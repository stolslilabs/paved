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
 * `arena`, `vault` and `avatar` are absent for a deployment without them.
 */
export type HeadContracts = { challenge: string, account: string, missions: string, economy: string, collection: string | null, arena?: string, vault?: string, avatar?: string, };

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
 * A refusal's stable code (`services.md` 5): game-core's refusals (`ChatRefusal`, `FollowRefusal`, `BlockRefusal`,
 * `GuildRefusal`, the sources' `unknown-player`), then the service's own. A code is never renamed, only added.
 */
export type ErrorCode = "empty" | "too-long" | "level-low" | "too-fast" | "per-minute" | "repeat" | "not-in-guild" | "not-yours" | "blocking" | "blocked" | "declined" | "not-author" | "rank-not-above" | "deleted" | "self" | "reported-already" | "reason" | "not-a-request" | "not-found" | "limit" | "unknown-player" | "in-guild" | "member-already" | "name-length" | "name-chars" | "name-taken" | "description-length" | "emblem" | "join-type" | "requirements" | "full" | "crowns-low" | "open" | "by-request" | "invite-only" | "request-pending" | "no-request" | "message-length" | "rank" | "kick-cooldown" | "reason-length" | "top-rank" | "bottom-rank" | "leader-must-transfer" | "announcement-empty" | "announcement-length" | "invited-already" | "invite-expired" | "unauthenticated" | "chain-behind" | "chain-unavailable" | "invalid" | "rate-limited";

/**
 * Every refusal of the social service (a 4xx or 5xx, and the socket's `error` frame): `code` is stable, `detail`
 * is for a human and never parsed.
 */
export type SocialError = { code: ErrorCode, detail: string, };

/**
 * A Stark ECDSA signature, as starknet.js's `{r, s}`.
 */
export type Signature = { r: string, s: string, };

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
 * `GET /v1/login`: the challenge to sign under `'Paved Social'` on `chain_id`.
 */
export type LoginChallenge = { chain_id: string, challenge: Login, };

/**
 * `POST /v1/login`: `public_key` only for an account not deployed yet (`social.md` 5.3), checked against the
 * counterfactual address.
 */
export type LoginRequest = { account: string, challenge: Login, signature: Signature, public_key?: string, };

/**
 * The answer to a login: the bearer token, and its expiry (seconds), renewed while it is used.
 */
export type Session = { token: string, expires_at: number, };

/**
 * The lowest guild rank (0 Recruit to 4 Leader) each right needs (game-core's `GUILD_RIGHTS`).
 */
export type GuildRights = { invite: number, answer: number, post: number, kick: number, promote: number, settings: number, };

/**
 * `GET /v1/config`: the figures a client draws with (`services.md` 5); lengths in characters, times in seconds;
 * a client reloads the word list when `word_list_version` changes.
 */
export type SocialConfig = { chat_message_max: number, chat_world_min_level: number, chat_world_interval_s: number, chat_world_per_minute: number, chat_interval_s: number, chat_page_size: number, follow_limit: number, guild_max_members: number, guild_name_min: number, guild_name_max: number, guild_description_max: number, guild_announcement_max: number, guild_request_message_max: number, guild_kick_reason_max: number, guild_kick_cooldown_s: number, guild_rights: GuildRights, online_window_s: number, word_list_version: number, };

/**
 * `POST /v1/world`: the signed message, the text whose `string_hash` is its `text_hash`, the signature.
 */
export type WorldPost = { message: WorldMessage, text: string, signature: Signature, };

/**
 * A World message as served: `text` filtered, `null` once deleted; `reply_to` the answered message's id.
 */
export type WorldRow = { id: string, sender: string, text: string | null, reply_to: string | null, at: number, };

/**
 * A page of a list, the latest first: `next` is the cursor of the older ones, null at the end.
 */
export type Page<T> = { items: Array<T>, next: string | null, };

/**
 * A frame the client sends on the socket; `auth` first, with the session's token.
 */
export type ClientFrame = { "type": "auth", token: string, } | { "type": "subscribe", conversation: string, } | { "type": "unsubscribe", conversation: string, };

/**
 * A frame the service sends on the socket.
 */
export type ServerFrame = { "type": "message", conversation: string, message: WorldRow, } | { "type": "deleted", conversation: string, id: string, } | { "type": "error", error: SocialError, };
