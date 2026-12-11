//! The indexer's answers, `GET /v1/...` (`services.md` 8.2), field for field those of `packages/indexer/src/api.ts`
//! (its field notes are there until I5, #1227, removes it). Every 200 answer is its rows flattened beside the `Envelope`.
//! Addresses are `0x` and 64 hex digits as the indexer pads them; USDC and PAVED amounts are decimal strings.

wire! {
    /// The block every answer is read at.
    pub struct ApiHead { pub number: u64, pub hash: String, pub timestamp: u64 }

    #[serde(rename_all = "lowercase")]
    pub enum IndexerState { Loading, Ok, Rewinding, Halted }

    /// The non-`ok` states, the `status` of a 503.
    #[serde(rename_all = "lowercase")]
    pub enum Unavailable { Loading, Rewinding, Halted }

    #[serde(rename_all = "lowercase")]
    pub enum OkStatus { Ok }

    #[serde(rename_all = "lowercase")]
    pub enum ErrorStatus { Error }

    #[serde(rename_all = "lowercase")]
    pub enum GameContract { Challenge }

    /// Every 200 answer carries these, then the rows of its route; `behind`: blocks between the served block and the tip.
    pub struct Envelope {
        #[cfg_attr(feature = "ts", ts(type = "1"))]
        pub version: u8,
        pub status: OkStatus,
        pub head: ApiHead,
        pub behind: u64,
    }

    /// A 4xx or 500 answer.
    pub struct ErrorAnswer {
        #[cfg_attr(feature = "ts", ts(type = "1"))]
        pub version: u8,
        pub status: ErrorStatus,
        pub error: String,
        pub state: IndexerState,
        pub head: Option<ApiHead>,
    }

    /// A 503 answer: the indexer is not `ok`.
    pub struct UnavailableAnswer {
        #[cfg_attr(feature = "ts", ts(type = "1"))]
        pub version: u8,
        pub status: Unavailable,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub reason: Option<String>,
        pub head: Option<ApiHead>,
    }

    /// `arena`, `vault`, `avatar`, `guild`, `matchmaker`, `village`, `trial`, `tournament`, `voyage`, `masterpiece` and
    /// `colossus` are absent for a deployment without them.
    pub struct HeadContracts {
        pub challenge: String,
        pub account: String,
        pub missions: String,
        pub economy: String,
        pub collection: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub arena: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub vault: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub avatar: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub guild: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub matchmaker: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub village: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub trial: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub tournament: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub voyage: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub masterpiece: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub colossus: Option<String>,
    }

    pub struct HeadChecks { pub definitions_excluded: u64 }

    /// `GET /v1/head`.
    pub struct HeadAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub state: OkStatus,
        pub chain_id: String,
        pub from_block: u64,
        pub contracts: HeadContracts,
        pub checks: HeadChecks,
    }

    pub struct TournamentSummary {
        pub id: u64,
        pub start_time: u64,
        pub end_time: u64,
        pub games_spawned: u64,
        pub players: u64,
        pub best_score: u64,
    }

    /// `GET /v1/tournaments`: `next` is the next page's `before`.
    pub struct TournamentsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub tournaments: Vec<TournamentSummary>,
        pub next: Option<u64>,
    }

    pub struct TournamentDetail {
        #[serde(flatten)] pub summary: TournamentSummary,
        pub games_finished: u64,
    }

    /// A UTC day of Economy; `mean` to `closed_at` are null until `DayClosed`.
    pub struct DayEconomy {
        pub games_purchased: u64,
        pub games_recorded: u64,
        pub games_settled: u64,
        pub unsettled: Vec<u64>,
        pub unsettled_count: u64,
        pub rewards: String,
        pub closed: bool,
        pub mean: Option<u64>,
        pub weight: Option<u64>,
        pub prior: Option<u64>,
        pub ema_after: Option<u64>,
        pub closed_at: Option<u64>,
    }

    /// `GET /v1/tournaments/{day}`.
    pub struct TournamentAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub tournament: TournamentDetail,
        pub economy: DayEconomy,
    }

    /// `name` is the cached Cartridge username, display only.
    pub struct LeaderboardEntry {
        pub rank: u64,
        pub player_id: String,
        pub best_score: u64,
        pub best_game_id: u64,
        pub games_played: u64,
        pub games_finished: u64,
        pub finished_at: u64,
        pub free: bool,
        pub name: Option<String>,
    }

    /// `GET /v1/tournaments/{day}/leaderboard`: `next_offset` is the next page's `offset`.
    pub struct LeaderboardAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub tournament_id: u64,
        pub start_time: u64,
        pub end_time: u64,
        pub total: u64,
        pub entries: Vec<LeaderboardEntry>,
        pub next_offset: Option<u64>,
    }

    pub struct PlayerInfo { pub player_id: String, pub name: Option<String>, pub created: u64 }

    pub struct PlayerStats {
        pub challenge_games: u64,
        pub challenge_finished: u64,
        pub best_score: u64,
        pub paid_games: u64,
        pub settled_games: u64,
        pub rewards: String,
    }

    pub struct UnsettledGame { pub game_id: u64, pub day: u64, pub expired: bool }

    /// `GET /v1/players/{id}`: every field null for a player the indexer does not know.
    pub struct PlayerAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player: Option<PlayerInfo>,
        pub stats: Option<PlayerStats>,
        pub unsettled: Option<Vec<UnsettledGame>>,
        pub unsettled_count: Option<u64>,
    }

    /// `score`, `counted_day_id` and `end_time` are null while the game runs.
    pub struct GameRow {
        pub contract: GameContract,
        pub game_id: u64,
        pub player_id: String,
        pub mode: u64,
        pub start_time: u64,
        pub day_id: u64,
        pub over: bool,
        pub score: Option<u64>,
        pub counted_day_id: Option<u64>,
        pub end_time: Option<u64>,
        pub economy: Option<GameEconomy>,
        pub token_id: Option<u64>,
        pub free: bool,
    }

    /// A bought game's terms; `threshold` and `reward` are null until settled.
    pub struct GameEconomy {
        pub day: u64,
        pub stake: u64,
        pub price: String,
        pub referrer: Option<String>,
        pub referral: String,
        pub burned: String,
        pub factor: u64,
        pub reference: String,
        pub purchased_at: u64,
        pub recorded: bool,
        pub expired: bool,
        pub settled: bool,
        pub threshold: Option<u64>,
        pub reward: Option<String>,
    }

    /// `GET /v1/players/{id}/games`: `next` is `<start_time>:<contract>:<game_id>`.
    pub struct PlayerGamesAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub games: Vec<GameRow>,
        pub next: Option<String>,
    }

    /// `GET /v1/games/{contract}/{id}`.
    pub struct GameAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub game: GameRow,
    }

    /// `GET /v1/players/{id}/tournaments/{day}`.
    pub struct EntryAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub tournament_id: u64,
        pub entry: Option<LeaderboardEntry>,
    }

    pub struct TaskTarget { pub task_id: u64, pub total: u64 }

    #[serde(rename_all = "lowercase")]
    pub enum CobblesKind { Daily, Weekly }

    pub struct QuestDefinition {
        pub quest_id: u64,
        pub start_time: u64,
        pub end_time: u64,
        pub duration: u64,
        pub interval: u64,
        pub tasks: Vec<TaskTarget>,
        pub conditions: Vec<u64>,
        pub defined_at: u64,
        pub retired: bool,
        pub retired_at: Option<u64>,
        pub cobbles: u64,
        pub cobbles_kind: Option<CobblesKind>,
    }

    pub struct AchievementDefinition {
        pub achievement_id: u64,
        pub start_time: u64,
        pub end_time: u64,
        pub tasks: Vec<TaskTarget>,
        pub points: u64,
        pub defined_at: u64,
        pub retired: bool,
        pub retired_at: Option<u64>,
        pub cobbles: u64,
    }

    /// `GET /v1/definitions`.
    pub struct DefinitionsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub quests: Vec<QuestDefinition>,
        pub achievements: Vec<AchievementDefinition>,
    }

    pub struct TaskProgress {
        #[serde(flatten)] pub target: TaskTarget,
        pub count: u64,
    }

    pub struct PlayerQuest {
        pub quest_id: u64,
        pub interval_id: u64,
        pub tasks: Vec<TaskProgress>,
        pub completed: bool,
        pub completed_at: Option<u64>,
        pub retired: bool,
    }

    /// `GET /v1/players/{id}/quests`.
    pub struct PlayerQuestsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub day: u64,
        pub start_time: u64,
        pub end_time: u64,
        pub quests: Vec<PlayerQuest>,
    }

    pub struct PlayerAchievement {
        pub achievement_id: u64,
        pub points: u64,
        pub tasks: Vec<TaskProgress>,
        pub completed: bool,
        pub completed_at: Option<u64>,
        pub retired: bool,
    }

    /// `GET /v1/players/{id}/achievements`.
    pub struct PlayerAchievementsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub points: u64,
        pub achievements: Vec<PlayerAchievement>,
    }

    /// `GET /v1/players/{id}/cobbles`.
    pub struct PlayerCobblesAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub cobbles: u64,
        pub credits: u64,
        pub credits_claimed: u64,
        pub credits_spent: u64,
        pub achievements_claimed: Vec<u64>,
        pub skins_bought: u64,
        pub skins_spent: u64,
        pub xp: u64,
        pub level: u64,
    }

    pub struct Pack { pub pack_id: u64, pub cobbles: u64, pub price: String, pub active: bool }

    /// `GET /v1/packs`.
    pub struct PacksAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub packs: Vec<Pack>,
    }

    pub struct PackPurchase {
        pub pack_id: u64,
        pub cobbles: u64,
        pub price: String,
        pub balance: u64,
        pub referrer: Option<String>,
        pub referral: String,
        pub block: u64,
        pub tx: u64,
        pub idx: u64,
        pub purchased_at: u64,
    }

    /// `GET /v1/players/{id}/packs`: `next` is `<block>:<tx>:<idx>`.
    pub struct PlayerPacksAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub purchases: Vec<PackPurchase>,
        pub next: Option<String>,
    }

    pub struct SkinPrice { pub theme: u64, pub plan: u64, pub cobbles: u64 }

    /// `GET /v1/skins`.
    pub struct SkinsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub theme: Option<u64>,
        pub prices: Vec<SkinPrice>,
    }

    pub struct OwnedSkins { pub theme: u64, pub plans: Vec<u64> }

    /// `GET /v1/players/{id}/skins`.
    pub struct PlayerSkinsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub owned: Vec<OwnedSkins>,
        pub active: Vec<u64>,
    }

    pub struct ReferralTotal { pub count: u64, pub total: String }

    /// `GET /v1/players/{id}/referrals`.
    pub struct PlayerReferralsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub total: String,
        pub games: ReferralTotal,
        pub packs: ReferralTotal,
    }

    pub struct PvpAttack {
        pub attacker: String,
        pub id: u64,
        pub defender: String,
        pub npc: bool,
        pub target: u64,
        pub tiles: u64,
        pub score: u64,
        pub stars: u64,
        pub surrendered: bool,
        pub gained: u64,
        pub lost: u64,
        pub opened_at: u64,
        pub finished_at: u64,
    }

    #[serde(rename_all = "lowercase")]
    pub enum AttackSide { Attacker, Defender }

    /// `GET /v1/players/{id}/attacks` and `/defences`.
    pub struct PlayerAttacksAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub side: AttackSide,
        pub attacks: Vec<PvpAttack>,
    }

    /// `GET /v1/players/{id}/attacks/{n}`.
    pub struct PlayerAttackAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub attack: PvpAttack,
    }

    #[serde(rename_all = "lowercase")]
    pub enum CobbleClaimKind { Quest, Achievement }

    pub struct CobbleClaim { pub kind: CobbleClaimKind, pub id: u64, pub period: u64, pub cobbles: u64, pub claimed_at: u64 }

    pub struct CreditClaim { pub kind: CobblesKind, pub period: u64, pub claimed_at: u64 }

    /// `GET /v1/players/{id}/claims`.
    pub struct PlayerClaimsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub day: u64,
        pub week: Option<u64>,
        pub claims: Vec<CobbleClaim>,
        pub credits: Vec<CreditClaim>,
    }

    #[serde(rename_all = "lowercase")]
    pub enum VaultClaimKind { Claim, Collect }

    pub struct VaultClaim {
        pub kind: VaultClaimKind,
        pub amount: String,
        pub recipient: Option<String>,
        pub block: u64,
        pub tx: u64,
        pub idx: u64,
        pub transaction_hash: String,
        pub claimed_at: u64,
    }

    /// `GET /v1/players/{id}/vault/claims`: `next` is `<block>:<tx>:<idx>`.
    pub struct PlayerVaultClaimsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub claimed: String,
        pub count: u64,
        pub collected: String,
        pub collected_count: u64,
        pub claims: Vec<VaultClaim>,
        pub next: Option<String>,
    }

    #[serde(rename_all = "lowercase")]
    pub enum NameSource { Chain, Cartridge }

    /// `GET /v1/names/{name}`: `player_id` and `source` are null for nobody known.
    pub struct NameHolderAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub name: String,
        pub player_id: Option<String>,
        pub source: Option<NameSource>,
    }

    /// A village's founding (#1228): its starter layout (0 to 63), its block and time.
    pub struct EstateFounding { pub starter: u64, pub block: u64, pub time: u64 }

    /// The copies of a plan in the inventory, 1 to 4,095.
    pub struct InventoryCount { pub plan: u64, pub count: u64 }

    /// `GET /v1/players/{id}/estate` (#1228, Rust indexer only): `Account.estate`'s answer, `level` 0, `slots` 0 and
    /// `bought` 0 before the founding; `bought` the layout slots open, bit `i` slot `i`; `inventory` by plan, none at 0.
    pub struct PlayerEstateAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub founded: Option<EstateFounding>,
        pub level: u64,
        pub slots: u64,
        pub bought: u64,
        pub inventory: Vec<InventoryCount>,
    }

    /// A pending chest (#1228): `rank` 1 basic, 2 rare, 3 epic; `league` the holder's when granted (0 to 22); `origin` 0 PvP,
    /// 1 Story; its grant's block and time.
    pub struct PendingChest { pub rank: u64, pub league: u64, pub origin: u64, pub block: u64, pub time: u64 }

    /// The open chest: the plans it shows (`rank` of them, one to claim), the Cobbles it credited, its opening's block and
    /// time.
    pub struct OpenChest { pub rank: u64, pub origin: u64, pub plans: Vec<u64>, pub cobbles: u64, pub block: u64, pub time: u64 }

    /// `GET /v1/players/{id}/chests` (#1228, Rust indexer only): `Account.chests` at the served block (`today` the PvP
    /// chests granted on its day, `opened` the chests opened, `pending` oldest first, `open` or null) and the count of
    /// chests dropped.
    pub struct PlayerChestsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub today: u64,
        pub opened: u64,
        pub pending: Vec<PendingChest>,
        pub open: Option<OpenChest>,
        pub dropped: u64,
    }

    /// A purchase of the daily shop: its offer's slot (0 to 2), the plan, its price in Cobbles, its block and time.
    pub struct ShopPurchase { pub slot: u64, pub plan: u64, pub price: u64, pub block: u64, pub time: u64 }

    /// `GET /v1/players/{id}/shop?day` (#1228, Rust indexer only): the player's purchases of `day` (today's by default) by
    /// slot, and their bitmap `bought` (bit `i` slot `i`), at the served block.
    pub struct PlayerShopAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub day: u64,
        pub bought: u64,
        pub purchases: Vec<ShopPurchase>,
    }

    /// The layout saved last in a slot, as `Village.layout` gives it (its tiles' count, the Town Hall's slots when it
    /// was saved, its score, its tiles `packed` as sent, `village/packing.cairo`), its block and time.
    pub struct VillageLayout {
        pub slot: u64,
        pub tiles: u64,
        pub slots: u64,
        pub score: u64,
        pub packed: Vec<String>,
        pub block: u64,
        pub time: u64,
    }

    /// `GET /v1/players/{id}/village` (#1228, Rust indexer only): the active slot (the layout attackers face; 0 until
    /// an activation) and the slots with a layout saved, by slot, at the served block.
    pub struct PlayerVillageAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub active: u64,
        pub layouts: Vec<VillageLayout>,
    }

    /// A player's last attack as `Arena.attack` gives it (#1228, Rust indexer only): `status` 1 open, 2 finished, 3
    /// surrendered, 4 skipped; `target` the snapshot's score (the stars' 100 %), `size` the deck's tiles, `played` the moves
    /// so far, `score` the running score (the final one once ended), `started_at` the start's time. `game` is the engine's
    /// game of its moves: null while open (no event carries it before the end), 0 when skipped.
    pub struct ArenaAttack {
        pub id: u64,
        pub status: u64,
        pub defender: String,
        pub npc: bool,
        pub target: u64,
        pub game: Option<u64>,
        pub size: u64,
        pub played: u64,
        pub started_at: u64,
        pub score: u64,
        pub stars: u64,
    }

    /// `GET /v1/players/{id}/attack` (#1228, Rust indexer only): the player's last attack at the served block, null
    /// before any.
    pub struct PlayerArenaAttackAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub attack: Option<ArenaAttack>,
    }

    /// A move of an attack (`AttackPlayed`): `index` from 0, the tile's `plan`, discarded (orientation and cell 0) or
    /// built turned to `orientation` (1 North to 4 West) at `(x, y)` on the engine's board, the running score after it,
    /// its block and time.
    pub struct AttackMove {
        pub index: u64,
        pub plan: u64,
        pub discard: bool,
        pub orientation: u64,
        pub x: u64,
        pub y: u64,
        pub score: u64,
        pub block: u64,
        pub time: u64,
    }

    /// `GET /v1/players/{id}/attacks/{n}/moves` (#1228, Rust indexer only): the replay of the player's attack `n`, open
    /// or ended, its moves in order at the served block; `game` null while open. 404 for an attack unknown or skipped.
    pub struct AttackMovesAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub attacker: String,
        pub id: u64,
        pub defender: String,
        pub game: Option<u64>,
        pub moves: Vec<AttackMove>,
    }

    /// A player of the ranking by crowns (#1228, Rust indexer only): `place` from 1, the count `Matchmaker` keeps for
    /// them (`crowns_of`), `name` on chain, else the cached Cartridge username (display only). Ties: who reached the
    /// count first in the chain's order stands first.
    pub struct RankingEntry {
        pub place: u64,
        pub player_id: String,
        pub crowns: u64,
        pub name: Option<String>,
    }

    /// `GET /v1/ranking/players?limit&offset` (#1228, Rust indexer only): a page of the players by crowns (no NPC), the
    /// players ranked; `next_offset` is the next page's `offset`.
    pub struct RankingPageAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub total: u64,
        pub entries: Vec<RankingEntry>,
        pub next_offset: Option<u64>,
    }

    /// `GET /v1/ranking/players/{id}` (#1228, Rust indexer only): the player's place, null without crowns at the served
    /// block, and the players ranked.
    pub struct RankingPlaceAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub entry: Option<RankingEntry>,
        pub total: u64,
    }

    /// `GET /v1/ranking/among?players=` (#1228, Rust indexer only): the listed players (comma-separated, at most 501:
    /// the follows' cap and the viewer) that have crowns, ranked among themselves (`place` in the list).
    pub struct RankingAmongAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub entries: Vec<RankingEntry>,
    }

    /// A structure type that scores, as the profile's Stats name it (`Scored`'s category: 3, 2, 1, 5).
    pub enum StructureCategory { City, Road, Forest, Wonder }

    /// A structure type's figures over a span (#1228, Rust indexer only): the points its closings scored, the best
    /// closing's points, the structures closed.
    pub struct StructureRecord { pub category: StructureCategory, pub points: u64, pub best: u64, pub closed: u64 }

    /// A player's figures over all time: the same three in all, then per structure type (City, Road, Forest, Wonder).
    pub struct RecordSpan { pub points: u64, pub best: u64, pub closed: u64, pub structures: Vec<StructureRecord> }

    /// A player's figures over a season of the Matchmaker's clock (0: before season 1, or no clock).
    pub struct SeasonRecord {
        pub season: u64,
        pub points: u64,
        pub best: u64,
        pub closed: u64,
        pub structures: Vec<StructureRecord>,
    }

    /// A season of the Hall of Fame: the crowns `Matchmaker.league` gave at its last second (the season under way's so
    /// far) and their league (0 Unranked to 22 Grand Master).
    pub struct SeasonStanding { pub season: u64, pub league: u64, pub crowns: u64 }

    /// `GET /v1/players/{id}/records` (#1228, Rust indexer only): the profile's Stats from the structures the player's
    /// Challenge games closed (`season` the one under way; `seasons` those with a closing, in order) and its Hall of Fame
    /// (each season from 1 since the player's first count).
    pub struct PlayerRecordsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub season: u64,
        pub seasons: Vec<SeasonRecord>,
        pub all_time: RecordSpan,
        pub hall_of_fame: Vec<SeasonStanding>,
    }

    /// A live guild at the served block (#1230, Rust indexer only), as `Guild.guild` and its creation's event give it: the
    /// settings in force (`join_type` 1 Open, 2 By request, 3 Invite only; `emblem` its four bytes), the leader (the member
    /// of rank 4), the member count and the creation time.
    pub struct GuildRow {
        pub guild_id: u64, pub name: String, pub emblem: u64, pub join_type: u64, pub min_level: u64, pub min_crowns: u64,
        pub leader: String, pub members: u64, pub created_at: u64,
    }

    /// A member: `rank` 0 Recruit to 4 Leader, `joined_at` their joining time (seconds).
    pub struct GuildMemberRow { pub player_id: String, pub rank: u64, pub joined_at: u64 }

    /// `GET /v1/guilds/{id}`: the members by rank, then the earliest joined first; 404 for no live guild.
    pub struct GuildAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub guild: GuildRow,
        pub members: Vec<GuildMemberRow>,
    }

    #[serde(rename_all = "snake_case")]
    pub enum GuildLogKind {
        Created, Settings, Disbanded, Joined, Left, Kicked, Promoted, Demoted, Leader, RotationClaimed, RotationCancelled,
    }

    /// A line of a guild's log, one of Guild's events: `actor` who did it (joined, left: the player; leader: the one
    /// before), `target` on whom (joined: who let them in; kicked, promoted, demoted; leader: the new one; a rotation's
    /// heir); `rank` a promotion's or demotion's new rank; `detail` a join's way (1 open, 2 request, 3 invitation) or a
    /// leader change's cause (1 transfer, 2 rotation).
    pub struct GuildLogRow {
        pub kind: GuildLogKind, pub at: u64, pub block: u64, pub actor: Option<String>, pub target: Option<String>,
        pub rank: Option<u64>, pub detail: Option<u64>,
    }

    /// `GET /v1/guilds/{id}/log`: the latest 100 lines, oldest first; 404 for a guild not created.
    pub struct GuildLogAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub guild_id: u64,
        pub log: Vec<GuildLogRow>,
    }

    /// A player's membership: their guild's name and emblem, their rank and joining time, the block of its last change.
    pub struct Membership {
        pub guild_id: u64, pub name: String, pub emblem: u64, pub rank: u64, pub joined_at: u64, pub since_block: u64,
    }

    /// `GET /v1/players/{id}/guild`: `membership` null in no guild. The head is the block the social service authorises a
    /// write against.
    pub struct PlayerGuildAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub membership: Option<Membership>,
    }

    /// A guild as the search, the suggestions and the ranking list it (#1230, part 2): its settings in force, its member
    /// count, `score` the sum of its members' crowns at the served time, `active` its Guild events of the last week.
    pub struct GuildListingRow {
        pub guild_id: u64, pub name: String, pub emblem: u64, pub join_type: u64, pub min_level: u64, pub min_crowns: u64,
        pub members: u64, pub score: u64, pub active: u64,
    }

    /// `GET /v1/guilds?q=&join_type=&meets=&min_members=&max_members=`: by tag (`#` and its digits), the one guild; by
    /// name, from a word's start whatever the case, those it starts first, then by ID; an empty query, every guild by
    /// the ranking's order. Then the filters (`meets`: a player whose level and crowns meet the requirements), at most 30.
    pub struct GuildSearchAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub guilds: Vec<GuildListingRow>,
    }

    /// `GET /v1/guilds/suggestions?player=`: the guilds the player may apply to (not theirs, not Invite only, not full,
    /// the requirements met), the most active first, then by score, then the lowest ID; at most 30.
    pub struct GuildSuggestionsAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub guilds: Vec<GuildListingRow>,
    }

    /// `GET /v1/guilds/ranking`: the first 30 guilds by score, then by members, then the lowest ID.
    pub struct GuildRankingAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub guilds: Vec<GuildListingRow>,
    }

    /// `GET /v1/guilds/{id}/place`: the guild's place in the whole ranking (1 first), past its 30; 404 for no live guild.
    pub struct GuildPlaceAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub place: u64,
        pub guild: GuildListingRow,
    }

    /// A key an account had (#1230, part 3): OpenZeppelin's account's public key, added at `added_block` (its
    /// initialisation or a `set_public_key`) and removed at `removed_block` (null: still its key at the served block).
    pub struct AccountKey { pub key: String, pub added_block: u64, pub removed_block: Option<u64> }

    /// `GET /v1/accounts/{address}/keys`: the account's keys at the served block in the order added, `current` the one in
    /// force (null and no keys for an account with no key event, as one not deployed yet). The head is the block the
    /// social service checks a session's key against.
    pub struct AccountKeysAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub account: String,
        pub current: Option<String>,
        pub keys: Vec<AccountKey>,
    }

    /// A seeded game's end (#1229, Rust indexer only): its score, `recorded` when it ended before its context's end (a
    /// late game ranks nowhere), its time.
    pub struct TrialGameEnd { pub score: u64, pub recorded: bool, pub ended_at: u64 }

    /// `GET /v1/trial/games/{id}` (#1229, Rust indexer only): a game of `Trial` at the served block, its player, its
    /// context (`kind` 1 the Puzzle, 2 the Joust, 3 the Tournament; `period` the Puzzle's day; `round`), its context's deck
    /// seed, its start and its end (null while open). 404 for a game unknown there.
    pub struct TrialGameAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub game_id: u64,
        pub player_id: String,
        pub kind: u64,
        pub period: u64,
        pub round: u64,
        pub deck_seed: String,
        pub started_at: u64,
        pub end: Option<TrialGameEnd>,
    }

    /// A prize claimed from `Trial` (`PuzzlePrizeClaimed`): the kind and period won, the Cobbles, the claim's block and time.
    pub struct TrialPrize { pub kind: u64, pub period: u64, pub cobbles: u64, pub block: u64, pub time: u64 }

    /// `GET /v1/players/{id}/trial/prizes` (#1229, Rust indexer only): the prizes the player claimed, the newest first.
    pub struct PlayerTrialPrizesAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub prizes: Vec<TrialPrize>,
    }

    /// A player of a Puzzle day's ranking (#1229, Rust indexer only): their place (1 first), their best score of the day.
    pub struct PuzzleEntry { pub place: u64, pub player_id: String, pub name: Option<String>, pub score: u64 }

    /// The viewer's place and best score of a Puzzle day.
    pub struct PuzzlePlace { pub place: u64, pub score: u64 }

    /// `GET /v1/puzzle/standing?day&viewer&limit&offset` (#1229, Rust indexer only): a Puzzle day's ranking at the served
    /// block (`day` absent: the served block's), each player's best by score, then the earlier time, then the completion
    /// order (`comparePuzzle`, the contract's `leader`). `seed` is the day's deck seed, null before its first start;
    /// `ends_at` its end, after which nothing ranks; `players` every player with a result; `me` the viewer's place.
    pub struct PuzzleStandingAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub day: u64,
        pub ends_at: u64,
        pub seed: Option<String>,
        pub entries: Vec<PuzzleEntry>,
        pub players: u64,
        pub me: Option<PuzzlePlace>,
        pub next_offset: Option<u64>,
    }

    /// `GET /v1/puzzle/games/{id}` (#1229, Rust indexer only): a finished Puzzle game's effect on its player's day, their
    /// best and place before and after it (null: no result then), the day's players after it; `late`, it ended past its
    /// day and ranks nowhere. 404 for a game unknown, open, of another kind, or of a day pruned to its final ranking.
    pub struct PuzzleResultAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub game_id: u64,
        pub player_id: String,
        pub day: u64,
        pub score: u64,
        pub best_before: Option<u64>,
        pub best_after: Option<u64>,
        pub place_before: Option<u64>,
        pub place_after: Option<u64>,
        pub players: u64,
        pub late: bool,
    }

    /// A Puzzle day the player won: ended at the served block, first of its final ranking (the claim's winner).
    pub struct PuzzlePrize { pub day: u64, pub score: u64, pub players: u64, pub top: Vec<PuzzleEntry>, pub claimed: bool }

    /// `GET /v1/players/{id}/puzzle/prizes` (#1229, Rust indexer only): the days the player won, the newest first, each
    /// with its first ten (`PUZZLE_PRIZE_TOP`) and whether its Cobbles were claimed.
    pub struct PlayerPuzzlePrizesAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub player_id: String,
        pub prizes: Vec<PuzzlePrize>,
    }

    /// A game of the weekly Tournament (#1194; #1229, Rust indexer only): its round, its side of the round (the seat's
    /// bits above the round's), its player, its id, and its score and end time once `Trial` recorded it (null: open, or
    /// unfinished at the round's end, which counts as 0 after every finished game).
    pub struct KnockoutGame {
        pub round: u64,
        pub side: u64,
        pub player_id: String,
        pub name: Option<String>,
        pub game_id: u64,
        pub score: Option<u64>,
        pub time: Option<u64>,
    }

    /// One round of a player's run: `bye` when the other half of their match was left empty by the draw (the round is
    /// skipped); else their game and the other half's (null: not entered), and whether theirs goes through as the games
    /// stand (the contract's `beats`: the higher score, then the earlier time, then the lower side; no game loses). The
    /// round's day, the calendar's, decides.
    pub struct KnockoutStep {
        pub round: u64,
        pub bye: bool,
        pub own: Option<KnockoutGame>,
        pub theirs: Option<KnockoutGame>,
        pub leads: bool,
    }

    /// Where a player plays a week, from its draw: the group played in (`into`, the lowest of the groups carried into
    /// it), the bracket (0 first) and the seat (0 to 63), the bracket's players, the block's brackets and players.
    pub struct KnockoutSeat { pub into: u64, pub bracket: u64, pub seat: u64, pub size: u64, pub brackets: u64, pub players: u64 }

    /// A run claimed (`TournamentClaimed`): the last round reached, whether the bracket was won, the Cobbles, the block.
    pub struct KnockoutClaim { pub reached: u64, pub champion: bool, pub cobbles: u64, pub block: u64 }

    /// A player's run of a week: the group they registered in (0 Wood to 8) and their index there, their seat (null
    /// before the draw), their rounds from the first to the first they do not lead (or the last), their claim.
    pub struct KnockoutRun {
        pub player_id: String,
        pub group: u64,
        pub index: u64,
        pub seat: Option<KnockoutSeat>,
        pub steps: Vec<KnockoutStep>,
        pub claim: Option<KnockoutClaim>,
    }

    /// `GET /v1/tournament/weeks/{week}?viewer` (#1229, Rust indexer only): the weekly Tournament's week at the served
    /// block: each group's registrations (nine, Wood first), whether it is drawn, the viewer's run (null: no viewer, or
    /// not registered).
    pub struct KnockoutWeekAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub groups: Vec<u64>,
        pub drawn: bool,
        pub run: Option<KnockoutRun>,
    }

    /// A player of a bracket, at their seat.
    pub struct KnockoutEntrant { pub seat: u64, pub player_id: String, pub name: Option<String> }

    /// `GET /v1/tournament/weeks/{week}/brackets/{into}/{bracket}` (#1229, Rust indexer only): a bracket of a week's
    /// draw, its players by seat and every game entered in it, by round then side. 404 for a bracket not drawn.
    pub struct KnockoutBracketAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub into: u64,
        pub bracket: u64,
        pub entrants: Vec<KnockoutEntrant>,
        pub games: Vec<KnockoutGame>,
    }

    /// A jouster of a side's top ten (#1196; #1229, Rust indexer only): their number in the guild's week, their best
    /// and their games entered.
    pub struct JoustJouster { pub player_id: String, pub name: Option<String>, pub member: u64, pub best: u64, pub games: u64 }

    /// A guild's joust settled (`JoustSettled`): its outcome (1 a win, 2 a loss, 3 a draw, 4 a bye), its rating before and
    /// after, the block.
    pub struct JoustSettlement { pub outcome: u64, pub before: i64, pub after: i64, pub block: u64 }

    /// A guild's side of a week: its band and index there, its rating at registration, its score as its games stand (the
    /// ten best members' bests, the 11th best, the members who finished a game), its games entered, its top ten (the
    /// higher best first, then the earlier reached: the contract's order), its settlement.
    pub struct JoustSide {
        pub guild_id: u64,
        pub name: Option<String>,
        pub emblem: Option<u64>,
        pub band: u64,
        pub index: u64,
        pub rating: i64,
        pub total: u64,
        pub eleventh: u64,
        pub played: u64,
        pub games: u64,
        pub top: Vec<JoustJouster>,
        pub settlement: Option<JoustSettlement>,
    }

    /// The Cobbles a jouster claimed, and the block.
    pub struct JoustClaim { pub cobbles: u64, pub block: u64 }

    /// The viewer's games of a week: the guild they played for, their number there, their games, their best and its
    /// place among the guild's jousters (null: no game finished), their game entered and not recorded, their claim.
    pub struct JoustMe {
        pub player_id: String,
        pub guild_id: u64,
        pub member: u64,
        pub games: u64,
        pub best: Option<u64>,
        pub place: Option<u64>,
        pub open_game: Option<u64>,
        pub claim: Option<JoustClaim>,
    }

    /// `GET /v1/joust/weeks/{week}/guilds/{guild}?viewer` (#1229, Rust indexer only): a guild's joust of a week at the
    /// served block: whether the week is paired and its guilds registered, the guild's side (null: not registered), its
    /// opponent's (null: not paired, or a bye), `bye`, and the viewer's games (null: no viewer, or none that week).
    pub struct JoustWeekAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub paired: bool,
        pub guilds: u64,
        pub side: Option<JoustSide>,
        pub opponent: Option<JoustSide>,
        pub bye: bool,
        pub me: Option<JoustMe>,
    }

    /// A guild of the Joust ranking: its place, its rating, its last settlement's move (null: it did not settle in the
    /// last week settled).
    pub struct JoustRankingEntry {
        pub place: u64,
        pub guild_id: u64,
        pub name: Option<String>,
        pub emblem: Option<u64>,
        pub rating: i64,
        pub change: Option<i64>,
    }

    /// A guild's place in the Joust ranking, its rating and its peak (at least 1,000).
    pub struct JoustPlace { pub place: u64, pub rating: i64, pub peak: i64 }

    /// `GET /v1/joust/ranking?limit&offset&guild` (#1229, Rust indexer only): the guilds that settled a joust, by rating
    /// (then the lower id), a page of them; the weeks settled, the guilds ranked, and `guild`'s place (null: not given,
    /// or not ranked).
    pub struct JoustRankingAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub jousts: u64,
        pub guilds: u64,
        pub entries: Vec<JoustRankingEntry>,
        pub own: Option<JoustPlace>,
    }

    /// `GET /v1/joust/games/{id}` (#1229, Rust indexer only): a Joust game, its week, player, guild and number among the
    /// player's games of the week; once `Trial` recorded it (ended before the week's end), its score, the player's best
    /// and the guild's total before and after it (each null until then). 404 for no Joust game.
    pub struct JoustGameAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub game_id: u64,
        pub week: u64,
        pub player_id: String,
        pub guild_id: u64,
        pub game: u64,
        pub recorded: bool,
        pub score: Option<u64>,
        pub best_before: Option<u64>,
        pub best_after: Option<u64>,
        pub total_before: Option<u64>,
        pub total_after: Option<u64>,
    }

    /// An Expedition tier claimed (`ExpeditionClaimed`): the tier (1 Scout to 4 Cartographer), its Cobbles, the block.
    pub struct ExpeditionClaim { pub tier: u64, pub cobbles: u64, pub block: u64 }

    /// The viewer's board of a week: its engine game, its moves, the week's total and the objectives done (bit 0 the
    /// crossroads, 1 the ruin, 2 the villages, 3 the season's landmark), the highest tier it reaches (0: none) and its
    /// Cobbles, its claim.
    pub struct ExpeditionOwn {
        pub player_id: String,
        pub game_id: u64,
        pub moves: u64,
        pub total: u64,
        pub done: u64,
        pub tier: u64,
        pub cobbles: u64,
        pub claim: Option<ExpeditionClaim>,
    }

    /// `GET /v1/expedition/weeks/{week}?viewer` (#1197; #1229, Rust indexer only): a week of the Expedition at the served
    /// block: its season (0 winter to 3 autumn), its bag's 42 plan codes in card order (null before its first draw), its
    /// explorers (the boards opened), how many completed each objective (by bit) and reached each tier or a higher one
    /// (Scout first), the tiers claimed, the viewer's board (null: no viewer, or no board).
    pub struct ExpeditionWeekAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub season: u64,
        pub bag: Option<Vec<u64>>,
        pub explorers: u64,
        pub objectives: Vec<u64>,
        pub tiers: Vec<u64>,
        pub claims: u64,
        pub own: Option<ExpeditionOwn>,
    }

    /// A board's day drawn (`ExpeditionDrawn`): the cards held after it (bit `c` for card `c` of the bag), those it took
    /// and those a full hand lost, the block.
    pub struct ExpeditionDraw { pub day: u64, pub hand: u64, pub drawn: u64, pub lost: u64, pub block: u64 }

    /// A board's move (`ExpeditionPlayed`), `n` from 1: the card, its plan, its orientation (0 a discard) and cell (the
    /// contract's coordinates), the week's total and the objectives done after it, the block.
    pub struct ExpeditionMove {
        pub n: u64,
        pub card: u64,
        pub plan: u64,
        pub orientation: u64,
        pub x: u64,
        pub y: u64,
        pub total: u64,
        pub done: u64,
        pub block: u64,
    }

    /// `GET /v1/expedition/weeks/{week}/players/{player}` (#1229, Rust indexer only): a player's board of a week, its
    /// draws and moves in order and its claim. A week over below the history's floor is `compacted`: its draws are gone
    /// and its last move (its final total and objectives) is the only one kept. 404 for no board.
    pub struct ExpeditionBoardAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub player_id: String,
        pub game_id: u64,
        pub compacted: bool,
        pub draws: Vec<ExpeditionDraw>,
        pub moves: Vec<ExpeditionMove>,
        pub claim: Option<ExpeditionClaim>,
    }

    /// A board of the week's standing: its place, its player, the week's total, the objectives done, its tier.
    pub struct ExpeditionStandingEntry {
        pub place: u64,
        pub player_id: String,
        pub name: Option<String>,
        pub total: u64,
        pub done: u64,
        pub tier: u64,
    }

    /// The viewer's place in the week's standing and their total.
    pub struct ExpeditionPlace { pub place: u64, pub total: u64 }

    /// `GET /v1/expedition/weeks/{week}/standing?limit&offset&viewer` (#1229, Rust indexer only): the week's boards by
    /// total (then the earlier last move, then the lower player id), a page of them, the explorers and the viewer's place
    /// (null: not given, or no board). No prize depends on a place: the tiers are absolute.
    pub struct ExpeditionStandingAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub explorers: u64,
        pub entries: Vec<ExpeditionStandingEntry>,
        pub own: Option<ExpeditionPlace>,
    }

    /// A Masterpiece tier claimed (`MasterpieceClaimed`): the board's place among the counted boards (1 plus the counted
    /// boards of the buckets above its own), the counted boards, the tier (5 the top 1 % to 1 a counted board), its
    /// Cobbles, the block.
    pub struct MasterpieceClaim { pub place: u64, pub counted: u64, pub tier: u64, pub cobbles: u64, pub block: u64 }

    /// A tier's bar as the week stands: the tier (5 the top 1 % to 1 every counted board), its last place (its share of
    /// the counted boards, rounded up; 0 with none) and the lowest score that holds it (the bound of the bucket of the
    /// board at that place, as the claim places a board; null while no board is counted).
    pub struct MasterpieceBar { pub tier: u64, pub place: u64, pub from: Option<u64> }

    /// A counted board of the week's ranking: its place (the claim's: the boards of one bucket share its best place), its
    /// player, the masterpiece's size and points, the score (the points less 50 a discard).
    pub struct MasterpieceEntry {
        pub place: u64,
        pub player_id: String,
        pub name: Option<String>,
        pub size: u64,
        pub points: u64,
        pub score: u64,
    }

    /// The viewer's board of a week: its engine game, the days opened (the last opened plus 1), the card in hand (`1 +
    /// 12 d + c`, card `c` of day `d`; 0 none), its moves and discards, the masterpiece (size 0: none) and the score, its
    /// bucket (plus 1; 0 not counted), its place and tier among the counted boards now (null, 0: not counted) and the
    /// tier's Cobbles, its claim.
    pub struct MasterpieceOwn {
        pub player_id: String,
        pub game_id: u64,
        pub opened: u64,
        pub hand: u64,
        pub moves: u64,
        pub discards: u64,
        pub size: u64,
        pub points: u64,
        pub score: u64,
        pub bucket: u64,
        pub counted: bool,
        pub place: Option<u64>,
        pub tier: u64,
        pub cobbles: u64,
        pub claim: Option<MasterpieceClaim>,
    }

    /// `GET /v1/masterpiece/weeks/{week}?viewer` (#1198; #1229, Rust indexer only): a week of the Masterpiece at the served
    /// block: its season (0 winter to 3 autumn) and kind (the engine's category: 3 the city, 2 the road, 5 the crowned
    /// wonder, 1 the forest), the boards opened, the counted ones (`builders`), the tiers' bars (tier 5 first), the
    /// week's best (null: none counted), the claims, the viewer's board (null: no viewer, or no board).
    pub struct MasterpieceWeekAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub season: u64,
        pub kind: u64,
        pub boards: u64,
        pub builders: u64,
        pub bars: Vec<MasterpieceBar>,
        pub master: Option<MasterpieceEntry>,
        pub claims: u64,
        pub own: Option<MasterpieceOwn>,
    }

    /// The viewer's place among the counted boards and their score.
    pub struct MasterpiecePlace { pub place: u64, pub score: u64 }

    /// `GET /v1/masterpiece/weeks/{week}/ranking?limit&offset&viewer` (#1229, Rust indexer only): the week's counted
    /// boards by score (then the earlier last move, then the lower player id), a page of them, each at the claim's place,
    /// the counted boards and the viewer's place (null: not given, or not counted).
    pub struct MasterpieceRankingAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub kind: u64,
        pub builders: u64,
        pub entries: Vec<MasterpieceEntry>,
        pub own: Option<MasterpiecePlace>,
    }

    /// A day's cards (`DayBagDrawn`), the same for every board: their 12 plan codes in card order, the block.
    pub struct MasterpieceDay { pub day: u64, pub cards: Vec<u64>, pub block: u64 }

    /// A day opened on a board (`MasterpieceOpened`): the day, the card in hand after it, the block.
    pub struct MasterpieceOpen { pub day: u64, pub hand: u64, pub block: u64 }

    /// A board's move (`MasterpiecePlayed`), `n` from 1: the card played (`1 + 12 d + c`), its plan, its orientation (0 a
    /// discard) and cell (the contract's coordinates), the masterpiece after it (points, size), the discards, the score,
    /// the bucket (plus 1; 0 not counted), the next card in hand, the block.
    pub struct MasterpieceMove {
        pub n: u64,
        pub card: u64,
        pub plan: u64,
        pub orientation: u64,
        pub x: u64,
        pub y: u64,
        pub points: u64,
        pub size: u64,
        pub discards: u64,
        pub score: u64,
        pub bucket: u64,
        pub hand: u64,
        pub block: u64,
    }

    /// `GET /v1/masterpiece/weeks/{week}/players/{player}` (#1229, Rust indexer only): a player's board of a week, the
    /// week's days' cards, the board's opens and moves in order (its replay: the starter and the moves' tiles) and its
    /// claim. A week over below the history's floor is `compacted`: its opens are gone and its last move (the final
    /// masterpiece, score and bucket) is the only one kept. 404 for no board.
    pub struct MasterpieceBoardAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub player_id: String,
        pub game_id: u64,
        pub compacted: bool,
        pub days: Vec<MasterpieceDay>,
        pub opens: Vec<MasterpieceOpen>,
        pub moves: Vec<MasterpieceMove>,
        pub claim: Option<MasterpieceClaim>,
    }

    /// A tier of the Colossus's gauge: its index (0 to 3), its share in percent, the stones it asks, the Cobbles it pays
    /// each builder, when it was reached (`TierReached`'s time; null: not yet).
    pub struct ColossusTier { pub tier: u64, pub share: u64, pub stones: u64, pub cobbles: u64, pub reached_at: Option<u64> }

    /// The site completed (`ColossusCompleted`): the builder of the completing tile, its block's time, the block.
    pub struct ColossusCompletion { pub capstone: String, pub at: u64, pub block: u64 }

    /// A board of the site, raised (0 the heart): the stones its start set (nobody's), its stones now (the sealed holes
    /// counted), its holes left, the tiles laid on it.
    pub struct ColossusLot { pub board: u64, pub raised: u64, pub stones: u64, pub holes: u64, pub tiles: u64 }

    /// A builder of the week by stones set (then the earlier total, then the lower address): their place (1 first), the
    /// tiles laid, the stones set, when that total was reached (or their first tile, with no stone), the Cobbles the
    /// place pays once the week is over (150, 100, 75, then 50 to the 10th; 0 past it).
    pub struct ColossusBuilder {
        pub place: u64,
        pub player_id: String,
        pub name: Option<String>,
        pub tiles: u64,
        pub stones: u64,
        pub at: u64,
        pub cobbles: u64,
    }

    /// A claim of a week (`ColossusClaimed`): the tiers claimed by it (bit `t`), the top ten's place it claimed (0: none),
    /// the Cobbles, the block.
    pub struct ColossusClaim { pub tiers: u64, pub place: u64, pub cobbles: u64, pub block: u64 }

    /// The viewer's week: their place among the builders (null: no tile), tiles, stones and when reached, the cards used
    /// (bit `3 d + s`), the tiers claimed (bit `t`), whether their top ten's Cobbles are claimed, the Cobbles of the tiers
    /// reached and not claimed (`to_claim`) and of their place in the top ten not claimed (`top_cobbles`, paid once the
    /// week is over), their claims.
    pub struct ColossusMe {
        pub player_id: String,
        pub place: Option<u64>,
        pub tiles: u64,
        pub stones: u64,
        pub at: Option<u64>,
        pub used: u64,
        pub claimed: u64,
        pub top_claimed: bool,
        pub to_claim: u64,
        pub top_cobbles: u64,
        pub claims: Vec<ColossusClaim>,
    }

    /// `GET /v1/colossus/weeks/{week}?viewer` (#1199; #1229, Rust indexer only): a week's site at the served block: its
    /// season (0 winter to 3 autumn), rings and seed (the hands and the boards' starts are drawn from it), its cells, the
    /// boards raised, the gauge (its stones), the builders, whether the heart is open, the tiers, the completion (null: not
    /// complete), each board raised, the top ten and the viewer's week (null: no viewer). 404 before the site's open.
    pub struct ColossusWeekAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub season: u64,
        pub rings: u64,
        pub seed: String,
        pub cells: u64,
        pub raised: u64,
        pub stones: u64,
        pub builders: u64,
        pub heart_open: bool,
        pub tiers: Vec<ColossusTier>,
        pub completed: Option<ColossusCompletion>,
        pub boards: Vec<ColossusLot>,
        pub top: Vec<ColossusBuilder>,
        pub own: Option<ColossusMe>,
    }

    /// The viewer's place among the builders and their stones.
    pub struct ColossusPlace { pub place: u64, pub stones: u64 }

    /// `GET /v1/colossus/weeks/{week}/builders?limit&offset&viewer` (#1229, Rust indexer only): every builder of the week by
    /// stones (the top ten's order), a page of them, the builders and the viewer's place (null: not given, or no tile).
    /// 404 before the site's open.
    pub struct ColossusBuildersAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub builders: u64,
        pub entries: Vec<ColossusBuilder>,
        pub own: Option<ColossusPlace>,
    }

    /// A tile laid (`TilePlaced`): its builder, the card of their hand (`3 d + s`), its plan, orientation and cell ((0, 0)
    /// the south-west), the stones it set (the builder's), its block and the block's time.
    pub struct ColossusTile {
        pub player_id: String,
        pub card: u64,
        pub plan: u64,
        pub orientation: u64,
        pub x: u64,
        pub y: u64,
        pub stones: u64,
        pub block: u64,
        pub time: u64,
    }

    /// A hole sealed (no card fits it any more), and the block of the tile that sealed it.
    pub struct ColossusCell { pub x: u64, pub y: u64, pub block: u64 }

    /// `GET /v1/colossus/weeks/{week}/boards/{board}` (#1229, Rust indexer only): a board of the site (0 the heart): its
    /// side, the stones its start set, its stones and holes now, the tiles laid and the holes sealed, in order. The start's
    /// tiles are drawn from the week's seed (not in the events). A week over below the history's floor is `compacted`:
    /// its tiles and seals are gone, its counters kept. 404 for a board not raised.
    pub struct ColossusBoardAnswer {
        #[serde(flatten)] pub envelope: Envelope,
        pub week: u64,
        pub board: u64,
        pub size: u64,
        pub raised: u64,
        pub stones: u64,
        pub holes: u64,
        pub compacted: bool,
        pub tiles: Vec<ColossusTile>,
        pub sealed: Vec<ColossusCell>,
    }
}
