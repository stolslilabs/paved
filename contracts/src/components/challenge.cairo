//! Challenge component: the storage and rules of the paid game that are not the engine's (#1211,
//! A7, moved out of `systems/challenge.cairo`): the wiring (`Missions`, `Economy`, `Collection`),
//! the spawn pause and its guardian (G4), the players' spawn counts (the salt of a spawn's draw),
//! the mint of a game and the report of a game over. The purchase is `PayableComponent`'s; the
//! moves are `Engine`'s. `Challenge` keeps the entry points, its events and the order of the calls.
//! Storage, flat, at the names `Challenge` held them under (no address moves): `missions`,
//! `guardian`, `spawn_paused`, `vrf_spawn_counts`, `economy`, `collection`.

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
}

#[starknet::component]
pub mod ChallengeComponent {
    use core::num::traits::Zero;
    use paved::quests::{achievement_entries, decode, is_free, quest_entries};
    use paved::systems::collection::{ICollectionDispatcher, ICollectionDispatcherTrait};
    use paved::systems::economy::{IEconomyDispatcher, IEconomyDispatcherTrait};
    use paved::systems::missions::{IMissionsDispatcher, IMissionsDispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
    };
    use starknet::{ContractAddress, get_caller_address};
    use super::errors;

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
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        /// `spawn` and `spawn_free` are not paused (G4): the pause stops free games too.
        fn assert_spawn_open(self: @ComponentState<TContractState>) {
            assert(!self.spawn_paused.read(), errors::SPAWN_PAUSED);
        }

        /// The index of `player`'s next spawn draw, counted (#645): the salt is known before the
        /// transaction and no other player's spawn moves it; a reverted spawn counts nothing, so
        /// its retry draws the same.
        fn next_spawn(ref self: ComponentState<TContractState>, player: ContractAddress) -> u32 {
            let index = self.vrf_spawn_counts.read(player);
            self.vrf_spawn_counts.write(player, index + 1);
            index
        }

        /// The `Missions` of the reports and the credits. With none (a zero slot: an in-place
        /// upgrade before `set_missions`) the call reverts (`'Challenge: missions is zero'`): a
        /// free spawn spawns nothing, and a move that ends a game reverts and leaves the game live
        /// until the owner sets it.
        fn missions_dispatcher(self: @ComponentState<TContractState>) -> IMissionsDispatcher {
            let missions = self.missions.read();
            assert(missions.is_non_zero(), errors::ZERO_MISSIONS_ADDRESS);
            IMissionsDispatcher { contract_address: missions }
        }

        /// The `Economy` of the wiring, read once per spawn or game over (`'Challenge: economy not
        /// set'` until the owner sets it).
        fn economy_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let economy = self.economy.read();
            assert(economy.is_non_zero(), errors::NO_ECONOMY);
            economy
        }

        /// The `Collection` of the wiring (`'Challenge: collection not set'` until the owner sets
        /// it).
        fn collection_address(self: @ComponentState<TContractState>) -> ContractAddress {
            let collection = self.collection.read();
            assert(collection.is_non_zero(), errors::NO_COLLECTION);
            collection
        }

        /// A game is a token (economy.md section 9): its id, minted to the caller, who is the
        /// player. `Collection` accepts it from `Challenge` only, a plain mint with no receiver
        /// callback. The id is never an input: it is the id the spawn just drew, so no entry
        /// point lets a caller mint another one.
        fn mint(self: @ComponentState<TContractState>, collection: ContractAddress, game_id: u32) {
            ICollectionDispatcher { contract_address: collection }
                .mint(get_caller_address(), game_id.into());
        }

        /// A game over (`over`, the tally of `paved::quests::encode`; 0 for a move that does not
        /// end the game, which reports nothing) makes one call to `Missions`, after the `GameOver`
        /// is emitted: the progress of the caller of the move, who is the game's player (the
        /// move reverted otherwise, `PlayableComponent`). Entries come from constants
        /// (`paved::quests`), so the report cannot revert for its content. Its score is then
        /// recorded by `Economy` (P-34), whose address is `Challenge`'s own wiring (#1182). With no
        /// `Missions` or no `Economy` (a zero slot) the move reverts.
        ///
        /// A free game's game over (cobbles v1, 4.2) reports its achievement entries only, so no
        /// quest progress and no day or week of the ledger, and is not recorded by `Economy`,
        /// which never sold it.
        fn report(self: @ComponentState<TContractState>, game_id: u32, over: u128) {
            if over != 0 {
                let player_id: felt252 = get_caller_address().into();
                let tally = decode(over, player_id);
                let missions = self.missions_dispatcher();
                if is_free(over) {
                    missions.report(player_id, array![].span(), achievement_entries(tally).span());
                    return;
                }
                let economy = self.economy_address();
                missions
                    .report(
                        player_id, quest_entries(tally).span(), achievement_entries(tally).span(),
                    );
                IEconomyDispatcher { contract_address: economy }.record(game_id, tally.score);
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
