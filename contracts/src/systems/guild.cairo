//! `Guild` (#1195, C3; `docs/architecture/social.md`, section 6, as built): the allegiances
//! (`GuildComponent`) and the redemption of their signed requests and invitations
//! (`SignedComponent`); the Joust (#1196, C4; `docs/architecture/joust.md`, "On chain":
//! `JoustComponent`) on its calendar (`SchedulableComponent`), the organiser of `Trial`'s Joust
//! games. Its rules are the components' and `paved::guild`, `paved::joust`.
//!
//! Ports: `PurseLevel` remote (`Account`'s `player_level` view) and `Standing` remote
//! (`Matchmaker`'s `league` view), each one call, made only when a guild's requirement or the
//! creation's level asks; `Purse` remote (`Account`, which must allow `Guild` as a reporter: a
//! Joust claim); `Roster` local (the Joust's), served to other contracts by the view
//! `IRoster::member`; `Access`, `Draw` local (the owner, the pairing's VRF). It serves `Organiser`
//! to `Trial` (`IOrganiser`), whose wiring names it the organiser of the Joust's kind.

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
    /// The `Trial` whose Joust games' `enter` and `record` it takes. Emits `JoustTrialSet`.
    fn set_trial(ref self: TContractState, trial: ContractAddress);
    fn trial(self: @TContractState) -> ContractAddress;
    /// The VRF provider of the Joust's pairings: never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
}

pub mod errors {
    pub const ZERO_ADDRESS: felt252 = 'Guild: address is zero';
    pub const NO_ACCOUNT: felt252 = 'Guild: no account';
    pub const NO_MATCHMAKER: felt252 = 'Guild: no matchmaker';
    pub const NO_REPORTER: felt252 = 'Guild: no reporters';
}

#[starknet::contract]
pub mod Guild {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::drawable::DrawableComponent;
    use paved::components::guild::GuildComponent;
    use paved::components::joust::{IJoust, JoustComponent};
    use paved::components::ownable::OwnableComponent;
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::signed::SignedComponent;
    use paved::joust::packing::{
        BandDrawPacking, Jouster, JousterPacking, StandingPacking, Team, TeamPacking, Week,
        WeekPacking, band_key, team_key,
    };
    use paved::joust::rules::{BandDraw, Place};
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::organiser::IOrganiser;
    use paved::ports::purse::{IPurseDispatcher, IPurseDispatcherTrait, PurseLevelPort, PursePort};
    use paved::ports::roster::RosterPort;
    use paved::ports::standing::StandingPort;
    use paved::systems::account::{IAccountLevelDispatcher, IAccountLevelDispatcherTrait};
    use paved::systems::matchmaker::{IMatchmakerDispatcher, IMatchmakerDispatcherTrait};
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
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
    component!(path: JoustComponent, storage: joust, event: JoustEvent);
    impl JoustInternalImpl = JoustComponent::InternalImpl<ContractState>;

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
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        #[substorage(v0)]
        schedulable: SchedulableComponent::Storage,
        #[substorage(v0)]
        joust: JoustComponent::Storage,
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
        #[flat]
        DrawableEvent: DrawableComponent::Event,
        #[flat]
        SchedulableEvent: SchedulableComponent::Event,
        #[flat]
        JoustEvent: JoustComponent::Event,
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

        fn set_trial(ref self: ContractState, trial: ContractAddress) {
            self.joust.set_trial(trial);
        }

        fn trial(self: @ContractState) -> ContractAddress {
            self.joust.joust_trial.read()
        }

        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
        }
    }

    #[abi(embed_v0)]
    impl JoustImpl of IJoust<ContractState> {
        fn register(ref self: ContractState, guild_id: u32) -> u32 {
            self.joust.register(guild_id)
        }

        fn pair(ref self: ContractState, week: u32) -> felt252 {
            self.joust.pair(week)
        }

        fn settle(ref self: ContractState, week: u32, guild_id: u32) -> u8 {
            self.joust.settle(week, guild_id)
        }

        fn claim(ref self: ContractState, week: u32) -> u32 {
            self.joust.claim(week)
        }

        fn pair_salt(self: @ContractState, week: u32) -> felt252 {
            self.joust.pair_salt(week)
        }

        fn joust_week(self: @ContractState, week: u32) -> Week {
            self.joust.joust_weeks.read(week)
        }

        fn band_count(self: @ContractState, week: u32, band: u8) -> u32 {
            self.joust.joust_counts.read(band_key(week, band))
        }

        fn band_draw(self: @ContractState, week: u32, band: u8) -> BandDraw {
            self.joust.joust_draws.read(band_key(week, band))
        }

        fn team(self: @ContractState, week: u32, guild_id: u32) -> Team {
            self.joust.joust_teams.read(team_key(week, guild_id))
        }

        fn top(self: @ContractState, week: u32, guild_id: u32) -> Array<Place> {
            self.joust.top(week, guild_id)
        }

        fn jouster(self: @ContractState, player: ContractAddress, week: u32) -> Jouster {
            self.joust.joust_jousters.read((player, week))
        }

        fn rating(self: @ContractState, guild_id: u32) -> i32 {
            self.joust.joust_standings.read(guild_id).rating
        }

        fn opponent_of(self: @ContractState, week: u32, guild_id: u32) -> u32 {
            self.joust.opponent_of(week, guild_id)
        }
    }

    #[abi(embed_v0)]
    impl OrganiserImpl of IOrganiser<ContractState> {
        fn enter(ref self: ContractState, player: ContractAddress, entry: felt252) -> u64 {
            self.joust.enter(player, entry)
        }

        fn record(ref self: ContractState, player: ContractAddress, result: felt252) {
            self.joust.record(player, result);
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

    /// The owner (`OwnableComponent`); `Guild` has no reporters.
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
            core::panic_with_felt252(errors::NO_REPORTER)
        }
    }

    /// The VRF provider of `DrawableComponent`: the Joust's pairings.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
        }
    }

    /// The `Account` of the wiring: one call for a Joust claim.
    impl PurseRemote of PursePort<ContractState> {
        fn credit(ref self: ContractState, player_id: felt252, cobbles: u32) -> u64 {
            let account = self.account.read();
            assert(account.is_non_zero(), errors::NO_ACCOUNT);
            IPurseDispatcher { contract_address: account }.credit(player_id, cobbles)
        }

        fn spend(
            ref self: ContractState, player_id: felt252, cobbles: u32, reason: felt252,
        ) -> u64 {
            core::panic_with_felt252(errors::NO_ACCOUNT)
        }
    }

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

    /// The guilds' own `Roster`, for the Joust (#1196): no call.
    impl RosterLocal of RosterPort<ContractState> {
        #[inline(always)]
        fn member(self: @ContractState, player: ContractAddress) -> felt252 {
            self.guild.roster(player)
        }
    }
}
