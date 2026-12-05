//! `Tournament` (#1194, C2; `docs/architecture/tournament.md`, "On chain"): the weekly knockout
//! (`TournamentComponent`) on its calendar (`SchedulableComponent`), the organiser of `Trial`'s
//! Tournament games. Its rules are the component's and `paved::tournament`.
//!
//! Ports: `Access`, `Draw` local; `Standing` remote (`Matchmaker`'s `league` view, one call at
//! registration); `Purse` remote (`Account`, which must allow `Tournament` as a reporter: the
//! claim). It serves `Organiser` to `Trial` (`IOrganiser`), whose wiring names it the organiser of
//! the Tournament's kind.

use paved::tournament::packing::{Entrant, GroupDraw};
use paved::tournament::rules::Duel;
use starknet::ContractAddress;

#[starknet::interface]
pub trait ITournament<TContractState> {
    /// Registers the caller for this week, on its day 0, in their league's group (one read of
    /// `Matchmaker`). Returns the week.
    fn register(ref self: TContractState) -> u32;
    /// Draws `week`, once its registration is closed: anyone, once, in a transaction of its own
    /// with the provider's `request_random(Tournament, Source::Salt(draw_salt(week)))` first.
    /// Returns the week's word.
    fn draw(ref self: TContractState, week: u32) -> felt252;
    /// Pays the caller's run of `week` once it is over: the Cobbles of the last round reached, for
    /// a player who played a game. Returns the Cobbles.
    fn claim(ref self: TContractState, week: u32) -> u32;
    /// The salt of `week`'s draw.
    fn draw_salt(self: @TContractState, week: u32) -> felt252;
    /// A player's slot of `week`.
    fn entrant(self: @TContractState, player: ContractAddress, week: u32) -> Entrant;
    /// Where a registered player plays `week`: the group played in, the bracket, the seat and the
    /// bracket's players; zeros before the draw.
    fn place_of(self: @TContractState, player: ContractAddress, week: u32) -> (u8, u32, u8, u32);
    /// The players registered in `group` for `week`.
    fn count(self: @TContractState, week: u32, group: u8) -> u32;
    /// The word of `week` (0: not drawn).
    fn word(self: @TContractState, week: u32) -> felt252;
    /// `group`'s draw of `week`.
    fn group_draw(self: @TContractState, week: u32, group: u8) -> GroupDraw;
    /// The game played from `side` (the node of level `round - 1`) of `bracket` of group `into`.
    fn duel(self: @TContractState, week: u32, into: u8, bracket: u32, round: u8, side: u8) -> Duel;
}

/// The wiring of `Tournament`, set by the owner.
#[starknet::interface]
pub trait ITournamentWiring<TContractState> {
    /// The `Trial` whose `enter` and `record` it takes. Emits `TournamentTrialSet`.
    fn set_trial(ref self: TContractState, trial: ContractAddress);
    fn trial(self: @TContractState) -> ContractAddress;
    /// The `Matchmaker` the leagues are read from: never zero.
    fn set_matchmaker(ref self: TContractState, matchmaker: ContractAddress);
    fn matchmaker(self: @TContractState) -> ContractAddress;
    /// The `Account` the Cobbles are credited on: never zero.
    fn set_account(ref self: TContractState, account: ContractAddress);
    fn account(self: @TContractState) -> ContractAddress;
    /// The VRF provider of the draws: never zero. Emits `VrfProviderSet`.
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
}

pub mod errors {
    pub const ZERO_ADDRESS: felt252 = 'Tournament: address is zero';
    pub const NO_MATCHMAKER: felt252 = 'Tournament: no matchmaker';
    pub const NO_ACCOUNT: felt252 = 'Tournament: no account';
    pub const NO_REPORTER: felt252 = 'Tournament: no reporters';
}

#[starknet::contract]
pub mod Tournament {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::components::drawable::DrawableComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::tournament::TournamentComponent;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::organiser::IOrganiser;
    use paved::ports::purse::{IPurseDispatcher, IPurseDispatcherTrait, PursePort};
    use paved::ports::standing::StandingPort;
    use paved::systems::matchmaker::{IMatchmakerDispatcher, IMatchmakerDispatcherTrait};
    use paved::tournament::packing::{DuelPacking, Entrant, GroupDraw, duel_key, group_key};
    use paved::tournament::rules::Duel;
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ClassHash, ContractAddress};
    use super::{ITournament, ITournamentWiring, errors};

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
    component!(path: TournamentComponent, storage: tournament, event: TournamentEvent);
    impl TournamentInternalImpl = TournamentComponent::InternalImpl<ContractState>;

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
        tournament: TournamentComponent::Storage,
        /// The `Matchmaker` of the leagues (`StandingRemote`).
        matchmaker: ContractAddress,
        /// The `Account` of the Cobbles (`PurseRemote`).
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
        TournamentEvent: TournamentComponent::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress) {
        self.ownable.initialize(owner);
    }

    #[abi(embed_v0)]
    impl TournamentImpl of ITournament<ContractState> {
        fn register(ref self: ContractState) -> u32 {
            self.tournament.register()
        }

        fn draw(ref self: ContractState, week: u32) -> felt252 {
            self.tournament.draw(week)
        }

        fn claim(ref self: ContractState, week: u32) -> u32 {
            self.tournament.claim(week)
        }

        fn draw_salt(self: @ContractState, week: u32) -> felt252 {
            self.tournament.draw_salt(week)
        }

        fn entrant(self: @ContractState, player: ContractAddress, week: u32) -> Entrant {
            self.tournament.tournament_entrants.read((player, week))
        }

        fn place_of(
            self: @ContractState, player: ContractAddress, week: u32,
        ) -> (u8, u32, u8, u32) {
            self.tournament.place_of(player, week)
        }

        fn count(self: @ContractState, week: u32, group: u8) -> u32 {
            self.tournament.tournament_counts.read(group_key(week, group))
        }

        fn word(self: @ContractState, week: u32) -> felt252 {
            self.tournament.tournament_words.read(week)
        }

        fn group_draw(self: @ContractState, week: u32, group: u8) -> GroupDraw {
            self.tournament.tournament_draws.read(group_key(week, group))
        }

        fn duel(
            self: @ContractState, week: u32, into: u8, bracket: u32, round: u8, side: u8,
        ) -> Duel {
            self.tournament.tournament_duels.read(duel_key(week, into, bracket, round, side))
        }
    }

    #[abi(embed_v0)]
    impl OrganiserImpl of IOrganiser<ContractState> {
        fn enter(ref self: ContractState, player: ContractAddress, entry: felt252) -> u64 {
            self.tournament.enter(player, entry)
        }

        fn record(ref self: ContractState, player: ContractAddress, result: felt252) {
            self.tournament.record(player, result);
        }
    }

    #[abi(embed_v0)]
    impl TournamentWiringImpl of ITournamentWiring<ContractState> {
        fn set_trial(ref self: ContractState, trial: ContractAddress) {
            self.tournament.set_trial(trial);
        }

        fn trial(self: @ContractState) -> ContractAddress {
            self.tournament.tournament_trial.read()
        }

        fn set_matchmaker(ref self: ContractState, matchmaker: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(matchmaker.is_non_zero(), errors::ZERO_ADDRESS);
            self.matchmaker.write(matchmaker);
        }

        fn matchmaker(self: @ContractState) -> ContractAddress {
            self.matchmaker.read()
        }

        fn set_account(ref self: ContractState, account: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(account.is_non_zero(), errors::ZERO_ADDRESS);
            self.account.write(account);
        }

        fn account(self: @ContractState) -> ContractAddress {
            self.account.read()
        }

        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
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

    /// The owner (`OwnableComponent`); `Tournament` has no reporters.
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

    /// The VRF provider of `DrawableComponent`.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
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

    /// The `Account` of the wiring: one call for a claim.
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
}
