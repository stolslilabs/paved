//! `Guild` (#1195, C3; `docs/architecture/social.md`, section 6, as built): the allegiances
//! (`GuildComponent`) and the redemption of their signed requests and invitations
//! (`SignedComponent`). Its rules are the component's and `paved::guild`.
//!
//! Ports: `PurseLevel` remote (`Account`'s `player_level` view) and `Standing` remote
//! (`Matchmaker`'s `league` view), each one call, made only when a guild's requirement or the
//! creation's level asks; `Roster` local (the Joust, #1196, comes into this contract), served to
//! other contracts by the view `IRoster::member`.

use starknet::ContractAddress;

/// The wiring of `Guild`, set by the owner.
#[starknet::interface]
pub trait IGuildWiring<TContractState> {
    /// The `Account` the levels are read from: never zero.
    fn set_account(ref self: TContractState, account: ContractAddress);
    fn account(self: @TContractState) -> ContractAddress;
    /// The `Matchmaker` the crowns are read from: never zero.
    fn set_matchmaker(ref self: TContractState, matchmaker: ContractAddress);
    fn matchmaker(self: @TContractState) -> ContractAddress;
}

pub mod errors {
    pub const ZERO_ADDRESS: felt252 = 'Guild: address is zero';
    pub const NO_ACCOUNT: felt252 = 'Guild: no account';
    pub const NO_MATCHMAKER: felt252 = 'Guild: no matchmaker';
}

#[starknet::contract]
pub mod Guild {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::guild::GuildComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::signed::SignedComponent;
    use paved::ports::purse::PurseLevelPort;
    use paved::ports::roster::RosterPort;
    use paved::ports::standing::StandingPort;
    use paved::systems::account::{IAccountLevelDispatcher, IAccountLevelDispatcherTrait};
    use paved::systems::matchmaker::{IMatchmakerDispatcher, IMatchmakerDispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ClassHash, ContractAddress};
    use super::{IGuildWiring, errors};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableImpl = OwnableComponent::OwnableImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;
    component!(path: SignedComponent, storage: signed, event: SignedEvent);
    component!(path: GuildComponent, storage: guild, event: GuildEvent);
    #[abi(embed_v0)]
    impl GuildImpl = GuildComponent::GuildImpl<ContractState>;
    #[abi(embed_v0)]
    impl RosterImpl = GuildComponent::RosterImpl<ContractState>;
    impl GuildInternalImpl = GuildComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        signed: SignedComponent::Storage,
        #[substorage(v0)]
        guild: GuildComponent::Storage,
        /// The `Account` of the levels (`PurseLevelRemote`).
        account: ContractAddress,
        /// The `Matchmaker` of the crowns (`StandingRemote`).
        matchmaker: ContractAddress,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        SignedEvent: SignedComponent::Event,
        #[flat]
        GuildEvent: GuildComponent::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    #[abi(embed_v0)]
    impl GuildWiringImpl of IGuildWiring<ContractState> {
        fn set_account(ref self: ContractState, account: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(account.is_non_zero(), errors::ZERO_ADDRESS);
            self.account.write(account);
        }

        fn account(self: @ContractState) -> ContractAddress {
            self.account.read()
        }

        fn set_matchmaker(ref self: ContractState, matchmaker: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(matchmaker.is_non_zero(), errors::ZERO_ADDRESS);
            self.matchmaker.write(matchmaker);
        }

        fn matchmaker(self: @ContractState) -> ContractAddress {
            self.matchmaker.read()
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

    /// `Account`'s `player_level` view: one call.
    impl PurseLevelRemote of PurseLevelPort<ContractState> {
        fn level(self: @ContractState, player: ContractAddress) -> u16 {
            let account = self.account.read();
            assert(account.is_non_zero(), errors::NO_ACCOUNT);
            IAccountLevelDispatcher { contract_address: account }.player_level(player.into()).level
        }
    }

    /// `Matchmaker`'s `league` view: one call.
    impl StandingRemote of StandingPort<ContractState> {
        fn league(self: @ContractState, player: ContractAddress) -> u8 {
            let matchmaker = self.matchmaker.read();
            assert(matchmaker.is_non_zero(), errors::NO_MATCHMAKER);
            IMatchmakerDispatcher { contract_address: matchmaker }.league(player).league
        }

        fn crowns(self: @ContractState, player: ContractAddress) -> u32 {
            let matchmaker = self.matchmaker.read();
            assert(matchmaker.is_non_zero(), errors::NO_MATCHMAKER);
            IMatchmakerDispatcher { contract_address: matchmaker }.league(player).crowns
        }
    }

    /// The guilds' own `Roster`, for the Joust (#1196) when it comes into this contract.
    impl RosterLocal of RosterPort<ContractState> {
        #[inline(always)]
        fn member(self: @ContractState, player: ContractAddress) -> felt252 {
            self.guild.roster(player)
        }
    }
}
