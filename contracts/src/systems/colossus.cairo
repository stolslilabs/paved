//! `Colossus` (#1199, C7; `docs/architecture/colossus.md`, "On chain"): the weekly collective
//! event's shared site (`ColossusComponent`) and its calendar (`SchedulableComponent`, kind
//! `KIND_COLOSSUS`). Its boards are small enough to be read whole into memory, so it compiles no
//! structure state and makes no call to the `Engine` class: a closing is found by a walk of the
//! board (`colossus::stones`).
//!
//! Ports: `Draw` local (the VRF provider, the week's seed at its open); `PurseClaim` remote
//! (`Account`, which must allow `Colossus` as a reporter: a claim, one call).

use paved::colossus::packing::{Board, Builder, Place, Site};
use starknet::ContractAddress;

#[starknet::interface]
pub trait IColossus<TContractState> {
    /// Opens the current week's site `period`: the provider's `request_random(Colossus,
    /// Source::Salt(draw_salt(period)))` first in the multicall. Anyone, once. Returns its rings.
    fn open(ref self: TContractState, period: u32) -> u8;
    /// Draws the start of board `board` (0 the heart) of the current week's site. Anyone, once.
    /// Returns the stones of nobody it sets.
    fn raise(ref self: TContractState, period: u32, board: u32) -> u32;
    /// Lays card `card` (`3 d + s`, today's or yesterday's) of the caller's hand with
    /// `orientation` (1 to 4) at `(x, y)` of board `board`. Returns the stones it set.
    fn place(
        ref self: TContractState, board: u32, card: u8, orientation: u8, x: u32, y: u32,
    ) -> u32;
    /// The caller's tiers and top ten Cobbles of `periods`, one call to `Account`. Returns them.
    fn claim(ref self: TContractState, periods: Array<u32>) -> u32;
    /// A week's site.
    fn site(self: @TContractState, period: u32) -> Site;
    /// A week's seed (0: not opened).
    fn seed(self: @TContractState, period: u32) -> felt252;
    /// A board's counters.
    fn board(self: @TContractState, period: u32, board: u32) -> Board;
    /// A board's cells, rows from the south, west to east: 0 a hole, `0x7f` sealed, a tile's code
    /// `4 (plan - 1) + orientation`, plus `0x80` for a stone.
    fn cells(self: @TContractState, period: u32, board: u32) -> Array<u8>;
    /// A builder's week.
    fn builder(self: @TContractState, player: ContractAddress, period: u32) -> Builder;
    /// The top ten of a week, the first first.
    fn top(self: @TContractState, period: u32) -> Array<Place>;
    /// The plans of the three cards `player` receives on `day` of `period` (0: not opened).
    fn hand(self: @TContractState, player: ContractAddress, period: u32, day: u8) -> Array<u8>;
    /// The salt of the draw of `period`'s open.
    fn draw_salt(self: @TContractState, period: u32) -> felt252;
}

/// The wiring of `Colossus`, set by the owner.
#[starknet::interface]
pub trait IColossusAdmin<TContractState> {
    /// Sets the VRF provider: the owner only, never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
    /// Sets the `Account` the claims are paid on: the owner only, never zero. Emits `AccountSet`.
    fn set_account(ref self: TContractState, account: ContractAddress);
    fn account(self: @TContractState) -> ContractAddress;
}

/// Emitted by `Colossus` when its owner sets the `Account` of the claims.
#[derive(Drop, Debug, PartialEq, starknet::Event)]
pub struct AccountSet {
    pub account: ContractAddress,
}

pub mod errors {
    pub const ZERO_ACCOUNT: felt252 = 'Colossus: account is zero';
    pub const NO_ACCOUNT: felt252 = 'Colossus: account not set';
}

#[starknet::contract]
pub mod Colossus {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::colossus::packing::{Board, Builder, Place, Site};
    use paved::colossus::rules::{RATION, hand_plan};
    use paved::components::colossus::{ColossusComponent, DRAW_KIND};
    use paved::components::drawable::DrawableComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::schedulable::SchedulableComponent;
    use paved::ports::draw::DrawPort;
    use paved::ports::purse::{IPurseClaimDispatcher, IPurseClaimDispatcherTrait, PurseClaimPort};
    use paved::vrf::draw_salt;
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ClassHash, ContractAddress};
    use super::{AccountSet, IColossus, IColossusAdmin, errors};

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
    component!(path: SchedulableComponent, storage: schedulable, event: SchedulableEvent);
    #[abi(embed_v0)]
    impl SchedulableImpl = SchedulableComponent::SchedulableImpl<ContractState>;
    #[abi(embed_v0)]
    impl SchedulableAdminImpl =
        SchedulableComponent::SchedulableAdminImpl<ContractState>;
    component!(path: ColossusComponent, storage: colossus, event: ColossusEvent);
    impl ColossusInternalImpl = ColossusComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        #[substorage(v0)]
        schedulable: SchedulableComponent::Storage,
        #[substorage(v0)]
        colossus: ColossusComponent::Storage,
        /// The `Account` the claims are paid on (`PurseClaimRemote`).
        account: ContractAddress,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        DrawableEvent: DrawableComponent::Event,
        #[flat]
        SchedulableEvent: SchedulableComponent::Event,
        #[flat]
        ColossusEvent: ColossusComponent::Event,
        AccountSet: AccountSet,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    #[abi(embed_v0)]
    impl ColossusImpl of IColossus<ContractState> {
        fn open(ref self: ContractState, period: u32) -> u8 {
            self.colossus.open(period)
        }

        fn raise(ref self: ContractState, period: u32, board: u32) -> u32 {
            self.colossus.raise(period, board)
        }

        fn place(
            ref self: ContractState, board: u32, card: u8, orientation: u8, x: u32, y: u32,
        ) -> u32 {
            self.colossus.place(board, card, orientation, x, y)
        }

        fn claim(ref self: ContractState, periods: Array<u32>) -> u32 {
            self.colossus.claim(periods.span())
        }

        fn site(self: @ContractState, period: u32) -> Site {
            self.colossus.col_sites.read(period)
        }

        fn seed(self: @ContractState, period: u32) -> felt252 {
            self.colossus.col_seeds.read(period)
        }

        fn board(self: @ContractState, period: u32, board: u32) -> Board {
            self.colossus.col_boards.read((period, board))
        }

        fn cells(self: @ContractState, period: u32, board: u32) -> Array<u8> {
            self.colossus.cells_of(period, board)
        }

        fn builder(self: @ContractState, player: ContractAddress, period: u32) -> Builder {
            self.colossus.col_builders.read((player.into(), period))
        }

        fn top(self: @ContractState, period: u32) -> Array<Place> {
            self.colossus.top_of(period)
        }

        fn hand(self: @ContractState, player: ContractAddress, period: u32, day: u8) -> Array<u8> {
            let seed = self.colossus.col_seeds.read(period);
            let mut plans = array![];
            let mut slot: u8 = 0;
            while slot < RATION {
                plans
                    .append(
                        if seed == 0 {
                            0
                        } else {
                            hand_plan(seed, player.into(), day * RATION + slot)
                        },
                    );
                slot += 1;
            }
            plans
        }

        fn draw_salt(self: @ContractState, period: u32) -> felt252 {
            draw_salt(DRAW_KIND, period.into(), 0)
        }
    }

    #[abi(embed_v0)]
    impl ColossusAdminImpl of IColossusAdmin<ContractState> {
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
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.upgradeable.upgrade(new_class_hash);
        }
    }

    // Ports

    /// The VRF provider of `DrawableComponent`: one draw per open.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
        }
    }

    /// The `Account` of the wiring (`set_account`): one call per claim, no level asked.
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
