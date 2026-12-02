//! `Account`, what a player owns (#1182, Contracts v2 A4; `docs/architecture/contracts-v2.md`): the
//! Cobbles ledger (cobbles v1, P-61, `docs/architecture/cobbles-v1.md`), the level (#641) and the
//! cobble packs. Split from `Setup` with `Missions` (the quests and achievements); the skins went
//! to `Avatar`. Later issues add the inventory, the Town Hall, the chests and the tile shop here,
//! so a purchase or a chest never leaves it.
//!
//! This file holds the assembly only (`contracts-v2.md`, section 6): the records and the
//! interfaces its ABI names, the components, the storage and the events, the constructor, the
//! entry points (each one call to a component) and the ports:
//!
//! - `PurseComponent` (`components/purse.cairo`): the account slot of every player, the credit and
//!   the spend (the `Purse` port's owner, `paved::ports::purse`), the reporters who may credit and
//!   the spenders who may spend.
//! - `LevelComponent` (`components/level.cairo`): the level, from the XP `Missions` holds in its
//!   record (`Experience` port), and the XP of PvP a reporter credits.
//! - `PackComponent` (`components/pack.cairo`): the cobble packs, sold through `Economy`.
//!
//! Ports: `Ledger`, `Purse`, `Access` local; `Economy` (a pack's sale) and `Experience` (the XP,
//! `Missions`') remote. Its callers: `Missions` credits (claims, a Story star, a season's reward),
//! `Avatar`, `Matchmaker` and `Village` spend (`IPurse`).

pub use paved::level::curve::{
    GAME_XP, LEVEL_STEP, MAX_CREDIT_XP, MAX_XP, STAR_XP, XP_ATTACK, XP_CHALLENGE, XP_DEFENCE,
    XP_STORY, level_floor, level_of,
};
pub use paved::packs::packing::{MAX_PACK_ID, PackPacking};
pub use paved::ports::purse::{
    IPurse, IPurseDispatcher, IPurseDispatcherTrait, IPurseSafeDispatcher,
    IPurseSafeDispatcherTrait,
};
pub use paved::purse::packing::PursePacking;
use starknet::ContractAddress;

/// A player's purse (one slot, key `player_id`): its cobbles. Layout: `cobbles` [0, 64). The XP,
/// the lifetime counts, the free-game credits and the claimed achievements are `Missions`'
/// (`paved::systems::missions::Record`): a game over writes that one slot.
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Purse {
    pub cobbles: u64,
}

/// A player's XP and level (#641, `IAccountLevel::player_level`): its level starts at `floor` XP
/// and the next one at `next`.
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct PlayerLevel {
    pub xp: u32,
    pub level: u16,
    pub floor: u32,
    pub next: u32,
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

/// The ledger and its callers.
#[starknet::interface]
pub trait IAccount<TContractState> {
    /// The cobbles of a player.
    fn purse(self: @TContractState, player_id: felt252) -> Purse;
    /// Allows or revokes a reporter, a system that may credit cobbles (`IPurse::credit`) and the
    /// XP of PvP (`IAccountLevel::credit_xp`): owner only. Emits `ReporterSet`.
    fn set_reporter(ref self: TContractState, reporter: ContractAddress, allowed: bool);
    fn is_reporter(self: @TContractState, reporter: ContractAddress) -> bool;
    /// Allows or revokes a spender, a system that may spend a player's cobbles
    /// (`IPurse::spend_cobbles`; a spender can only lower a balance): owner only. Emits
    /// `SpenderSet`.
    fn set_spender(ref self: TContractState, spender: ContractAddress, allowed: bool);
    fn is_spender(self: @TContractState, spender: ContractAddress) -> bool;
    /// Sets the `Economy` the packs are sold through, once: the owner only, never zero. Emits
    /// `EconomySet`. `Economy` must take `Account` as its seller (`IEconomy::set_seller`).
    fn set_economy(ref self: TContractState, economy: ContractAddress);
    fn economy(self: @TContractState) -> ContractAddress;
    /// Sets the `Missions` that holds the XP (the level's `Experience` port), once: the owner only,
    /// never zero. Emits `MissionsSet`. `Missions` must allow `Account` as a reporter for the XP
    /// of PvP (`credit_xp`).
    fn set_missions(ref self: TContractState, missions: ContractAddress);
    fn missions(self: @TContractState) -> ContractAddress;
}

/// Cobbles v1, part 2 (P-61, `docs/architecture/cobbles-v1.md`, 2): the packs of cobbles, set by
/// the owner and bought by the player for itself at the game's split.
#[starknet::interface]
pub trait IAccountPacks<TContractState> {
    /// Sets a pack, owner only: `pack_id` 1 to 8, `cobbles` and `price` (USDC base units) non-zero;
    /// `active` false stops its sales. Emits `PackSet`.
    fn set_pack(ref self: TContractState, pack_id: u8, cobbles: u32, price: u128, active: bool);
    /// The caller buys an active pack for itself: its cobbles are credited, its price moves from
    /// the caller to `Economy` (the caller approves `Account` on USDC first), and `Economy.sell`
    /// runs the game's split with `referrer` (ignored when it is `Economy`, `Account` or any
    /// address the game ignores) and `min_out`. Emits `PackBought`.
    fn buy_pack(ref self: TContractState, pack_id: u8, referrer: ContractAddress, min_out: u256);
    fn pack(self: @TContractState, pack_id: u8) -> Pack;
}

/// The player's XP and level (#641, `docs/architecture/xp-level.md`): credited by the allowlisted
/// reporters only (a Challenge game over and a Story star through `Missions`, PvP by
/// `credit_xp`); the level is computed from the XP (`level_of`), never stored.
#[starknet::interface]
pub trait IAccountLevel<TContractState> {
    /// Credits `player_id` `xp` XP (1 to `MAX_CREDIT_XP`) for `source`, `XP_ATTACK` or
    /// `XP_DEFENCE`: an allowlisted reporter only (`'Quest: not reporter'`), which it trusts for
    /// whom and how much. Emits `XpGained` (with the XP added, 0 at the ceiling).
    fn credit_xp(ref self: TContractState, player_id: felt252, source: u8, xp: u32);
    /// The XP and level of a player; level 1 at 0 XP.
    fn player_level(self: @TContractState, player_id: felt252) -> PlayerLevel;
}

#[starknet::contract]
pub mod Account {
    // Imports

    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::level::LevelComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::pack::PackComponent;
    use paved::components::payable::{IERC20Dispatcher, IERC20DispatcherTrait};
    use paved::components::purse::PurseComponent;
    use paved::ports::access::AccessPort;
    use paved::ports::economy::EconomyPort;
    use paved::ports::experience::{
        ExperiencePort, IExperienceDispatcher, IExperienceDispatcherTrait,
    };
    use paved::ports::ledger::LedgerPort;
    use paved::ports::purse::{IPurse, PursePort};
    pub use paved::purse::errors;
    use paved::systems::economy::{IEconomyDispatcher, IEconomyDispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ClassHash, ContractAddress, get_caller_address, get_contract_address};

    // Local imports

    use super::{IAccount, IAccountLevel, IAccountPacks, Pack, PlayerLevel, Purse};

    // Components

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: PurseComponent, storage: purse, event: PurseEvent);
    impl PurseInternalImpl = PurseComponent::InternalImpl<ContractState>;
    component!(path: LevelComponent, storage: level, event: LevelEvent);
    impl LevelInternalImpl = LevelComponent::InternalImpl<ContractState>;
    component!(path: PackComponent, storage: pack, event: PackEvent);
    impl PackInternalImpl = PackComponent::InternalImpl<ContractState>;

    // Storage

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        /// `accounts`, `spenders`, `reporters`.
        #[substorage(v0)]
        purse: PurseComponent::Storage,
        /// No storage.
        #[substorage(v0)]
        level: LevelComponent::Storage,
        /// `packs`.
        #[substorage(v0)]
        pack: PackComponent::Storage,
        /// The `Economy` of the packs' sales; written once by the owner.
        economy: ContractAddress,
        /// The `Missions` that holds the XP; written once by the owner.
        missions: ContractAddress,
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
        PurseEvent: PurseComponent::Event,
        #[flat]
        LevelEvent: LevelComponent::Event,
        #[flat]
        PackEvent: PackComponent::Event,
        EconomySet: EconomySet,
        MissionsSet: MissionsSet,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct EconomySet {
        pub economy: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MissionsSet {
        pub missions: ContractAddress,
    }

    // Constructor

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    // Entry points: each one call to a component

    #[abi(embed_v0)]
    impl AccountImpl of IAccount<ContractState> {
        fn purse(self: @ContractState, player_id: felt252) -> Purse {
            self.purse.load_account(player_id)
        }

        fn set_reporter(ref self: ContractState, reporter: ContractAddress, allowed: bool) {
            self.purse.set_reporter(reporter, allowed);
        }

        fn is_reporter(self: @ContractState, reporter: ContractAddress) -> bool {
            self.purse.is_reporter(reporter)
        }

        fn set_spender(ref self: ContractState, spender: ContractAddress, allowed: bool) {
            self.purse.set_spender(spender, allowed);
        }

        fn is_spender(self: @ContractState, spender: ContractAddress) -> bool {
            self.purse.is_spender(spender)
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

        fn economy(self: @ContractState) -> ContractAddress {
            self.economy.read()
        }

        /// The wiring's setter.
        fn set_missions(ref self: ContractState, missions: ContractAddress) {
            // [Check] The owner, once, a real address
            self.ownable.assert_only_owner();
            assert(self.missions.read().is_zero(), errors::MISSIONS_SET);
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS);
            // [Effect] Set it for good
            self.missions.write(missions);
            self.emit(MissionsSet { missions });
        }

        fn missions(self: @ContractState) -> ContractAddress {
            self.missions.read()
        }
    }

    /// The `Purse` port's remote side.
    #[abi(embed_v0)]
    impl IPurseImpl of IPurse<ContractState> {
        fn credit(ref self: ContractState, player_id: felt252, cobbles: u32) -> u64 {
            self.purse.assert_reporter(get_caller_address());
            self.purse.credit(player_id, cobbles)
        }

        fn spend_cobbles(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            self.purse.spend_cobbles(player_id, cobbles, reason)
        }
    }

    #[abi(embed_v0)]
    impl AccountLevelImpl of IAccountLevel<ContractState> {
        fn credit_xp(ref self: ContractState, player_id: felt252, source: u8, xp: u32) {
            self.level.credit_xp(player_id, source, xp);
        }

        fn player_level(self: @ContractState, player_id: felt252) -> PlayerLevel {
            self.level.player_level(player_id)
        }
    }

    #[abi(embed_v0)]
    impl AccountPacksImpl of IAccountPacks<ContractState> {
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
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        /// Replaces the class, keeping the storage (OpenZeppelin's `Upgraded`). The owner only.
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    // Ports

    /// The account slot, owned by `PurseComponent`.
    impl LedgerLocal of LedgerPort<ContractState> {
        #[inline(always)]
        fn account(self: @ContractState, player_id: felt252) -> Purse {
            self.purse.load_account(player_id)
        }

        #[inline(always)]
        fn set_account(ref self: ContractState, player_id: felt252, account: Purse) {
            self.purse.save_account(player_id, account);
        }
    }

    /// The purse, a sibling component: no syscall, the caller already checked.
    impl PurseLocal of PursePort<ContractState> {
        #[inline(always)]
        fn credit(ref self: ContractState, player_id: felt252, cobbles: u32) -> u64 {
            self.purse.credit(player_id, cobbles)
        }

        #[inline(always)]
        fn spend(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            self.purse.spend(player_id, cobbles, reason)
        }
    }

    /// The owner, and the purse's reporters.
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
            self.purse.assert_reporter(caller);
        }
    }

    /// The XP, in `Missions`' record (`set_missions`): a view for the level, one call for the XP of
    /// PvP.
    impl ExperienceRemote of ExperiencePort<ContractState> {
        fn xp(self: @ContractState, player_id: felt252) -> u32 {
            let missions = self.missions.read();
            assert(missions.is_non_zero(), errors::NO_MISSIONS);
            IExperienceDispatcher { contract_address: missions }.xp(player_id)
        }

        fn add_xp(ref self: ContractState, player_id: felt252, xp: u32, source: u8) {
            let missions = self.missions.read();
            assert(missions.is_non_zero(), errors::NO_MISSIONS);
            IExperienceDispatcher { contract_address: missions }.add_xp(player_id, xp, source);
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
            // The price, from the player straight to Economy (Account holds no USDC), in the token
            // Economy swaps; then the game's split. No referral to Economy or Account itself, as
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
}
