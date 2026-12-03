//! `Arena`, the PvP attacks v2 (#1190, B6; `docs/architecture/pvp-attacks.md`): an unbounded board
//! round the defender's Town Hall, a deck of ceil(1.15 x S) tiles ordered by one VRF word, each
//! move played on the `Engine` class, stars at 80 / 90 / 100 % of the village's score. The rules
//! are `AttacksComponent`'s (`paved::attack`); this file is the assembly.
//!
//! The client puts `request_random(Arena, Salt(vrfSalt(ATTACK_KIND, attacker, id)))` first in the
//! multicall of `start`, `id` the attack's number (`attack(attacker).id + 1`); a move draws
//! nothing.

use paved::attack::packing::Attack;
pub use paved::attack::rules::{
    STATUS_FINISHED, STATUS_NONE, STATUS_OPEN, STATUS_SKIPPED, STATUS_SURRENDERED,
};
pub use paved::components::attacks::AttacksComponent::{ATTACK_KIND, NpcLevel};
use starknet::ContractAddress;

#[starknet::interface]
pub trait IArena<TContractState> {
    /// Starts the caller's attack on `defender`, the opponent it drew in `Matchmaker` (`search`,
    /// `next`; `'Matchmaker: not the drawn'` otherwise); no attack open (`'Arena: attack open'`).
    /// Two calls: the defender's snapshot (its active layout, or an NPC's Story level), then
    /// `Matchmaker.start_attack` (the shield, the hold). The deck is ordered by the start's VRF
    /// word; `AttackOpened`, and `TileDrawn` for the three tiles in view. A defender that cannot
    /// be attacked (no layout saved, an NPC with no level) is skipped: its match cancelled, the VRF
    /// word drawn, `AttackSkipped` (status `STATUS_SKIPPED`). Returns the attack's number.
    fn start(ref self: TContractState, defender: ContractAddress) -> u32;
    /// Plays the tile in hand of the caller's open attack (`'Arena: no attack'`): discarded, or
    /// built turned to `orientation` (1 to 4) at `(x, y)`, by the engine (`'Tile: already
    /// exists'`, `'Tile: no neighbors'`, `'Tile: cannot place'`). No call. Emits `AttackPlayed`,
    /// and `TileDrawn` for the tile entering the view; the last move ends the attack at the stars
    /// of its score (`AttackFinished`). Returns the stars once ended, 0 before.
    fn play(ref self: TContractState, discard: bool, orientation: u8, x: u32, y: u32) -> u8;
    /// Ends the caller's open attack at 0 stars, its score kept. Emits `AttackFinished`.
    fn surrender(ref self: TContractState);
    /// `attacker`'s last attack (id 0: none).
    fn attack(self: @TContractState, attacker: ContractAddress) -> Attack;
    /// The tiles in `attacker`'s view: the tile in hand and the next two (empty: no attack open).
    fn queue(self: @TContractState, attacker: ContractAddress) -> Array<u8>;
    fn npc_level(self: @TContractState, npc_id: u8) -> NpcLevel;
}

/// The wiring of `Arena`, set by the owner.
#[starknet::interface]
pub trait IArenaAdmin<TContractState> {
    /// Sets the systems `Arena` calls: `Matchmaker` (where it is an operator), `Village` and
    /// `Story`. None zero. Emits `WiringSet`.
    fn set_wiring(
        ref self: TContractState,
        matchmaker: ContractAddress,
        village: ContractAddress,
        story: ContractAddress,
    );
    fn wiring(self: @TContractState) -> (ContractAddress, ContractAddress, ContractAddress);
    fn set_vrf_provider(ref self: TContractState, provider: ContractAddress);
    /// Maps NPC village `npc_id` (1 to 255, `Matchmaker`'s) to Story level `level` of `campaign`;
    /// `campaign` 0 removes it. Emits `NpcLevelSet`.
    fn set_npc_level(ref self: TContractState, npc_id: u8, campaign: u8, level: u8);
}

#[starknet::contract]
pub mod Arena {
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_upgrades::UpgradeableComponent;
    use paved::attack::packing::Attack;
    use paved::components::attacks::AttacksComponent;
    use paved::components::attacks::AttacksComponent::NpcLevel;
    use paved::components::deckable::DeckableComponent;
    use paved::components::drawable::DrawableComponent;
    use paved::components::engine_host::EngineHostComponent;
    use paved::components::ownable::OwnableComponent;
    use paved::engine::{Board, IEngineDispatcherTrait, IEngineHost, ReplayMove, Replayed};
    use paved::events::Event as PavedEvent;
    use paved::matchmaker::crowns::Settlement;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::matchup::MatchupPort;
    use paved::ports::replay::ReplayPort;
    use paved::ports::snapshot::SnapshotPort;
    use paved::systems::matchmaker::{IMatchmakerDispatcher, IMatchmakerDispatcherTrait, Match};
    use paved::systems::story::{IStoryDispatcher, IStoryDispatcherTrait, StoryLevel};
    use paved::systems::village::{IVillageDispatcher, IVillageDispatcherTrait, Layout};
    use starknet::storage::StoragePointerReadAccess;
    use starknet::{ClassHash, ContractAddress};
    use super::{IArena, IArenaAdmin};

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
    component!(path: DeckableComponent, storage: deckable, event: DeckableEvent);
    impl DeckableInternalImpl = DeckableComponent::InternalImpl<ContractState>;
    component!(path: AttacksComponent, storage: attacks, event: AttacksEvent);
    impl AttacksInternalImpl = AttacksComponent::InternalImpl<ContractState>;
    component!(path: EngineHostComponent, storage: engine_host, event: EngineHostEvent);
    impl EngineHostInternalImpl = EngineHostComponent::InternalImpl<ContractState>;

    // Storage: flat components (`docs/architecture/upgrades.md`). The engine's games live in
    // `PavedStorage` (`paved::store`), under the node `selector!("paved")`: no member is `paved`.

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        #[substorage(v0)]
        upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        drawable: DrawableComponent::Storage,
        #[substorage(v0)]
        deckable: DeckableComponent::Storage,
        #[substorage(v0)]
        attacks: AttacksComponent::Storage,
        #[substorage(v0)]
        engine_host: EngineHostComponent::Storage,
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
        DeckableEvent: DeckableComponent::Event,
        #[flat]
        AttacksEvent: AttacksComponent::Event,
        #[flat]
        EngineHostEvent: EngineHostComponent::Event,
    }

    /// `engine_class`: the class of `Engine` the moves are played by (`set_engine_class`).
    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        matchmaker: ContractAddress,
        village: ContractAddress,
        story: ContractAddress,
        provider: ContractAddress,
        engine_class: ClassHash,
    ) {
        self.ownable.initialize(owner);
        self.attacks.set_wiring(matchmaker, village, story);
        self.drawable.set_provider(provider);
        self.engine_host.set_class(engine_class);
    }

    #[abi(embed_v0)]
    impl ArenaImpl of IArena<ContractState> {
        fn start(ref self: ContractState, defender: ContractAddress) -> u32 {
            self.attacks.start(defender)
        }

        fn play(ref self: ContractState, discard: bool, orientation: u8, x: u32, y: u32) -> u8 {
            self.attacks.play(discard, orientation, x, y)
        }

        fn surrender(ref self: ContractState) {
            self.attacks.surrender();
        }

        fn attack(self: @ContractState, attacker: ContractAddress) -> Attack {
            self.attacks.attack_of(attacker)
        }

        fn queue(self: @ContractState, attacker: ContractAddress) -> Array<u8> {
            self.attacks.queue(attacker)
        }

        fn npc_level(self: @ContractState, npc_id: u8) -> NpcLevel {
            self.attacks.npc_level(npc_id)
        }
    }

    #[abi(embed_v0)]
    impl ArenaAdminImpl of IArenaAdmin<ContractState> {
        fn set_wiring(
            ref self: ContractState,
            matchmaker: ContractAddress,
            village: ContractAddress,
            story: ContractAddress,
        ) {
            self.ownable.assert_only_owner();
            self.attacks.set_wiring(matchmaker, village, story);
        }

        fn wiring(self: @ContractState) -> (ContractAddress, ContractAddress, ContractAddress) {
            self.attacks.wiring()
        }

        fn set_vrf_provider(ref self: ContractState, provider: ContractAddress) {
            self.ownable.assert_only_owner();
            self.drawable.set_provider(provider);
        }

        fn set_npc_level(ref self: ContractState, npc_id: u8, campaign: u8, level: u8) {
            self.attacks.set_npc_level(npc_id, campaign, level);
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

    #[abi(embed_v0)]
    impl EngineHostImpl of IEngineHost<ContractState> {
        /// The class of `Engine` the moves are played by: the owner only, never zero, only a class
        /// that answers `ENGINE_VERSION` (`EngineHostComponent`). Emits `EngineClassSet`.
        fn set_engine_class(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            self.engine_host.set_class(class_hash);
        }

        fn engine_class(self: @ContractState) -> ClassHash {
            self.engine_host.engine_class.read()
        }
    }

    // Ports

    /// The owner (`OwnableComponent`); `Arena` has no reporters.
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
            core::panic_with_felt252('Arena: no reporter')
        }
    }

    /// The `Engine` class of `EngineHostComponent`: one library call per board or move.
    impl ReplayLocal of ReplayPort<ContractState> {
        #[inline(always)]
        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            self.engine_host.engine().replay(board, moves)
        }
    }

    /// The provider of `DrawableComponent`: one draw per transaction.
    impl DrawLocal of DrawPort<ContractState> {
        #[inline(always)]
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            self.drawable.draw_random(kind, key, index)
        }
    }

    /// The `Matchmaker` of the wiring, where `Arena` is an operator.
    impl MatchupRemote of MatchupPort<ContractState> {
        #[inline(always)]
        fn start(
            ref self: ContractState,
            matchmaker: ContractAddress,
            attacker: ContractAddress,
            defender: ContractAddress,
            playable: bool,
        ) -> Match {
            IMatchmakerDispatcher { contract_address: matchmaker }
                .start_attack(attacker, defender, playable)
        }

        #[inline(always)]
        fn settle(
            ref self: ContractState,
            matchmaker: ContractAddress,
            attacker: ContractAddress,
            stars: u8,
        ) -> Settlement {
            IMatchmakerDispatcher { contract_address: matchmaker }.settle(attacker, stars)
        }
    }

    /// The `Village` and the `Story` of the wiring: one view each.
    impl SnapshotRemote of SnapshotPort<ContractState> {
        #[inline(always)]
        fn layout(self: @ContractState, village: ContractAddress, player_id: felt252) -> Layout {
            IVillageDispatcher { contract_address: village }.active_layout(player_id)
        }

        #[inline(always)]
        fn level(
            self: @ContractState, story: ContractAddress, campaign: u8, level: u8,
        ) -> StoryLevel {
            IStoryDispatcher { contract_address: story }.level(campaign, level)
        }
    }
}
