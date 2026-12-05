//! `Account`, what a player owns (#1182, Contracts v2 A4; `docs/architecture/contracts-v2.md`): the
//! Cobbles ledger (cobbles v1, P-61, `docs/architecture/cobbles-v1.md`), the level (#641) and the
//! cobble packs. Split from `Setup` with `Missions` (the quests and achievements); the skins went
//! to `Avatar`. The inventory, the Town Hall, the chests and the tile shop are here, so
//! a purchase or a chest never leaves it.
//!
//! This file holds the assembly only (`contracts-v2.md`, section 6): the records and the
//! interfaces its ABI names, the components, the storage and the events, the constructor, the
//! entry points (each one call to a component) and the ports:
//!
//! - `PurseComponent` (`components/purse.cairo`): the account slot of every player, the credit and
//!   the spend (the `Purse` port's owner, `paved::ports::purse`), the reporters who may credit and
//!   the spenders who may spend.
//! - `LevelComponent` (`components/level.cairo`): the XP, in the purse's slot with the cobbles,
//!   the level computed from it, and the spoils a reporter grants (`ISpoils`, #1185).
//! - `PackComponent` (`components/pack.cairo`): the cobble packs, sold through `Economy`.
//! - `StockComponent` (`components/stock.cairo`): the inventory, the tiles a player holds (#1186).
//! - `HallComponent` (`components/hall.cairo`): the founding, the Town Hall and the layout slots
//!   bought, in the purse's slot (#1186); the `Estate` port's owner (`paved::ports::estate`).
//! - `ShopComponent` (`components/shop.cairo`): the daily tile shop, its purchases in the purse's
//!   slot (#1188).
//! - `ChestComponent` (`components/chest.cairo`): the chests a game over grants (with the XP, one
//!   `Spoils` grant), opened with one VRF draw (`DrawableComponent`) and claimed into the
//!   inventory (#1187).
//!
//! Ports: `Ledger`, `Purse`, `Access`, `Stock`, `Draw` local; `Economy` (a pack's sale) remote. Its
//! callers:
//! `Missions` credits (claims, a Story star, a season's reward), `Avatar`, `Matchmaker` and
//! `Village` spend (`IPurse`).

pub use paved::chests::packing::{Chests, ChestsPacking};
pub use paved::level::curve::{
    LEVEL_CAP, LEVEL_STEP, MAX_GRANT_XP, STAR_XP, XP_ATTACK, XP_CAP, XP_STORY, attack_xp,
    level_floor, level_of,
};
pub use paved::packs::packing::{MAX_PACK_ID, PackPacking};
pub use paved::ports::purse::{
    IPurse, IPurseDispatcher, IPurseDispatcherTrait, IPurseSafeDispatcher,
    IPurseSafeDispatcherTrait,
};
pub use paved::purse::packing::PursePacking;
use starknet::ContractAddress;

/// A player's purse (one slot, key `player_id`): its cobbles, its XP (#1185, stopped at
/// `XP_CAP`), the offers of the daily tile shop it bought (#1188), its Town Hall's level and the
/// layout slots it bought (#1186): a purchase, an upgrade or a slot's purchase reads and writes
/// this one slot. Layout: `cobbles` [0, 64) · `xp` [64, 96) · `shop` [96, 128), the day of the
/// last tile bought times 8 plus the bitmap of that day's offers bought (`paved::shop::rules`) ·
/// `estate` [128, 136), one byte as stored: the Town Hall's level in its low 4 bits (0: no village
/// founded), the layout slots bought above them (`paved::estate::rules::hall_level`,
/// `hall_bought`). The lifetime counts, the free-game credits and the claimed achievements are
/// `Missions`' (`paved::systems::missions::Record`): a game over writes that one slot.
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Purse {
    pub cobbles: u64,
    pub xp: u32,
    pub estate: u8,
    pub shop: u32,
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

/// The village's estate (#1186, B2, `docs/architecture/village-v2.md`): the founding, the Town
/// Hall and the layout slots, for the caller. Each makes no call to another contract.
#[starknet::interface]
pub trait IAccountEstate<TContractState> {
    /// Founds the caller's village, once: the Town Hall at level 1 and the 8 tiles of the starter
    /// layout its address picks in the inventory. `Village.save_layout` saves the layout into slot
    /// 0 (the client sends both in one multicall, this call first). Emits `Founded`.
    fn found(ref self: TContractState);
    /// Raises the caller's Town Hall one level at `confirmed_price`, the price the page showed
    /// (`'Estate: not founded'`, `'Estate: max level'`, `'Estate: level too low'`, `'Estate: price
    /// changed'`, `'Setup: not enough cobbles'`, in that order). Emits `CobblesSpent`
    /// (`'TOWN_HALL'`) and `TownHallUpgraded`.
    fn upgrade_town_hall(ref self: TContractState, confirmed_price: u32);
    /// Buys the caller's layout slot `slot` (1 or 2) at `confirmed_price` (`'Estate: not
    /// founded'`, `'Estate: not a slot'`, `'Estate: slot open'`, `'Estate: price changed'`,
    /// `'Setup: not enough cobbles'`, in that order). Emits `CobblesSpent` (`'LAYOUT_SLOT'`) and
    /// `LayoutSlotBought`.
    fn buy_layout_slot(ref self: TContractState, slot: u8, confirmed_price: u32);
}

/// The chests (#1187, B3, `docs/architecture/village-rewards.md`): granted with a game over's
/// spoils (`paved::ports::spoils::ISpoils::grant`), opened and claimed by the caller. Opening makes
/// one call, the VRF's (the client puts `request_random(Account, Salt(draw_salt('CHEST', player,
/// opened)))` first in the multicall); claiming makes none.
#[starknet::interface]
pub trait IAccountChests<TContractState> {
    /// Opens the caller's oldest pending chest: its plans drawn, its Cobbles (if any) credited
    /// (`'Chest: chest open'`, `'Chest: no chest'`, in that order). Emits `ChestOpened`.
    fn open_chest(ref self: TContractState);
    /// Takes the plan `choice` (0 first) of the caller's open chest into its inventory
    /// (`'Chest: none open'`, `'Chest: invalid choice'`). Emits `ChestClaimed`.
    fn claim_chest(ref self: TContractState, choice: u8);
    /// A player's chests: the pending queue, the PvP chests granted today, the open chest.
    fn chests(self: @TContractState, player_id: felt252) -> Chests;
    /// Sets the VRF provider of the openings: the owner only, never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
}

/// The daily tile shop (#1188, B4, `docs/architecture/village-rewards.md`, section 11): 3 base
/// plans a day, the same for everyone, computed from the day (`paved::shop::rules::offers`, as
/// game-core's `shopOffers`); each bought once a day per player. A purchase makes no call.
#[starknet::interface]
pub trait IAccountShop<TContractState> {
    /// Buys offer `slot` (0 to 2) of `day`'s shop for the caller at `confirmed_price`, the price
    /// the page showed (`'Shop: closed'` for another day than today's, `'Shop: not a slot'`,
    /// `'Shop: price changed'`, `'Shop: bought'`, `'Setup: not enough cobbles'`, in that order):
    /// one copy of the plan into the inventory. Emits `CobblesSpent` (`'SHOP_TILE'`) and
    /// `TileBought`.
    fn buy_tile(ref self: TContractState, day: u32, slot: u8, confirmed_price: u32);
    /// The plans of `day`'s 3 offers, a byte each, slot 0 in the low byte (any day: the shop is
    /// predictable by design).
    fn shop_offers(self: @TContractState, day: u32) -> u32;
}

/// The player's XP and level (#641, #1185, `docs/architecture/xp-level.md`): credited by the
/// allowlisted reporters only (a Story star through `Missions`, a game over by
/// `paved::ports::spoils::ISpoils::grant`), stopped at `XP_CAP`; the level is computed from the
/// XP (`level_of`), never stored.
#[starknet::interface]
pub trait IAccountLevel<TContractState> {
    /// The XP and level of a player; level 1 at 0 XP; `next` is `floor` at `LEVEL_CAP`.
    fn player_level(self: @TContractState, player_id: felt252) -> PlayerLevel;
}

#[starknet::contract]
pub mod Account {
    // Imports

    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::chest::ChestComponent;
    use paved::components::drawable::DrawableComponent;
    use paved::components::hall::HallComponent;
    use paved::components::level::LevelComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::pack::PackComponent;
    use paved::components::payable::{IERC20Dispatcher, IERC20DispatcherTrait};
    use paved::components::purse::PurseComponent;
    use paved::components::shop::ShopComponent;
    use paved::components::stock::StockComponent;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::economy::EconomyPort;
    use paved::ports::estate::{Estate, IEstate};
    use paved::ports::facts::IFacts;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::purse::{IPurse, IPurseClaim, PursePort};
    use paved::ports::spoils::{ISpoils, SpoilsTrait};
    use paved::ports::stock::StockPort;
    pub use paved::purse::errors;
    use paved::systems::economy::{IEconomyDispatcher, IEconomyDispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ClassHash, ContractAddress, get_caller_address, get_contract_address};

    // Local imports

    use super::{
        Chests, IAccount, IAccountChests, IAccountEstate, IAccountLevel, IAccountPacks,
        IAccountShop, Pack, PlayerLevel, Purse,
    };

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
    component!(path: StockComponent, storage: stock, event: StockEvent);
    impl StockInternalImpl = StockComponent::InternalImpl<ContractState>;
    component!(path: HallComponent, storage: hall, event: HallEvent);
    impl HallInternalImpl = HallComponent::InternalImpl<ContractState>;
    component!(path: ChestComponent, storage: chest, event: ChestEvent);
    impl ChestInternalImpl = ChestComponent::InternalImpl<ContractState>;
    component!(path: ShopComponent, storage: shop, event: ShopEvent);
    impl ShopInternalImpl = ShopComponent::InternalImpl<ContractState>;
    component!(path: DrawableComponent, storage: drawable, event: DrawableEvent);
    #[abi(embed_v0)]
    impl DrawableImpl = DrawableComponent::DrawableImpl<ContractState>;
    impl DrawableInternalImpl = DrawableComponent::InternalImpl<ContractState>;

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
        /// `stock`.
        #[substorage(v0)]
        stock: StockComponent::Storage,
        /// No storage: the purse's slot.
        #[substorage(v0)]
        hall: HallComponent::Storage,
        /// `chests`.
        #[substorage(v0)]
        chest: ChestComponent::Storage,
        /// `day_offers`; a player's purchases are in the purse's slot.
        #[substorage(v0)]
        shop: ShopComponent::Storage,
        /// `vrf_provider`, `vrf_last_draw_tx`.
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        /// The `Economy` of the packs' sales; written once by the owner.
        economy: ContractAddress,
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
        #[flat]
        StockEvent: StockComponent::Event,
        #[flat]
        HallEvent: HallComponent::Event,
        #[flat]
        ChestEvent: ChestComponent::Event,
        #[flat]
        ShopEvent: ShopComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
        EconomySet: EconomySet,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct EconomySet {
        pub economy: ContractAddress,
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

    /// The `PurseClaim` port's remote side (#1197): an event's tier, paid at a minimum level.
    #[abi(embed_v0)]
    impl IPurseClaimImpl of IPurseClaim<ContractState> {
        fn credit_at_level(
            ref self: ContractState, player_id: felt252, cobbles: u32, level: u16,
        ) -> u64 {
            self.purse.assert_reporter(get_caller_address());
            self.purse.credit_at_level(player_id, cobbles, level)
        }
    }

    #[abi(embed_v0)]
    impl AccountLevelImpl of IAccountLevel<ContractState> {
        fn player_level(self: @ContractState, player_id: felt252) -> PlayerLevel {
            self.level.player_level(player_id)
        }
    }

    /// The `Spoils` port's remote side (#1185, #1187): one grant per game over, its XP and
    /// cobbles (the level checks the caller), then its chest.
    #[abi(embed_v0)]
    impl AccountSpoilsImpl of ISpoils<ContractState> {
        fn grant(ref self: ContractState, player_id: felt252, spoils: felt252) -> u64 {
            let spoils = SpoilsTrait::unpack(spoils);
            let cobbles = self.level.grant(player_id, spoils);
            self.chest.grant(player_id, spoils);
            cobbles
        }
    }

    #[abi(embed_v0)]
    impl AccountChestsImpl of IAccountChests<ContractState> {
        fn open_chest(ref self: ContractState) {
            self.chest.open_chest();
        }

        fn claim_chest(ref self: ContractState, choice: u8) {
            self.chest.claim_chest(choice);
        }

        fn chests(self: @ContractState, player_id: felt252) -> Chests {
            self.chest.chests(player_id)
        }

        /// The wiring's setter (`docs/architecture/contracts-v2.md`, section 6).
        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            // The owner; the component refuses zero
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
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
    impl AccountEstateImpl of IAccountEstate<ContractState> {
        fn found(ref self: ContractState) {
            self.hall.found();
        }

        fn upgrade_town_hall(ref self: ContractState, confirmed_price: u32) {
            self.hall.upgrade_town_hall(confirmed_price);
        }

        fn buy_layout_slot(ref self: ContractState, slot: u8, confirmed_price: u32) {
            self.hall.buy_layout_slot(slot, confirmed_price);
        }
    }

    #[abi(embed_v0)]
    impl AccountShopImpl of IAccountShop<ContractState> {
        fn buy_tile(ref self: ContractState, day: u32, slot: u8, confirmed_price: u32) {
            self.shop.buy_tile(day, slot, confirmed_price);
        }

        fn shop_offers(self: @ContractState, day: u32) -> u32 {
            self.shop.shop_offers(day)
        }
    }

    /// The `Facts` port's remote side (#1191): the tutorial's facts held here, a chest opened, a
    /// tile bought, the level; a view `Missions` reads at a tutorial step's claim.
    #[abi(embed_v0)]
    impl FactsImpl of IFacts<ContractState> {
        fn facts(self: @ContractState, player_id: felt252) -> u32 {
            self.level.facts(player_id, self.chest.chests(player_id).opened)
        }
    }

    /// The `Estate` port's remote side (#1186): `Village`'s one read.
    #[abi(embed_v0)]
    impl EstateImpl of IEstate<ContractState> {
        fn estate(self: @ContractState, player_id: felt252) -> Estate {
            self.hall.estate(player_id)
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

        #[inline(always)]
        fn debit(
            ref self: ContractState,
            player_id: felt252,
            ref account: Purse,
            cobbles: u32,
            reason: felt252,
        ) {
            self.purse.debit(player_id, ref account, cobbles, reason);
        }
    }

    /// The inventory, a sibling component (#1186).
    impl StockLocal of StockPort<ContractState> {
        #[inline(always)]
        fn add(ref self: ContractState, player_id: felt252, plan: u8, n: u16) -> u16 {
            self.stock.add(player_id, plan, n)
        }

        #[inline(always)]
        fn add_plans(ref self: ContractState, player_id: felt252, plans: u64, count: u8) {
            self.stock.add_plans(player_id, plans, count);
        }

        #[inline(always)]
        fn has_all(self: @ContractState, player_id: felt252, counts: Span<felt252>) -> bool {
            self.stock.has_all(player_id, counts)
        }

        #[inline(always)]
        fn inventory(self: @ContractState, player_id: felt252) -> Span<felt252> {
            self.stock.inventory(player_id)
        }
    }

    /// The VRF provider of `DrawableComponent` (#1187): a chest's opening.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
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
