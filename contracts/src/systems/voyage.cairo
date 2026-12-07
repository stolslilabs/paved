//! `Voyage` (#1197, C5; `docs/architecture/expedition.md`, "On chain"): the week-long boards fed
//! day by day, one per player and week, on the `Engine` class: the Expedition
//! (`ExpeditionComponent`), its bags (`RationComponent`) and its calendar (`SchedulableComponent`,
//! kind `KIND_EXPEDITION`). The Masterpiece (#1198, C6) has a class of its own on the same
//! components (`systems/masterpiece.cairo`): both events in one class measured 77,957 CASM felts,
//! above the 73,728 line.
//!
//! Ports: `Replay` and `Draw` local (the `Engine` class, the VRF provider); `PurseClaim` remote
//! (`Account`, which must allow `Voyage` as a reporter: a tier's claim, one call).

use paved::expedition::packing::Board;
use starknet::ContractAddress;

#[starknet::interface]
pub trait IVoyage<TContractState> {
    /// Today's draw of the caller's Expedition board of `period` (the current week): the
    /// provider's `request_random(Voyage, Source::Salt(draw_salt(caller, period, day)))` first in
    /// the multicall. The board is made at its first open. Returns the cards drawn and lost.
    fn open(ref self: TContractState, period: u32) -> (u8, u8);
    /// Card `card` of the caller's hand laid with `orientation` (1 to 4) at `(x, y)`, or
    /// discarded (`orientation` 0), on its board of the current week, today drawn. Returns the
    /// week's total.
    fn play(ref self: TContractState, card: u8, orientation: u8, x: u32, y: u32) -> u32;
    /// The caller's tier of `period`, once it is over, at level 3. Returns the Cobbles.
    fn claim(ref self: TContractState, period: u32) -> u32;
    /// The board of `player` in `period` (`game_id` 0: none).
    fn board(self: @TContractState, player: ContractAddress, period: u32) -> Board;
    /// The bag of `period` (`ration::rules::bag`), 0 before its first draw.
    fn bag(self: @TContractState, period: u32) -> felt252;
    /// The salt of the draw of `player`'s open on `day` of `period`.
    fn draw_salt(self: @TContractState, player: ContractAddress, period: u32, day: u8) -> felt252;
}

/// The wiring of `Voyage`, set by the owner.
#[starknet::interface]
pub trait IVoyageAdmin<TContractState> {
    /// Sets the VRF provider: the owner only, never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
    /// Sets the `Account` the tiers are paid on: the owner only, never zero. Emits `AccountSet`.
    fn set_account(ref self: TContractState, account: ContractAddress);
    fn account(self: @TContractState) -> ContractAddress;
}

/// Emitted by `Voyage` when its owner sets the `Account` of the claims.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct AccountSet {
    pub account: ContractAddress,
}

pub mod errors {
    pub const ZERO_ACCOUNT: felt252 = 'Voyage: account is zero';
    pub const NO_ACCOUNT: felt252 = 'Voyage: account not set';
}

#[starknet::contract]
pub mod Voyage {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::drawable::DrawableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::expedition::ExpeditionComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::ration::RationComponent;
    use paved::components::schedulable::SchedulableComponent;
    use paved::engine::{
        Board as EngineBoard, IEngineDispatcherTrait, IEngineHost, ReplayMove, Replayed,
    };
    use paved::events::Event as PavedEvent;
    use paved::expedition::packing::Board;
    use paved::ports::draw::DrawPort;
    use paved::ports::purse::{IPurseClaimDispatcher, IPurseClaimDispatcherTrait, PurseClaimPort};
    use paved::ports::replay::ReplayPort;
    use paved::schedule::clock::KIND_EXPEDITION;
    use paved::store::StoreImpl;
    use paved::views::{BuilderView, GameView, IGameView, TileView, ViewsImpl};
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ClassHash, ContractAddress};
    use super::{AccountSet, IVoyage, IVoyageAdmin, errors};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: DrawableComponent, storage: drawable, event: DrawableEvent);
    #[abi(embed_v0)]
    impl DrawableImpl = DrawableComponent::DrawableImpl<ContractState>;
    impl DrawableInternalImpl = DrawableComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;
    component!(path: SchedulableComponent, storage: schedulable, event: SchedulableEvent);
    #[abi(embed_v0)]
    impl SchedulableImpl = SchedulableComponent::SchedulableImpl<ContractState>;
    #[abi(embed_v0)]
    impl SchedulableAdminImpl =
        SchedulableComponent::SchedulableAdminImpl<ContractState>;
    component!(path: RationComponent, storage: ration, event: RationEvent);
    impl RationInternalImpl = RationComponent::InternalImpl<ContractState>;
    component!(path: ExpeditionComponent, storage: expedition, event: ExpeditionEvent);
    impl ExpeditionInternalImpl = ExpeditionComponent::InternalImpl<ContractState>;

    // Storage, flat (a new contract). The boards' games live in `PavedStorage` (`paved::store`),
    // under the node `selector!("paved")`: no member here is named `paved`.

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
        #[substorage(v0)]
        schedulable: SchedulableComponent::Storage,
        #[substorage(v0)]
        ration: RationComponent::Storage,
        #[substorage(v0)]
        expedition: ExpeditionComponent::Storage,
        /// The `Account` the tiers are paid on (`PurseClaimRemote`).
        account: ContractAddress,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        PavedEvent: PavedEvent,
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
        #[flat]
        SchedulableEvent: SchedulableComponent::Event,
        #[flat]
        RationEvent: RationComponent::Event,
        #[flat]
        ExpeditionEvent: ExpeditionComponent::Event,
        AccountSet: AccountSet,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress, engine_class: ClassHash) {
        self.ownable.initialize(owner);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl VoyageImpl of IVoyage<ContractState> {
        fn open(ref self: ContractState, period: u32) -> (u8, u8) {
            self.expedition.open(period)
        }

        fn play(ref self: ContractState, card: u8, orientation: u8, x: u32, y: u32) -> u32 {
            self.expedition.play(card, orientation, x, y)
        }

        fn claim(ref self: ContractState, period: u32) -> u32 {
            self.expedition.claim(period)
        }

        fn board(self: @ContractState, player: ContractAddress, period: u32) -> Board {
            self.expedition.board_of(player.into(), period)
        }

        fn bag(self: @ContractState, period: u32) -> felt252 {
            self.ration.bags.read((KIND_EXPEDITION, period))
        }

        fn draw_salt(
            self: @ContractState, player: ContractAddress, period: u32, day: u8,
        ) -> felt252 {
            self.expedition.salt_of(player.into(), period, day)
        }
    }

    #[abi(embed_v0)]
    impl VoyageAdminImpl of IVoyageAdmin<ContractState> {
        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
        }

        fn set_account(ref self: ContractState, account: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(account.is_non_zero(), errors::ZERO_ACCOUNT);
            self.account.write(account);
            self.emit(AccountSet { account });
        }

        fn account(self: @ContractState) -> ContractAddress {
            self.account.read()
        }
    }

    #[abi(embed_v0)]
    impl EngineHostImpl of IEngineHost<ContractState> {
        fn set_engine_class(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.engine_host.set_class(class_hash);
        }

        fn engine_class(self: @ContractState) -> ClassHash {
            self.engine_host.engine_class.read()
        }
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    #[abi(embed_v0)]
    impl GameViewImpl of IGameView<ContractState> {
        fn game(self: @ContractState, game_id: u32) -> GameView {
            ViewsImpl::game(StoreImpl::new(), game_id)
        }

        fn tiles(self: @ContractState, game_id: u32, from: u32, count: u32) -> Array<TileView> {
            ViewsImpl::tiles(StoreImpl::new(), game_id, from, count)
        }

        fn builder(self: @ContractState, game_id: u32, player_id: felt252) -> BuilderView {
            ViewsImpl::builder(StoreImpl::new(), game_id, player_id)
        }

        fn initial_seed(self: @ContractState, game_id: u32) -> felt252 {
            ViewsImpl::initial_seed(StoreImpl::new(), starknet::get_contract_address(), game_id)
        }
    }

    // Ports

    /// The `Engine` class of `EngineHostComponent`: one library call per open that makes a board,
    /// one per move.
    impl ReplayLocal of ReplayPort<ContractState> {
        #[inline(always)]
        fn replay(
            ref self: ContractState, board: EngineBoard, moves: Span<ReplayMove>,
        ) -> Replayed {
            self.engine_host.engine().replay(board, moves)
        }
    }

    /// The VRF provider of `DrawableComponent`.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
        }
    }

    /// The `Account` of the wiring (`set_account`): one call per claim.
    impl PurseClaimRemote of PurseClaimPort<ContractState> {
        fn credit_at_level(
            ref self: ContractState, player_id: felt252, cobbles: u32, level: u16,
        ) -> u64 {
            let account = self.account.read();
            assert(account.is_non_zero(), errors::NO_ACCOUNT);
            IPurseClaimDispatcher { contract_address: account }
                .credit_at_level(player_id, cobbles, level)
        }
    }
}
