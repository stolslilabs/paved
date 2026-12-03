//! Challenge component: the paid and free games of `Challenge` (#1211, A7, moved out of
//! `systems/challenge.cairo`): the spawns (the pause, the wiring checks, the spawn's draw, the
//! purchase's referral rule and price, the mint), the moves and the report of a game over, the
//! wiring (`Missions`, `Economy`, `Collection`) and the emergency stop (G4). It names no other
//! contract: the engine, the draw, `Missions`, `Economy` and `Collection` are ports the host
//! implements (`paved::ports::{engine, draw, missions, purchase, mint}`), and the owner is the
//! `Access` port.
//!
//! Storage, flat, at the names `Challenge` held them under (no address moves): `missions`,
//! `guardian`, `spawn_paused`, `vrf_spawn_counts`, `economy`, `collection`. Events: the wiring's
//! and the pause's, at the names `Challenge` emitted them under (flat).

#[cfg(test)]
use starknet::storage::{StorageAsPath, StorageAsPointer, StoragePathEntry};

pub mod errors {
    pub const ZERO_TOKEN_ADDRESS: felt252 = 'Challenge: token is zero';
    pub const ZERO_MISSIONS_ADDRESS: felt252 = 'Challenge: missions is zero';
    pub const NO_ECONOMY: felt252 = 'Challenge: economy not set';
    pub const NO_COLLECTION: felt252 = 'Challenge: collection not set';
    pub const ECONOMY_SET: felt252 = 'Challenge: economy already set';
    pub const ZERO_ECONOMY: felt252 = 'Challenge: economy is zero';
    pub const COLLECTION_SET: felt252 = 'Challenge: collection is set';
    pub const ZERO_COLLECTION: felt252 = 'Challenge: collection is zero';
    pub const PAY_FAILED: felt252 = 'ERC20: pay failed';
    pub const SPAWN_PAUSED: felt252 = 'Challenge: spawn paused';
    pub const NOT_GUARDIAN: felt252 = 'Challenge: not guardian';
    pub const INVALID_POSITION: felt252 = 'Challenge: invalid position';
    pub const NO_REPORTER: felt252 = 'Challenge: no reporters';
}

/// The kinds of `Challenge`'s draws (`paved::vrf::draw_salt`): a spawn, salted with the player's
/// address and spawn count, and a move, salted with the game id and the id of the tile it queues.
pub const SPAWN_KIND: felt252 = 'CHALLENGE_SPAWN';
pub const MOVE_KIND: felt252 = 'CHALLENGE';

#[starknet::component]
pub mod ChallengeComponent {
    use core::num::traits::{Bounded, Zero};
    use paved::engine::MoveRandom;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::engine::EnginePort;
    use paved::ports::mint::MintPort;
    use paved::ports::missions::MissionsPort;
    use paved::ports::purchase::PurchasePort;
    use paved::quests::{achievement_entries, decode, is_free, quest_entries};
    use paved::systems::challenge::{
        CollectionSet, EconomySet, GuardianSet, MissionsSet, SpawnPaused, SpawnUnpaused, Wiring,
    };
    use paved::systems::economy::DAY;
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::vrf::draw_salt;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use super::{MOVE_KIND, SPAWN_KIND, errors};

    #[storage]
    pub struct Storage {
        /// The `Missions` a game over reports to; written by the constructor and `set_missions`.
        pub missions: ContractAddress,
        /// The address that may pause `spawn` (G4, P-42: appended); zero, no guardian. Written by
        /// `set_guardian` only: zero on a fresh deployment and after an in-place upgrade.
        pub guardian: ContractAddress,
        /// Whether `spawn` is paused (G4, P-42: appended); written by `pause_spawn` and
        /// `unpause_spawn` only: false on a fresh deployment and after an in-place upgrade.
        pub spawn_paused: bool,
        /// The spawns each player drew (#645, P-42: appended): the index of the player's next
        /// spawn draw, in its salt.
        pub vrf_spawn_counts: Map<ContractAddress, u32>,
        /// The `Economy` of the paid games (#1182, from `Setup`'s wiring); written once by
        /// `set_economy`.
        pub economy: ContractAddress,
        /// The `Collection` of the game NFTs (#1182, from `Setup`'s wiring); written once by
        /// `set_collection`.
        pub collection: ContractAddress,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        MissionsSet: MissionsSet,
        EconomySet: EconomySet,
        CollectionSet: CollectionSet,
        GuardianSet: GuardianSet,
        SpawnPaused: SpawnPaused,
        SpawnUnpaused: SpawnUnpaused,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Engine: EnginePort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Missions: MissionsPort<TContractState>,
        impl Purchase: PurchasePort<TContractState>,
        impl Mint: MintPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The constructor's: a token and a `Missions` (the token is `PayableComponent`'s).
        fn initialize(
            ref self: ComponentState<TContractState>,
            token_address: ContractAddress,
            missions: ContractAddress,
        ) {
            // [Check] Addresses are set
            assert(token_address.is_non_zero(), errors::ZERO_TOKEN_ADDRESS);
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            // [Effect] The reports' `Missions`
            self.missions.write(missions);
        }

        // Games

        /// A paid game at `stake`, its seed and first three tiles from the spawn's VRF draw
        /// (#645), bought and minted to its player.
        fn spawn(
            ref self: ComponentState<TContractState>,
            stake: u8,
            referrer: ContractAddress,
            min_out: u256,
        ) -> u32 {
            // [Check] Spawn is not paused (G4), before any call or transfer
            self.assert_spawn_open();
            // [Check] The wiring, both addresses set (`'Challenge: economy not set'`,
            // `'Challenge: collection not set'` until the owner sets them)
            let economy = self.economy_address();
            let collection = self.collection_address();
            // [Interaction] The spawn's draw
            let random = self.spawn_random();
            // [Effect] Spawn a game
            let mut contract = self.get_contract_mut();
            let (game_id, unit) = Engine::start(ref contract, Mode::Challenge, random, false);
            // [Interaction] The game is purchased
            self.purchase(economy, game_id, unit, stake, referrer, min_out);
            // [Interaction] The game is minted to its player, under its own id and no other
            self.mint(collection, game_id);
            game_id
        }

        /// A free game, marked free (`GameSpawned.price` 0), its seed drawn, for one credit of
        /// the caller on `Missions`, minted to its player.
        fn spawn_free(ref self: ComponentState<TContractState>) -> u32 {
            // [Check] Spawn is not paused (G4): the pause stops free games too
            self.assert_spawn_open();
            // [Check] The wiring: `Missions` and the collection, no economy
            let missions = self.missions_address();
            let collection = self.collection_address();
            // [Effect] Spawn a free game, its seed drawn
            let random = self.spawn_random();
            let mut contract = self.get_contract_mut();
            let (game_id, _) = Engine::start(ref contract, Mode::Challenge, random, true);
            // [Interaction] One credit of the caller spent for it (reverts without one)
            Missions::spend_credit(ref contract, missions, get_caller_address().into(), game_id);
            // [Interaction] The game is minted to its player
            self.mint(collection, game_id);
            game_id
        }

        /// A build of `game_id`: the position has its 8 neighbours in `u32` (0 and `u32::MAX`
        /// never have), checked before any read or write; the queue's draw by the engine after
        /// its one read of the game.
        #[inline(always)]
        fn build(
            ref self: ComponentState<TContractState>,
            game_id: u32,
            orientation: Orientation,
            x: u32,
            y: u32,
        ) {
            assert(
                x != 0 && y != 0 && x != Bounded::<u32>::MAX && y != Bounded::<u32>::MAX,
                errors::INVALID_POSITION,
            );
            let mut contract = self.get_contract_mut();
            let over = Engine::build(
                ref contract, game_id, orientation, x, y, MoveRandom::Drawn(MOVE_KIND),
            );
            self.report(game_id, over);
        }

        /// A discard of `game_id`, the queue's draw by the engine after its one read of the game.
        #[inline(always)]
        fn discard(ref self: ComponentState<TContractState>, game_id: u32) {
            let mut contract = self.get_contract_mut();
            let over = Engine::discard(ref contract, game_id, MoveRandom::Drawn(MOVE_KIND));
            self.report(game_id, over);
        }

        /// `game_id` surrendered by its player.
        #[inline(always)]
        fn surrender(ref self: ComponentState<TContractState>, game_id: u32) {
            let mut contract = self.get_contract_mut();
            let over = Engine::finish(ref contract, game_id);
            self.report(game_id, over);
        }

        /// The salt that the next spawn of `player` draws with.
        fn spawn_salt(self: @ComponentState<TContractState>, player: ContractAddress) -> felt252 {
            draw_salt(SPAWN_KIND, player.into(), self.vrf_spawn_counts.read(player))
        }

        // Wiring

        /// Sets the `Missions` reported to from now on: the owner only, never zero.
        fn set_missions(ref self: ComponentState<TContractState>, missions: ContractAddress) {
            // [Check] The owner, a real address
            Access::assert_owner(self.get_contract());
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            // [Effect] Report to it from the next game over on
            self.missions.write(missions);
            self.emit(MissionsSet { missions });
        }

        /// Sets the `Economy` of the paid games, once: the owner only, never zero.
        fn set_economy(ref self: ComponentState<TContractState>, economy: ContractAddress) {
            // [Check] The owner, once, a real address
            Access::assert_owner(self.get_contract());
            assert(self.economy.read().is_zero(), errors::ECONOMY_SET);
            assert(economy.is_non_zero(), errors::ZERO_ECONOMY);
            // [Effect] Set it for good
            self.economy.write(economy);
            self.emit(EconomySet { economy });
        }

        /// Sets the `Collection` of the games, once: the owner only, never zero.
        fn set_collection(ref self: ComponentState<TContractState>, collection: ContractAddress) {
            // [Check] The owner, once, a real address
            Access::assert_owner(self.get_contract());
            assert(self.collection.read().is_zero(), errors::COLLECTION_SET);
            assert(collection.is_non_zero(), errors::ZERO_COLLECTION);
            // [Effect] Set it for good
            self.collection.write(collection);
            self.emit(CollectionSet { collection });
        }

        fn wiring(self: @ComponentState<TContractState>) -> Wiring {
            Wiring { economy: self.economy.read(), collection: self.collection.read() }
        }

        // The emergency stop (G4)

        /// Sets the guardian: the owner only; zero means no guardian.
        fn set_guardian(ref self: ComponentState<TContractState>, guardian: ContractAddress) {
            // [Check] The owner
            Access::assert_owner(self.get_contract());
            // [Effect] The new guardian, or none
            self.guardian.write(guardian);
            self.emit(GuardianSet { guardian });
        }

        /// Pauses `spawn`: the guardian (never zero) or the owner. The owner arm needs no zero
        /// check: the owner is never zero (`OwnableComponent::set_owner`, and there is no
        /// renounce); if a renounce is ever added, keep a non-zero check on this side too.
        fn pause_spawn(ref self: ComponentState<TContractState>) {
            // [Check] The guardian or the owner
            let caller = get_caller_address();
            let guardian = self.guardian.read();
            assert(
                (guardian.is_non_zero() && caller == guardian)
                    || caller == Access::owner(self.get_contract()),
                errors::NOT_GUARDIAN,
            );
            // [Effect] Pause, once
            if !self.spawn_paused.read() {
                self.spawn_paused.write(true);
                self.emit(SpawnPaused { by: caller });
            }
        }

        /// Unpauses `spawn`: the owner only.
        fn unpause_spawn(ref self: ComponentState<TContractState>) {
            // [Check] The owner
            Access::assert_owner(self.get_contract());
            // [Effect] Unpause, once
            if self.spawn_paused.read() {
                self.spawn_paused.write(false);
                self.emit(SpawnUnpaused {});
            }
        }

        // Internals

        /// `spawn` and `spawn_free` are not paused (G4).
        #[inline(always)]
        fn assert_spawn_open(self: @ComponentState<TContractState>) {
            assert(!self.spawn_paused.read(), errors::SPAWN_PAUSED);
        }

        /// The spawn's VRF word (#645): salted with the caller and its spawn count, counted, so the
        /// salt is known before the transaction and no other player's spawn moves it; a reverted
        /// spawn counts nothing, so its retry draws the same. The engine's class is read once,
        /// after it, by `start`: without one the spawn reverts whole (`'Engine: class not set'`).
        fn spawn_random(ref self: ComponentState<TContractState>) -> felt252 {
            let player = get_caller_address();
            let index = self.vrf_spawn_counts.read(player);
            self.vrf_spawn_counts.write(player, index + 1);
            let mut contract = self.get_contract_mut();
            Draw::draw_random(ref contract, SPAWN_KIND, player.into(), index)
        }

        /// The `Missions` of the reports and the credits. With none (a zero slot: an in-place
        /// upgrade before `set_missions`) the call reverts (`'Challenge: missions is zero'`): a
        /// free spawn spawns nothing, and a move that ends a game reverts and leaves the game live
        /// until the owner sets it.
        #[inline(always)]
        fn missions_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let missions = self.missions.read();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            missions
        }

        /// The `Economy` of the wiring, read once per spawn or game over.
        #[inline(always)]
        fn economy_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let economy = self.economy.read();
            assert(economy.is_non_zero(), errors::NO_ECONOMY);
            economy
        }

        /// The `Collection` of the wiring.
        #[inline(always)]
        fn collection_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let collection = self.collection.read();
            assert(collection.is_non_zero(), errors::NO_COLLECTION);
            collection
        }

        /// The purchase of a Challenge game (economy.md section 1, P-31): `stake x unit` of the
        /// token go from the player straight to `Economy`, which splits them, in the same call,
        /// for this game's own id (`Purchase` port). `Economy` checks the stake (1 to 10) and the
        /// price. A referrer counts only if it is a non-zero address other than the payer (D-25:
        /// no registration) and other than the two protocol addresses `Challenge` knows,
        /// `Economy` and `Challenge` itself; any of those is ignored (no referral). Paid to
        /// `Economy`, the referral would be swept back into the margin and `Purchased` would count
        /// it twice; paid to `Challenge`, it would be stranded (nothing here transfers the token
        /// out).
        fn purchase(
            ref self: ComponentState<TContractState>,
            economy: ContractAddress,
            game_id: u32,
            unit: u256,
            stake: u8,
            referrer: ContractAddress,
            min_out: u256,
        ) {
            let player = get_caller_address();
            let referred = referrer.is_non_zero()
                && referrer != player
                && referrer != economy
                && referrer != get_contract_address();
            let referrer = if referred {
                referrer
            } else {
                Zero::zero()
            };
            let price = stake.into() * unit;
            let day = get_block_timestamp() / DAY;
            let mut contract = self.get_contract_mut();
            Purchase::purchase(
                ref contract, economy, game_id, player, day, stake, price, referrer, min_out,
            );
        }

        /// A game is a token (economy.md section 9): its id, minted to the caller, who is the
        /// player. The id is never an input: it is the id the spawn just drew, so no entry point
        /// lets a caller mint another one.
        #[inline(always)]
        fn mint(
            ref self: ComponentState<TContractState>, collection: ContractAddress, game_id: u32,
        ) {
            let mut contract = self.get_contract_mut();
            Mint::mint(ref contract, collection, get_caller_address(), game_id.into());
        }

        /// A game over (`over`, the tally of `paved::quests::encode`; 0 for a move that does not
        /// end the game, which reports nothing) makes one call to `Missions`, after the `GameOver`
        /// is emitted: the progress of the caller of the move, who is the game's player (the
        /// move reverted otherwise, `PlayableComponent`). Entries come from constants
        /// (`paved::quests`), so the report cannot revert for its content. Its score is then
        /// recorded by `Economy` (P-34). With no `Missions` or no `Economy` (a zero slot) the
        /// move reverts.
        ///
        /// A free game's game over (cobbles v1, 4.2) reports its achievement entries only, so no
        /// quest progress and no day or week of the ledger, and is not recorded by `Economy`,
        /// which never sold it.
        fn report(ref self: ComponentState<TContractState>, game_id: u32, over: u128) {
            if over != 0 {
                let player_id: felt252 = get_caller_address().into();
                let tally = decode(over, player_id);
                let missions = self.missions_address();
                let mut contract = self.get_contract_mut();
                if is_free(over) {
                    Missions::report(
                        ref contract,
                        missions,
                        player_id,
                        array![].span(),
                        achievement_entries(tally).span(),
                    );
                    return;
                }
                let economy = self.economy_address();
                Missions::report(
                    ref contract,
                    missions,
                    player_id,
                    quest_entries(tally).span(),
                    achievement_entries(tally).span(),
                );
                Purchase::record(ref contract, economy, game_id, tally.score);
            }
        }
    }
}

/// Test only: the addresses of the fields of `Challenge` dead since D-24, resolved through their
/// names in its storage, for the pin of the dead fields
/// (`tests::e2e::cold_paths_audit::test_daily_pins_the_dead_fields_by_name`, a name kept from
/// before D-23 on purpose: the docs cite it): `lobby_class`, then every member of the quests and of
/// the achievements, at the keys given. Re-exported as `Challenge::DeadFieldsTrait`.
#[cfg(test)]
#[generate_trait]
pub impl DeadFieldsImpl of DeadFieldsTrait {
    fn dead_addresses(
        self: @paved::systems::challenge::Challenge::ContractState,
        id: u32,
        player_id: felt252,
        reporter: starknet::ContractAddress,
    ) -> Array<felt252> {
        array![
            address_of(self.lobby_class.as_path()),
            address_of(self.quest.Quest_definitions.entry(id)),
            address_of(self.quest.Quest_tasks.entry(id)),
            address_of(self.quest.Quest_conditions.entry(id)),
            address_of(self.quest.Quest_progress.entry((player_id, id, 0))),
            address_of(self.quest.Quest_records.entry((player_id, id))),
            address_of(self.quest.Quest_held.entry((player_id, 0))),
            address_of(self.quest.Quest_reporters.entry(reporter)),
            address_of(self.achievement.Achievement_definitions.entry(id)),
            address_of(self.achievement.Achievement_extra_tasks.entry(id)),
            address_of(self.achievement.Achievement_reporters.entry(reporter)),
        ]
    }
}

#[cfg(test)]
fn address_of<T, +Drop<T>, +starknet::storage::StorageAsPointer<T>>(path: T) -> felt252 {
    starknet::storage_access::storage_address_from_base(path.as_ptr().__storage_pointer_address__)
        .into()
}
