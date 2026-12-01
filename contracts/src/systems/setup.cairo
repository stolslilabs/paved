//! `Setup`, the system that holds the quests and the achievements (D-24, P-51 ruling 3, named by
//! D-25; `docs/architecture/quests.md`, `leaderboard.md` "D-24"), the Cobbles ledger, the packs,
//! the skins and the XP (cobbles v1, P-61, `docs/architecture/cobbles-v1.md`; #641, #644).
//!
//! Since #1181 (Contracts v2, A3) this file holds the assembly only
//! (`docs/architecture/contracts-v2.md`, section 6): the records and the interfaces its ABI names,
//! the components, the storage and the events, the constructor, the entry points (each one call to
//! a component) and the local implementations of the ports. The rules are in the components:
//!
//! - `PurseComponent` (`components/purse.cairo`): the account slot of every player, the spenders
//!   and `spend_cobbles`.
//! - `LevelComponent` (`components/level.cairo`): the XP a reporter credits, and the level.
//! - `PackComponent` (`components/pack.cairo`): the cobble packs, sold through `Economy`.
//! - `SkinComponent` (`components/skin.cairo`): the skins' prices, tiers, purchase and activation.
//! - `MissionsComponent` (`components/missions.cairo`): the definitions and reports (over quiver's
//!   quest and achievement components), the ledger of days and weeks, the claims, the credits,
//!   the cobbles the reporters credit, and the PvP and league tallies.
//!
//! Their ports: `Ledger` (the account slot, owned by `PurseComponent`), `Access` (the owner, the
//! reporters) and `Host` (the contract), local; `Economy` (a pack's sale) and `Rewards` (the v1
//! village rewards), remote. No component names another contract. The components are hosted
//! without `component!` (`paved::ports::host`), so the events below keep their names, fields and
//! paths and the ABI is unchanged: the components emit them on the contract, their own `Event`
//! enums empty until #1182 (A4) moves each event into its component.
//!
//! The mode contracts report to it: an allowlisted reporter (today `Challenge`) sends one `report`
//! per game over, with the entries its own tally gives (`paved::quests`); `Setup` knows tasks, not
//! games. It trusts the reporter for whom the report is. The tutorial is off chain (D-21): its
//! achievement is claimed here by the player, once, with no check (P-49 ruling 2). It is also the
//! single registry of the wiring (P-53 ruling 2): the economy and collection addresses, set by the
//! owner and read by `Challenge` through one view per call (`wiring`).
//!
//! Storage: every member keeps its name, so its address (`docs/architecture/upgrades.md`): the
//! components' storage is flat (`#[substorage(v0)]`).

// The constants, packings and pure rules moved out (#1181), at the paths they had here.
pub use paved::level::curve::{
    GAME_XP, LEVEL_STEP, MAX_CREDIT_XP, MAX_XP, STAR_XP, XP_ATTACK, XP_CHALLENGE, XP_DEFENCE,
    XP_STORY, level_floor, level_of,
};
pub use paved::missions::packing::{
    AchievementCobblesPacking, ProgressImpl, ProgressPacking, ProgressTrait, PvpProgressImpl,
    PvpProgressPacking, PvpProgressTrait, QuestCobblesImpl, QuestCobblesPacking, QuestCobblesTrait,
    list_ids, list_word,
};
pub use paved::missions::rules::{
    ACHIEVEMENT_COBBLES_MAX, ACHIEVEMENT_COBBLES_MIN, CLAIM_ACHIEVEMENT, CLAIM_LEAGUE, CLAIM_QUEST,
    CLAIM_REWARD, CLAIM_SEASON, CLAIM_STORY, DAILY, DAY, MAX_ACHIEVEMENT_TOTAL, MAX_COBBLE_ID,
    MAX_LISTED, MAX_QUEST_TOTAL, QUEST_COBBLES_MAX, QUEST_COBBLES_MIN, STAR_COBBLES, WEEK, WEEKLY,
    WEEK_START, bit, is_pvp_task, schedule_kind, week_of,
};
pub use paved::packs::packing::{MAX_PACK_ID, PackPacking};
pub use paved::purse::packing::{AccountImpl, AccountPacking, AccountTrait};
pub use paved::skins::packing::{PLANS, SKIN_PRICE_MAX, SKIN_PRICE_MIN, active_themes, active_word};
use quiver_achievement::types::batch::TaskProgress as AchievementProgress;
use quiver_achievement::types::task::AchievementTask;
use quiver_achievement::types::window::AchievementWindow;
use quiver_quest::types::batch::TaskProgress as QuestProgress;
use quiver_quest::types::schedule::QuestSchedule;
use quiver_quest::types::task::QuestTask;
use starknet::ContractAddress;

/// The wiring `Challenge` reads at spawn and at game over: the `Economy` of the paid games and the
/// `Collection` of the game NFTs (each zero until set).
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct Wiring {
    pub economy: ContractAddress,
    pub collection: ContractAddress,
}

/// A player's account (one slot, key `player_id`): the cobbles, the free-game credits, the lifetime
/// counts of every reported game over (each saturating at `u16::MAX`) and the claimed
/// achievements (bit `i` = achievement `i`), and the XP (#641, saturating at `MAX_XP`). Layout:
/// `cobbles` [0, 64) · `credits` [64, 80) · `games` [80, 96) · `forests` [96, 112) · `wonders`
/// [112, 128) · `big` [128, 144) · `high` [144, 160) · `achievements_claimed` [160, 224) · `xp`
/// [224, 251).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Account {
    pub cobbles: u64,
    pub credits: u16,
    pub games: u16,
    pub forests: u16,
    pub wonders: u16,
    pub big: u16,
    pub high: u16,
    pub achievements_claimed: u64,
    pub xp: u32,
}

/// A player's XP and level (#641, `ISetupLevel::player_level`): its level starts at `floor` XP and
/// the next one at `next`.
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct PlayerLevel {
    pub xp: u32,
    pub level: u16,
    pub floor: u32,
    pub next: u32,
}

/// A player's day or week (one slot, key `(player_id, period)`): the sums of the paid game overs
/// that ended in it (each saturating), the quests claimed for it (bit `i` = quest `i`), and whether
/// its credit is claimed. Layout: `games` [0, 16) · `structures` [16, 32) · `forests` [32, 48) ·
/// `points` [48, 80) · `credit` [80] · `claimed` [128, 192).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Progress {
    pub games: u16,
    pub structures: u16,
    pub forests: u16,
    pub points: u32,
    pub claimed: u64,
    pub credit: bool,
}

/// A player's PvP day or week (#644, one slot, key `(player_id, period)`): the sums of the PvP
/// settlements of its attacks in it (tasks 19 to 22, each saturating at `u16`) and the PvP missions
/// claimed for it (bit `i` = quest `i`). Apart from `Progress`, so a Challenge game over writes
/// nothing more. Layout: `attacks` [0, 16) · `stars` [16, 32) · `wins` [32, 48) · `three_stars`
/// [48, 64) · `claimed` [128, 192).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct PvpProgress {
    pub attacks: u16,
    pub stars: u16,
    pub wins: u16,
    pub three_stars: u16,
    pub claimed: u64,
}

/// The cobbles of a quest (one slot, key `quest_id`), with the copy of its quiver definition's
/// schedule and single task taken when they were set: a claim reads this slot alone. `cobbles` 0:
/// no cobbles. Layout: `cobbles` [0, 8) · `kind` [8, 16) · `task` [16, 48) · `total` [48, 80) ·
/// `interval`
/// [80, 112) · `start` [128, 192). The quest's `duration` is its kind's (a day or a week) and its
/// `end` is 0 (`set_quest_cobbles` accepts no other).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct QuestCobbles {
    pub cobbles: u8,
    pub kind: u8,
    pub task: u32,
    pub total: u32,
    pub start: u64,
    pub interval: u32,
}

/// The cobbles of an achievement (one slot, key `achievement_id`), with its single task copied from
/// its definition. `cobbles` 0: no cobbles. Layout: `cobbles` [0, 8) · `task` [8, 40) · `total`
/// [40, 72).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct AchievementCobbles {
    pub cobbles: u8,
    pub task: u32,
    pub total: u32,
}

/// A cobble pack (one slot, key `pack_id`): its cobbles, its price in USDC base units (6
/// decimals) and whether it is on sale. `cobbles` 0: never set. Layout: `price` [0, 128) ·
/// `cobbles` [128, 160) · `active` [160].
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Pack {
    pub cobbles: u32,
    pub price: u128,
    pub active: bool,
}

#[starknet::interface]
pub trait ISetup<TContractState> {
    /// The definitions of the quests and of the achievements: owner only. A definition is created
    /// once and cannot be edited; a retired id cannot be defined again (`quiver_quest` and
    /// `quiver_achievement` rules).
    fn define_quest(
        ref self: TContractState,
        quest_id: u32,
        schedule: QuestSchedule,
        tasks: Span<QuestTask>,
        conditions: Span<u32>,
    );
    fn retire_quest(ref self: TContractState, quest_id: u32);
    fn define_achievement(
        ref self: TContractState,
        achievement_id: u32,
        window: AchievementWindow,
        tasks: Span<AchievementTask>,
        points: u16,
    );
    fn retire_achievement(ref self: TContractState, achievement_id: u32);
    /// Allows or revokes a reporter, in both components: owner only. Emits `QuestReporterSet` and
    /// `AchievementReporterSet`.
    fn set_reporter(ref self: TContractState, reporter: ContractAddress, allowed: bool);
    /// The progress of `player_id`, from an allowlisted reporter only (`'Quest: not reporter'`
    /// otherwise): one `QuestProgressed` per quest entry and one `AchievementProgressed` per
    /// achievement entry (quiver merges repeated task ids).
    fn report(
        ref self: TContractState,
        player_id: felt252,
        quests: Span<QuestProgress>,
        achievements: Span<AchievementProgress>,
    );
    /// The caller's claim of the tutorial achievement (task 10, First Stone): the first call emits
    /// `AchievementProgressed { player_id: caller, task_id: 10, count: 1 }`; any later call does
    /// nothing and does not revert.
    fn claim_tutorial(ref self: TContractState);
    fn is_reporter(self: @TContractState, reporter: ContractAddress) -> bool;
    fn tutorial_claimed(self: @TContractState, player_id: felt252) -> bool;
    /// Sets the `Economy` that `Challenge` pays into, once: the owner only, never zero. Emits
    /// `EconomySet`.
    fn set_economy(ref self: TContractState, economy: ContractAddress);
    /// Sets the `Collection` that `Challenge` mints the games to, once: the owner only, never zero.
    /// Emits `CollectionSet`.
    fn set_collection(ref self: TContractState, collection: ContractAddress);
    /// The wiring, in one call (P-53 ruling 2): `Challenge` reads it at spawn and at game over.
    fn wiring(self: @TContractState) -> Wiring;
}

/// Cobbles v1, part 1 (P-61, `docs/architecture/cobbles-v1.md`): the owner sets the cobbles of a
/// quest or an achievement; the player claims them, and the free-game credit of a day's or a week's
/// quests, for itself, from the ledger the reports write; `Challenge` spends a credit for a free
/// game.
#[starknet::interface]
pub trait ISetupCobbles<TContractState> {
    /// Sets the cobbles of a defined, live quest, owner only: 5 to 15, or 0 to remove them. The
    /// quest must have one task, of task 1 to 4, and a daily or weekly schedule (`schedule_kind`);
    /// its schedule and task are copied, and the id joins its kind's list (at most 15). Emits
    /// `QuestCobblesSet`.
    fn set_quest_cobbles(ref self: TContractState, quest_id: u32, cobbles: u8);
    /// Sets the cobbles of a defined, live achievement, owner only: 10 to 90, or 0 to remove them.
    /// The achievement must have one task, of task 1, 4, 5, 6, 7 or 10, a total of at most 65,535
    /// and no window. Emits `AchievementCobblesSet`.
    fn set_achievement_cobbles(ref self: TContractState, achievement_id: u32, cobbles: u8);
    /// The caller claims the cobbles of a quest for `period`, its day number (daily) or week number
    /// (weekly), once: the quest is live in that period and the period's sum of its task reaches
    /// its total. Emits `CobblesClaimed`.
    fn claim_quest(ref self: TContractState, quest_id: u32, period: u64);
    /// The caller claims the cobbles of an achievement, once: its lifetime count reaches the total
    /// (task 10: the tutorial is claimed). Emits `CobblesClaimed`.
    fn claim_achievement(ref self: TContractState, achievement_id: u32);
    /// The caller claims the free-game credit of `day`, once: every daily quest with cobbles live
    /// that day is completed, and at least one is live. Emits `CreditClaimed`.
    fn claim_daily_credit(ref self: TContractState, day: u64);
    /// The same for the weekly quests and `week`.
    fn claim_weekly_credit(ref self: TContractState, week: u64);
    /// Spends one credit of `player_id` for the free game `game_id`: an allowlisted reporter only
    /// (`'Quest: not reporter'`), `'Setup: no credit'` without one. Emits `CreditSpent`.
    fn spend_credit(ref self: TContractState, player_id: felt252, game_id: u32);
    fn account(self: @TContractState, player_id: felt252) -> Account;
    fn day_progress(self: @TContractState, player_id: felt252, day: u64) -> Progress;
    fn week_progress(self: @TContractState, player_id: felt252, week: u64) -> Progress;
    fn quest_cobbles(self: @TContractState, quest_id: u32) -> QuestCobbles;
    fn achievement_cobbles(self: @TContractState, achievement_id: u32) -> AchievementCobbles;
}

/// Cobbles v1, part 2 (P-61, `docs/architecture/cobbles-v1.md`, 2): the packs of cobbles, set by
/// the owner and bought by the player for itself at the game's split.
#[starknet::interface]
pub trait ISetupPacks<TContractState> {
    /// Sets a pack, owner only: `pack_id` 1 to 8, `cobbles` and `price` (USDC base units) non-zero;
    /// `active` false stops its sales. Emits `PackSet`.
    fn set_pack(ref self: TContractState, pack_id: u8, cobbles: u32, price: u128, active: bool);
    /// The caller buys an active pack for itself: its cobbles are credited, its price moves from
    /// the caller to `Economy` (the caller approves `Setup` on USDC first), and `Economy.sell` runs
    /// the game's split with `referrer` (ignored when it is `Economy`, `Setup` or any address the
    /// game ignores) and `min_out`. Emits `PackBought`.
    fn buy_pack(ref self: TContractState, pack_id: u8, referrer: ContractAddress, min_out: u256);
    fn pack(self: @TContractState, pack_id: u8) -> Pack;
}

/// Story mode (#548, `docs/architecture/story-mode.md`): the cobbles of the stars of a level, paid
/// from this ledger for the `Story` system, an allowlisted reporter.
#[starknet::interface]
pub trait ISetupStory<TContractState> {
    /// Credits `player_id` the cobbles of the stars `paid + 1` to `stars` of a Story level
    /// (`paid` < `stars` <= 3): star `k` is worth `k x STAR_COBBLES` (5, 10, 15). An allowlisted
    /// reporter only (`'Quest: not reporter'`); it trusts the reporter for whom and for which
    /// stars (`Story` pays a star once: the best stars it keeps). Emits one `CobblesClaimed` per
    /// star (`kind` 3, `id` `(campaign_id << 8) | level_id`, `period` the star); returns the sum.
    fn credit_story(
        ref self: TContractState,
        player_id: felt252,
        campaign_id: u8,
        level_id: u8,
        paid: u8,
        stars: u8,
    ) -> u32;
}

/// Leagues and seasons (#644, `docs/architecture/leagues.md`): the cobbles of a season's end, paid
/// from this ledger for `Matchmaker`, an allowlisted reporter, and the groups a player has reached
/// in a lifetime, the lifetime league missions (#917).
#[starknet::interface]
pub trait ISetupLeague<TContractState> {
    /// Credits `player_id` `cobbles` (not 0) for `league` in `season`: `kind` `CLAIM_SEASON` (a
    /// season's reward; `CLAIM_LEAGUE` is retired, #917). An allowlisted reporter only
    /// (`'Quest: not reporter'`); it trusts the reporter for whom, which and how much (`Matchmaker`
    /// pays each once: its league records). Emits `CobblesClaimed` (`id` the league, `period` the
    /// season); returns the balance after it.
    fn credit_league(
        ref self: TContractState,
        player_id: felt252,
        kind: u8,
        league: u8,
        season: u32,
        cobbles: u8,
    ) -> u64;
    /// The PvP missions' progress of `player_id`'s attack settled with `stars` (0 to 3), from an
    /// allowlisted reporter only (`Matchmaker`): the PvP day and week sums (`PvpProgress`), and
    /// quiver's `QuestProgressed` for tasks 19 to 22 (the entries that count).
    fn report_pvp(ref self: TContractState, player_id: felt252, stars: u8);
    /// `player_id` reached `league` in a settlement (#917), from an allowlisted reporter only
    /// (`Matchmaker`): when its group (`groups_of`) passes the most the player has reached in a
    /// lifetime, that count rises to it, with quiver's `AchievementProgressed` for task 23 by the
    /// difference. A group reached again (a later season) changes nothing.
    fn report_league(ref self: TContractState, player_id: felt252, league: u8);
    /// The most groups `player_id` has reached in a lifetime, 0 (none) to 8 (Grand Master).
    fn league_groups(self: @TContractState, player_id: felt252) -> u8;
    /// A player's PvP day (`DAILY`) or week (`WEEKLY`) `period`.
    fn pvp_progress(
        self: @TContractState, player_id: felt252, kind: u8, period: u64,
    ) -> PvpProgress;
}

/// The player's XP and level (#641, `docs/architecture/xp-level.md`): credited by the allowlisted
/// reporters only (a Challenge game over by `report`, a Story star by `credit_story`, PvP by
/// `credit_xp`); the level is computed from the XP (`level_of`), never stored.
#[starknet::interface]
pub trait ISetupLevel<TContractState> {
    /// Credits `player_id` `xp` XP (1 to `MAX_CREDIT_XP`) for `source`, `XP_ATTACK` or
    /// `XP_DEFENCE`: an allowlisted reporter only (`'Quest: not reporter'`), which it trusts for
    /// whom and how much. Emits `XpGained` (with the XP added, 0 at the ceiling).
    fn credit_xp(ref self: TContractState, player_id: felt252, source: u8, xp: u32);
    /// The XP and level of a player; level 1 at 0 XP.
    fn player_level(self: @TContractState, player_id: felt252) -> PlayerLevel;
}

/// Cobbles v1, part 3 (P-61, `docs/architecture/cobbles-v1.md`, 5): the skins of the tile plans,
/// priced by the owner, bought with cobbles by the player for itself, and the set the player shows.
#[starknet::interface]
pub trait ISetupSkins<TContractState> {
    /// Prices the skin of `plan` (1 to 19) in `theme` (1 to 255), owner only: 50 to 100 cobbles, or
    /// 0 to withdraw it from sale (what is owned stays owned). Emits `SkinPriced`.
    fn set_skin_price(ref self: TContractState, theme: u8, plan: u8, cobbles: u8);
    /// The caller buys the skin of `plan` in `theme` for itself, once, for its price in cobbles.
    /// Buying does not activate it. Emits `SkinBought`.
    fn buy_skin(ref self: TContractState, theme: u8, plan: u8);
    /// The caller sets the active theme of each `(plan, theme)` it names: theme 0 (the default)
    /// always, any other only if it owns that skin. One write for the whole batch, the last
    /// change of a plan winning. Emits `SkinsActivated`.
    fn set_skins(ref self: TContractState, changes: Span<(u8, u8)>);
    /// The price in cobbles of a skin; 0: not for sale.
    fn skin_price(self: @TContractState, theme: u8, plan: u8) -> u8;
    /// The skins a player owns in a theme: bit `p` is the skin of plan `p`.
    fn skins(self: @TContractState, player_id: felt252, theme: u8) -> u32;
    /// The theme active for each plan of a player: 19 ids, plan 1 first; 0 the default theme.
    fn active_skins(self: @TContractState, player_id: felt252) -> Array<u8>;
    /// Reserves the skin of `plan` in `theme` to the players whose tier of that plan
    /// (`Rewards.tier`, #642) is at least `min_tier`, owner only; 0 reserves nothing. Emits
    /// `SkinTierSet`.
    fn set_skin_tier(ref self: TContractState, theme: u8, plan: u8, min_tier: u8);
    /// The tier a skin needs; 0: none.
    fn skin_tier(self: @TContractState, theme: u8, plan: u8) -> u8;
}

/// The village rewards (#642, `docs/architecture/village-rewards.md`): the `Rewards` a game's end
/// grants a reward on (`report`, `credit_story` and `report_pvp`, by the rule A constants of
/// `paved::systems::rewards`), and the Cobbles a reward taken as Cobbles credits.
#[starknet::interface]
pub trait ISetupRewards<TContractState> {
    /// Sets the `Rewards` granted on, owner only; zero grants nothing. `Rewards` must allow `Setup`
    /// as a granter first, or a game's end reverts. Emits `RewardsSet`.
    fn set_rewards(ref self: TContractState, rewards: ContractAddress);
    fn rewards(self: @TContractState) -> ContractAddress;
    /// Credits `player_id` `cobbles` (not 0) for its reward `index` taken as Cobbles: an
    /// allowlisted reporter only (`Rewards`), which it trusts for whom, which and how much. Emits
    /// `CobblesClaimed` (kind `CLAIM_REWARD`); returns the balance after it.
    fn credit_reward(ref self: TContractState, player_id: felt252, index: u32, cobbles: u8) -> u64;
}

/// The Cobbles another system spends for a player (#639: the matchmaker's "Next"): an allowlist of
/// spenders the owner sets, separate from the reporters (a spender can only lower a balance).
#[starknet::interface]
pub trait ISetupSpend<TContractState> {
    /// Allows or revokes a spender, owner only. Emits `SpenderSet`.
    fn set_spender(ref self: TContractState, spender: ContractAddress, allowed: bool);
    fn is_spender(self: @TContractState, spender: ContractAddress) -> bool;
    /// Spends `cobbles` (not 0) of `player_id`'s balance for `reason`, an allowlisted spender only;
    /// reverts if the balance is short. It trusts the spender for whom (the matchmaker spends only
    /// for the caller of its own entry point). Emits `CobblesSpent`; returns the balance after it.
    fn spend_cobbles(
        ref self: TContractState, player_id: felt252, cobbles: u32, reason: felt252,
    ) -> u64;
}

#[starknet::contract]
pub mod Setup {
    // Imports

    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::level::LevelComponent;
    use paved::components::missions::MissionsComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::pack::PackComponent;
    use paved::components::payable::{IERC20Dispatcher, IERC20DispatcherTrait};
    use paved::components::purse::PurseComponent;
    use paved::components::skin::SkinComponent;
    use paved::ports::access::AccessPort;
    use paved::ports::economy::EconomyPort;
    use paved::ports::host::HostPort;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::rewards::RewardsPort;
    use paved::systems::economy::{IEconomyDispatcher, IEconomyDispatcherTrait};
    use paved::systems::rewards::{IRewardsDispatcher, IRewardsDispatcherTrait};
    use quiver_achievement::component::AchievementComponent;
    use quiver_quest::component::QuestComponent;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ClassHash, ContractAddress, get_contract_address};

    // Local imports

    use super::{
        Account, AchievementCobbles, AchievementProgress, AchievementTask, AchievementWindow, DAILY,
        ISetup, ISetupCobbles, ISetupLeague, ISetupLevel, ISetupPacks, ISetupRewards, ISetupSkins,
        ISetupSpend, ISetupStory, Pack, PlayerLevel, Progress, PvpProgress, QuestCobbles,
        QuestProgress, QuestSchedule, QuestTask, WEEKLY, Wiring,
    };

    // Errors

    pub mod errors {
        pub const MISALIGNED_QUEST: felt252 = 'Setup: quest not on UTC day';
        pub const TASK_TOTAL_ZERO: felt252 = 'Setup: task total is zero';
        pub const TASK_REPEATED: felt252 = 'Setup: task id repeated';
        pub const ECONOMY_SET: felt252 = 'Setup: economy already set';
        pub const ZERO_ECONOMY: felt252 = 'Setup: economy is zero';
        pub const COLLECTION_SET: felt252 = 'Setup: collection already set';
        pub const ZERO_COLLECTION: felt252 = 'Setup: collection is zero';
        pub const INVALID_ID: felt252 = 'Setup: invalid id';
        pub const INVALID_COBBLES: felt252 = 'Setup: invalid cobbles';
        pub const RETIRED: felt252 = 'Setup: retired';
        pub const ONE_TASK: felt252 = 'Setup: not one task';
        pub const TASK_NOT_COUNTED: felt252 = 'Setup: task not counted';
        pub const INVALID_SCHEDULE: felt252 = 'Setup: invalid schedule';
        pub const TOTAL_TOO_HIGH: felt252 = 'Setup: total too high';
        pub const WINDOWED: felt252 = 'Setup: achievement windowed';
        pub const NO_COBBLES: felt252 = 'Setup: no cobbles';
        pub const NOT_LIVE: felt252 = 'Setup: not live';
        pub const NOT_COMPLETED: felt252 = 'Setup: not completed';
        pub const CLAIMED: felt252 = 'Setup: claimed';
        pub const NO_LIVE_QUEST: felt252 = 'Setup: no live quest';
        pub const CREDIT_CLAIMED: felt252 = 'Setup: credit claimed';
        pub const NO_CREDIT: felt252 = 'Setup: no credit';
        pub const CONDITIONED: felt252 = 'Setup: quest has conditions';
        pub const INVALID_PACK: felt252 = 'Setup: invalid pack';
        pub const NOT_ON_SALE: felt252 = 'Setup: pack not on sale';
        pub const NO_ECONOMY: felt252 = 'Setup: economy not set';
        pub const PAY_FAILED: felt252 = 'Setup: payment failed';
        pub const INVALID_SKIN: felt252 = 'Setup: invalid skin';
        pub const SKIN_NOT_FOR_SALE: felt252 = 'Setup: skin not for sale';
        pub const SKIN_OWNED: felt252 = 'Setup: skin owned';
        pub const NOT_ENOUGH_COBBLES: felt252 = 'Setup: not enough cobbles';
        pub const INVALID_STARS: felt252 = 'Setup: invalid stars';
        pub const SKIN_NOT_OWNED: felt252 = 'Setup: skin not owned';
        pub const INVALID_XP_SOURCE: felt252 = 'Setup: invalid xp source';
        pub const INVALID_XP: felt252 = 'Setup: invalid xp';
        pub const NOT_SPENDER: felt252 = 'Setup: not spender';
        pub const INVALID_KIND: felt252 = 'Setup: invalid kind';
        pub const TIER_TOO_LOW: felt252 = 'Setup: tier too low';
    }

    // Components

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    // [Info] Quests and achievements (docs/architecture/quests.md): event mode, the internal layer
    // only, no view, driven by `MissionsComponent`. The indexer reads the definitions from
    // `QuestDefined` and `AchievementDefined`: TrackAll.
    component!(path: QuestComponent, storage: quest, event: QuestEvent);
    impl QuestInternalImpl = QuestComponent::InternalImpl<ContractState>;
    impl QuestTracking = quiver_quest::store::tracking::TrackAll<ContractState>;
    impl QuestHooks = paved::components::missions::hooks::QuestHooks<ContractState>;
    component!(path: AchievementComponent, storage: achievement, event: AchievementEvent);
    impl AchievementInternalImpl = AchievementComponent::InternalImpl<ContractState>;
    impl AchievementTracking = quiver_achievement::store::tracking::TrackAll<ContractState>;
    impl AchievementHooks = paved::components::missions::hooks::AchievementHooks<ContractState>;
    // [Info] Setup's features (#1181): their storage is flat, under the names it always had. Hosted
    // without `component!` (`paved::ports::host`), so the event enum and the ABI are unchanged
    impl PurseHosted = paved::components::purse::host::Hosted<ContractState>;
    impl PurseInternalImpl = PurseComponent::InternalImpl<ContractState>;
    impl LevelHosted = paved::components::level::host::Hosted<ContractState>;
    impl LevelInternalImpl = LevelComponent::InternalImpl<ContractState>;
    impl PackHosted = paved::components::pack::host::Hosted<ContractState>;
    impl PackInternalImpl = PackComponent::InternalImpl<ContractState>;
    impl SkinHosted = paved::components::skin::host::Hosted<ContractState>;
    impl SkinInternalImpl = SkinComponent::InternalImpl<ContractState>;
    impl MissionsHosted = paved::components::missions::host::Hosted<ContractState>;
    impl MissionsInternalImpl = MissionsComponent::InternalImpl<ContractState>;

    // Storage

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        quest: QuestComponent::Storage,
        #[substorage(v0)]
        achievement: AchievementComponent::Storage,
        /// `accounts`, `spenders`.
        #[substorage(v0)]
        purse: PurseComponent::Storage,
        /// No storage.
        #[substorage(v0)]
        level: LevelComponent::Storage,
        /// `packs`.
        #[substorage(v0)]
        pack: PackComponent::Storage,
        /// `skin_prices`, `skins`, `active_skins`, `skin_tiers`.
        #[substorage(v0)]
        skin: SkinComponent::Storage,
        /// `tutorial_claims`, `days`, `weeks`, `quest_cobbles`, `quest_lists`,
        /// `achievement_cobbles`, `pvp_days`, `pvp_weeks`, `league_groups`.
        #[substorage(v0)]
        missions: MissionsComponent::Storage,
        /// The `Economy` of the paid Challenge games; written once by the owner (step E).
        economy: ContractAddress,
        /// The `Collection` of the game NFTs; written once by the owner (step E).
        collection: ContractAddress,
        /// #642 (appended, P-42). The `Rewards` a game's end grants on; zero: none (`set_rewards`).
        rewards: ContractAddress,
    }

    // Events

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        QuestEvent: QuestComponent::Event,
        #[flat]
        AchievementEvent: AchievementComponent::Event,
        EconomySet: EconomySet,
        CollectionSet: CollectionSet,
        QuestCobblesSet: QuestCobblesSet,
        AchievementCobblesSet: AchievementCobblesSet,
        CobblesClaimed: CobblesClaimed,
        CreditClaimed: CreditClaimed,
        CreditSpent: CreditSpent,
        PackSet: PackSet,
        PackBought: PackBought,
        SkinPriced: SkinPriced,
        SkinBought: SkinBought,
        SkinsActivated: SkinsActivated,
        XpGained: XpGained,
        SpenderSet: SpenderSet,
        CobblesSpent: CobblesSpent,
        RewardsSet: RewardsSet,
        SkinTierSet: SkinTierSet,
    }

    /// The `Rewards` a game's end grants on (#642); zero: none.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct RewardsSet {
        pub rewards: ContractAddress,
    }

    /// The tier a skin needs, set by the owner (#642; 0: none).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinTierSet {
        #[key]
        pub theme: u8,
        #[key]
        pub plan: u8,
        pub min_tier: u8,
    }

    /// The names and fields `Account` emitted before step E.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct EconomySet {
        pub economy: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CollectionSet {
        pub collection: ContractAddress,
    }

    /// The cobbles of a quest set by the owner, or removed (`cobbles` 0, also on `retire_quest`);
    /// `kind`
    /// 1 daily, 2 weekly (0 when removed from a quest that had none).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct QuestCobblesSet {
        #[key]
        pub quest_id: u32,
        pub cobbles: u8,
        pub kind: u8,
    }

    /// The cobbles of an achievement set by the owner, or removed (`cobbles` 0, also on
    /// `retire_achievement`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AchievementCobblesSet {
        #[key]
        pub achievement_id: u32,
        pub cobbles: u8,
    }

    /// A player's claim of cobbles: `kind` 1 a quest (`period`: its day or week number), 2 an
    /// achievement (`period` 0), 3 a star of a Story level (`id` `(campaign_id << 8) | level_id`,
    /// `period` the star, 1 to 3), 4 a league's bonus and 5 a season's reward (#644: `id` the
    /// league, `period` the season), 6 a village reward taken as Cobbles (#642: `id` 0, `period`
    /// the reward's index); `balance`, the player's cobbles after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CobblesClaimed {
        #[key]
        pub player_id: felt252,
        pub kind: u8,
        pub id: u32,
        pub period: u64,
        pub cobbles: u8,
        pub balance: u64,
    }

    /// A player's claim of a free-game credit: `kind` 1 a day, 2 a week; `credits`, the player's
    /// credits after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CreditClaimed {
        #[key]
        pub player_id: felt252,
        pub kind: u8,
        pub period: u64,
        pub credits: u16,
    }

    /// A credit spent on the free game `game_id`; `credits`, the player's credits after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CreditSpent {
        #[key]
        pub player_id: felt252,
        pub game_id: u32,
        pub credits: u16,
    }

    /// A pack set by the owner (`active` false: not on sale).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PackSet {
        #[key]
        pub pack_id: u8,
        pub cobbles: u32,
        pub price: u128,
        pub active: bool,
    }

    /// A pack bought by the player for itself: `price` in USDC base units, `referrer` the one that
    /// counted (zero when none did), `balance` the player's cobbles after it. `Economy` emits
    /// `Sold`
    /// in the same transaction.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PackBought {
        #[key]
        pub player_id: felt252,
        pub pack_id: u8,
        pub cobbles: u32,
        pub price: u128,
        pub referrer: ContractAddress,
        pub balance: u64,
    }

    /// The price of a skin set by the owner (`cobbles` 0: withdrawn from sale).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinPriced {
        #[key]
        pub theme: u8,
        #[key]
        pub plan: u8,
        pub cobbles: u8,
    }

    /// A skin bought by the player for itself: `cobbles` its price, `balance` the player's cobbles
    /// after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinBought {
        #[key]
        pub player_id: felt252,
        pub theme: u8,
        pub plan: u8,
        pub cobbles: u8,
        pub balance: u64,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SpenderSet {
        #[key]
        pub spender: ContractAddress,
        pub allowed: bool,
    }

    /// Cobbles spent for the player by an allowlisted spender, for `reason` (`'MATCH_NEXT'`: the
    /// matchmaker's "Next"); `balance` the player's cobbles after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CobblesSpent {
        #[key]
        pub player_id: felt252,
        pub spender: ContractAddress,
        pub reason: felt252,
        pub cobbles: u32,
        pub balance: u64,
    }

    /// The player's active skins after a `set_skins`: the whole packed word
    /// (`super::active_word`, the theme of plan `p` in byte `p - 1`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinsActivated {
        #[key]
        pub player_id: felt252,
        pub active: felt252,
    }

    /// XP credited to a player (#641): `source` 1 a Challenge game over, 2 Story stars (one event
    /// per `credit_story`), 3 a PvP attack, 4 a PvP defence; `xp` the XP added (0 at the
    /// ceiling), `total` and `level` the player's after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct XpGained {
        #[key]
        pub player_id: felt252,
        pub source: u8,
        pub xp: u32,
        pub total: u32,
        pub level: u16,
    }


    // Constructor

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    // Entry points: each one call to a component

    #[abi(embed_v0)]
    impl SetupImpl of ISetup<ContractState> {
        fn define_quest(
            ref self: ContractState,
            quest_id: u32,
            schedule: QuestSchedule,
            tasks: Span<QuestTask>,
            conditions: Span<u32>,
        ) {
            self.missions.define_quest(quest_id, schedule, tasks, conditions);
        }

        fn retire_quest(ref self: ContractState, quest_id: u32) {
            self.missions.retire_quest(quest_id);
        }

        fn define_achievement(
            ref self: ContractState,
            achievement_id: u32,
            window: AchievementWindow,
            tasks: Span<AchievementTask>,
            points: u16,
        ) {
            self.missions.define_achievement(achievement_id, window, tasks, points);
        }

        fn retire_achievement(ref self: ContractState, achievement_id: u32) {
            self.missions.retire_achievement(achievement_id);
        }

        fn set_reporter(ref self: ContractState, reporter: ContractAddress, allowed: bool) {
            self.missions.set_reporter(reporter, allowed);
        }

        fn report(
            ref self: ContractState,
            player_id: felt252,
            quests: Span<QuestProgress>,
            achievements: Span<AchievementProgress>,
        ) {
            self.missions.report(player_id, quests, achievements);
        }

        fn claim_tutorial(ref self: ContractState) {
            self.missions.claim_tutorial();
        }

        fn is_reporter(self: @ContractState, reporter: ContractAddress) -> bool {
            self.missions.is_reporter(reporter)
        }

        fn tutorial_claimed(self: @ContractState, player_id: felt252) -> bool {
            self.missions.tutorial_claimed(player_id)
        }

        /// The wiring's setter (`docs/architecture/contracts-v2.md`, section 6).
        fn set_economy(ref self: ContractState, economy: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.economy.read().is_zero(), errors::ECONOMY_SET);
            assert(economy.is_non_zero(), errors::ZERO_ECONOMY);
            // [Effect] Set it for good
            self.economy.write(economy);
            self.emit(EconomySet { economy });
        }

        /// The wiring's setter.
        fn set_collection(ref self: ContractState, collection: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.collection.read().is_zero(), errors::COLLECTION_SET);
            assert(collection.is_non_zero(), errors::ZERO_COLLECTION);
            // [Effect] Set it for good
            self.collection.write(collection);
            self.emit(CollectionSet { collection });
        }

        fn wiring(self: @ContractState) -> Wiring {
            Wiring { economy: self.economy.read(), collection: self.collection.read() }
        }
    }

    #[abi(embed_v0)]
    impl SetupCobblesImpl of ISetupCobbles<ContractState> {
        fn set_quest_cobbles(ref self: ContractState, quest_id: u32, cobbles: u8) {
            self.missions.set_quest_cobbles(quest_id, cobbles);
        }

        fn set_achievement_cobbles(ref self: ContractState, achievement_id: u32, cobbles: u8) {
            self.missions.set_achievement_cobbles(achievement_id, cobbles);
        }

        fn claim_quest(ref self: ContractState, quest_id: u32, period: u64) {
            self.missions.claim_quest(quest_id, period);
        }

        fn claim_achievement(ref self: ContractState, achievement_id: u32) {
            self.missions.claim_achievement(achievement_id);
        }

        fn claim_daily_credit(ref self: ContractState, day: u64) {
            self.missions.claim_credit(DAILY, day);
        }

        fn claim_weekly_credit(ref self: ContractState, week: u64) {
            self.missions.claim_credit(WEEKLY, week);
        }

        fn spend_credit(ref self: ContractState, player_id: felt252, game_id: u32) {
            self.missions.spend_credit(player_id, game_id);
        }

        fn account(self: @ContractState, player_id: felt252) -> Account {
            self.purse.load_account(player_id)
        }

        fn day_progress(self: @ContractState, player_id: felt252, day: u64) -> Progress {
            self.missions.day_progress(player_id, day)
        }

        fn week_progress(self: @ContractState, player_id: felt252, week: u64) -> Progress {
            self.missions.week_progress(player_id, week)
        }

        fn quest_cobbles(self: @ContractState, quest_id: u32) -> QuestCobbles {
            self.missions.quest_cobbles(quest_id)
        }

        fn achievement_cobbles(self: @ContractState, achievement_id: u32) -> AchievementCobbles {
            self.missions.achievement_cobbles(achievement_id)
        }
    }

    #[abi(embed_v0)]
    impl SetupStoryImpl of ISetupStory<ContractState> {
        fn credit_story(
            ref self: ContractState,
            player_id: felt252,
            campaign_id: u8,
            level_id: u8,
            paid: u8,
            stars: u8,
        ) -> u32 {
            self.missions.credit_story(player_id, campaign_id, level_id, paid, stars)
        }
    }

    #[abi(embed_v0)]
    impl SetupLeagueImpl of ISetupLeague<ContractState> {
        fn credit_league(
            ref self: ContractState,
            player_id: felt252,
            kind: u8,
            league: u8,
            season: u32,
            cobbles: u8,
        ) -> u64 {
            self.missions.credit_league(player_id, kind, league, season, cobbles)
        }

        fn report_pvp(ref self: ContractState, player_id: felt252, stars: u8) {
            self.missions.report_pvp(player_id, stars);
        }

        fn pvp_progress(
            self: @ContractState, player_id: felt252, kind: u8, period: u64,
        ) -> PvpProgress {
            self.missions.pvp_progress(player_id, kind, period)
        }

        fn report_league(ref self: ContractState, player_id: felt252, league: u8) {
            self.missions.report_league(player_id, league);
        }

        fn league_groups(self: @ContractState, player_id: felt252) -> u8 {
            self.missions.league_groups(player_id)
        }
    }

    #[abi(embed_v0)]
    impl SetupLevelImpl of ISetupLevel<ContractState> {
        fn credit_xp(ref self: ContractState, player_id: felt252, source: u8, xp: u32) {
            self.level.credit_xp(player_id, source, xp);
        }

        fn player_level(self: @ContractState, player_id: felt252) -> PlayerLevel {
            self.level.player_level(player_id)
        }
    }

    #[abi(embed_v0)]
    impl SetupPacksImpl of ISetupPacks<ContractState> {
        fn set_pack(ref self: ContractState, pack_id: u8, cobbles: u32, price: u128, active: bool) {
            self.pack.set_pack(pack_id, cobbles, price, active);
        }

        fn buy_pack(
            ref self: ContractState, pack_id: u8, referrer: ContractAddress, min_out: u256,
        ) {
            self.pack.buy_pack(pack_id, referrer, min_out);
        }

        fn pack(self: @ContractState, pack_id: u8) -> Pack {
            self.pack.pack(pack_id)
        }
    }

    #[abi(embed_v0)]
    impl SetupSkinsImpl of ISetupSkins<ContractState> {
        fn set_skin_price(ref self: ContractState, theme: u8, plan: u8, cobbles: u8) {
            self.skin.set_skin_price(theme, plan, cobbles);
        }

        fn buy_skin(ref self: ContractState, theme: u8, plan: u8) {
            self.skin.buy_skin(theme, plan);
        }

        fn set_skins(ref self: ContractState, changes: Span<(u8, u8)>) {
            self.skin.set_skins(changes);
        }

        fn skin_price(self: @ContractState, theme: u8, plan: u8) -> u8 {
            self.skin.skin_price(theme, plan)
        }

        fn skins(self: @ContractState, player_id: felt252, theme: u8) -> u32 {
            self.skin.skins(player_id, theme)
        }

        fn active_skins(self: @ContractState, player_id: felt252) -> Array<u8> {
            self.skin.active_skins(player_id)
        }

        fn set_skin_tier(ref self: ContractState, theme: u8, plan: u8, min_tier: u8) {
            self.skin.set_skin_tier(theme, plan, min_tier);
        }

        fn skin_tier(self: @ContractState, theme: u8, plan: u8) -> u8 {
            self.skin.skin_tier(theme, plan)
        }
    }

    #[abi(embed_v0)]
    impl SetupRewardsImpl of ISetupRewards<ContractState> {
        /// The wiring's setter.
        fn set_rewards(ref self: ContractState, rewards: ContractAddress) {
            self.ownable.assert_only_owner();
            self.rewards.write(rewards);
            self.emit(RewardsSet { rewards });
        }

        fn rewards(self: @ContractState) -> ContractAddress {
            self.rewards.read()
        }

        fn credit_reward(
            ref self: ContractState, player_id: felt252, index: u32, cobbles: u8,
        ) -> u64 {
            self.missions.credit_reward(player_id, index, cobbles)
        }
    }

    #[abi(embed_v0)]
    impl SetupSpendImpl of ISetupSpend<ContractState> {
        fn set_spender(ref self: ContractState, spender: ContractAddress, allowed: bool) {
            self.purse.set_spender(spender, allowed);
        }

        fn is_spender(self: @ContractState, spender: ContractAddress) -> bool {
            self.purse.is_spender(spender)
        }

        fn spend_cobbles(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            self.purse.spend_cobbles(player_id, cobbles, reason)
        }
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        /// Replaces the class, keeping the storage (OpenZeppelin's `Upgraded`). The owner only.
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    // Ports, all local (#1181)

    /// The account slot, owned by `PurseComponent`.
    impl LedgerLocal of LedgerPort<ContractState> {
        #[inline(always)]
        fn account(self: @ContractState, player_id: felt252) -> Account {
            self.purse.load_account(player_id)
        }

        #[inline(always)]
        fn set_account(ref self: ContractState, player_id: felt252, account: Account) {
            self.purse.save_account(player_id, account);
        }
    }

    /// The owner, and quiver's reporters: `set_reporter` writes both of quiver's allowlists
    /// together, so the quests' one stands for both (one read).
    impl AccessLocal of AccessPort<ContractState> {
        #[inline(always)]
        fn owner(self: @ContractState) -> ContractAddress {
            self.ownable.owner.read()
        }

        #[inline(always)]
        fn assert_owner(self: @ContractState) {
            self.ownable.assert_only_owner();
        }

        #[inline(always)]
        fn assert_reporter(self: @ContractState, caller: ContractAddress) {
            self.quest.assert_reporter(caller);
        }
    }

    /// The contract hosting the features (`HasComponent` without `component!`).
    impl HostLocal of HostPort<ContractState> {
        #[inline(always)]
        fn contract() -> ContractState {
            unsafe_new_contract_state()
        }
    }

    /// The `Economy` the owner wired (`set_economy`).
    impl EconomyRemote of EconomyPort<ContractState> {
        #[inline(always)]
        fn economy(self: @ContractState) -> ContractAddress {
            self.economy.read()
        }

        fn sell(
            ref self: ContractState,
            economy: ContractAddress,
            player: ContractAddress,
            price: u256,
            referrer: ContractAddress,
            min_out: u256,
        ) -> ContractAddress {
            // The price, from the player straight to Economy (Setup holds no USDC), in the token
            // Economy swaps; then the game's split. No referral to Economy or Setup itself, as
            // `Challenge` filters Economy and itself; Economy ignores the rest.
            let economy = IEconomyDispatcher { contract_address: economy };
            let token = IERC20Dispatcher { contract_address: economy.addresses().usdc };
            assert(token.transferFrom(player, economy.contract_address, price), errors::PAY_FAILED);
            let referrer = if referrer == economy.contract_address
                || referrer == get_contract_address() {
                Zero::zero()
            } else {
                referrer
            };
            economy.sell(player, price, referrer, min_out)
        }
    }

    /// The `Rewards` the owner set (`set_rewards`); zero: none.
    impl RewardsRemote of RewardsPort<ContractState> {
        fn grant(ref self: ContractState, player_id: felt252, source: u8) {
            let rewards = self.rewards.read();
            if rewards.is_non_zero() {
                IRewardsDispatcher { contract_address: rewards }.grant(player_id, source);
            }
        }

        fn tier(self: @ContractState, player_id: felt252, plan: u8) -> u8 {
            let rewards = self.rewards.read();
            if rewards.is_zero() {
                0
            } else {
                IRewardsDispatcher { contract_address: rewards }.tier(player_id, plan)
            }
        }
    }
}
