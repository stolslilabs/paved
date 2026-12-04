// TEST ONLY: never deploy this contract. A host of `ChallengeComponent` (#1211, A7; #1178: a
// component is built and tested in a test host that implements its ports locally) for the snforge
// tests of `tests::challenge_component`. Every port is local and names no other contract:
//   * `Access`: an owner in its own storage.
//   * `Engine`: a fake engine. `start` numbers the games from 1 and returns the unit price set by
//     `set_unit`; `build`, `discard` and `finish` return the word set by `set_over` (a tally of
//     `paved::quests::encode`, 0 for a move that ends nothing). Each call emits what it was given.
//   * `Draw`: the word is `draw_salt(kind, key, index)`, so a test can predict it.
//   * `Missions`, `Purchase`, `Mint`: each call emits what it was given; `spend_credit` spends a
//     credit given by `give_credit`, and reverts as `Missions` does without one.

use paved::systems::challenge::Wiring;
use paved::types::orientation::Orientation;
use starknet::ContractAddress;

#[starknet::interface]
pub trait IChallengeHostMock<TContractState> {
    // The component's operations, as `Challenge`'s entry points call them
    fn spawn(ref self: TContractState, stake: u8, referrer: ContractAddress, min_out: u256) -> u32;
    fn spawn_free(ref self: TContractState) -> u32;
    fn build(ref self: TContractState, game_id: u32, orientation: Orientation, x: u32, y: u32);
    fn discard(ref self: TContractState, game_id: u32);
    fn surrender(ref self: TContractState, game_id: u32);
    fn spawn_salt(self: @TContractState, player: ContractAddress) -> felt252;
    fn set_missions(ref self: TContractState, missions: ContractAddress);
    fn set_economy(ref self: TContractState, economy: ContractAddress);
    fn set_collection(ref self: TContractState, collection: ContractAddress);
    fn wiring(self: @TContractState) -> Wiring;
    fn set_guardian(ref self: TContractState, guardian: ContractAddress);
    fn pause_spawn(ref self: TContractState);
    fn unpause_spawn(ref self: TContractState);
    // The local ports' knobs
    fn set_unit(ref self: TContractState, unit: u256);
    fn set_over(ref self: TContractState, over: u128);
    fn give_credit(ref self: TContractState, player_id: felt252);
    fn credits(self: @TContractState, player_id: felt252) -> u32;
}

#[starknet::contract]
pub mod ChallengeHostMock {
    use core::num::traits::Zero;
    use paved::components::challenge::ChallengeComponent;
    use paved::engine::MoveRandom;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::engine::EnginePort;
    use paved::ports::mint::MintPort;
    use paved::ports::missions::MissionsPort;
    use paved::ports::purchase::PurchasePort;
    use paved::quests::{achievement_entries, decode, is_free, quest_entries};
    use paved::systems::challenge::Wiring;
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::vrf::draw_salt;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address};
    use super::IChallengeHostMock;

    pub const NOT_OWNER: felt252 = 'Host: not owner';
    pub const NO_CREDIT: felt252 = 'Setup: no credit';
    pub const NO_REPORTER: felt252 = 'Host: no reporters';

    component!(path: ChallengeComponent, storage: challenge, event: ChallengeEvent);
    impl ChallengeInternalImpl = ChallengeComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        challenge: ChallengeComponent::Storage,
        owner: ContractAddress,
        games: u32,
        unit: u256,
        over: u128,
        credits: Map<felt252, u32>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        ChallengeEvent: ChallengeComponent::Event,
        Started: Started,
        Moved: Moved,
        Reported: Reported,
        CreditSpent: CreditSpent,
        Purchased: Purchased,
        Recorded: Recorded,
        Minted: Minted,
    }

    /// `Engine::start`: the mode (as `u8`), the spawn's word and whether the game is free.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Started {
        pub game_id: u32,
        pub mode: u8,
        pub random: felt252,
        pub free: bool,
    }

    /// `Engine::build` (`kind` 1), `discard` (2) or `finish` (3); `drawn` the kind of a
    /// `MoveRandom::Drawn` (0 for `finish`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Moved {
        pub game_id: u32,
        pub kind: u8,
        pub orientation: u8,
        pub x: u32,
        pub y: u32,
        pub drawn: felt252,
    }

    /// `Missions::report`: the number of quest and of achievement entries `Missions` builds.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Reported {
        pub missions: ContractAddress,
        pub player_id: felt252,
        pub quests: u32,
        pub achievements: u32,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CreditSpent {
        pub missions: ContractAddress,
        pub player_id: felt252,
        pub game_id: u32,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Purchased {
        pub economy: ContractAddress,
        pub game_id: u32,
        pub player: ContractAddress,
        pub day: u64,
        pub stake: u8,
        pub price: u256,
        pub referrer: ContractAddress,
        pub min_out: u256,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Recorded {
        pub economy: ContractAddress,
        pub game_id: u32,
        pub score: u32,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Minted {
        pub collection: ContractAddress,
        pub to: ContractAddress,
        pub token_id: u256,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        token: ContractAddress,
        missions: ContractAddress,
    ) {
        self.challenge.initialize(token, missions);
        self.owner.write(owner);
    }

    #[abi(embed_v0)]
    impl ChallengeHostMockImpl of IChallengeHostMock<ContractState> {
        fn spawn(
            ref self: ContractState, stake: u8, referrer: ContractAddress, min_out: u256,
        ) -> u32 {
            self.challenge.spawn(stake, referrer, min_out)
        }

        fn spawn_free(ref self: ContractState) -> u32 {
            self.challenge.spawn_free()
        }

        fn build(ref self: ContractState, game_id: u32, orientation: Orientation, x: u32, y: u32) {
            self.challenge.build(game_id, orientation, x, y);
        }

        fn discard(ref self: ContractState, game_id: u32) {
            self.challenge.discard(game_id);
        }

        fn surrender(ref self: ContractState, game_id: u32) {
            self.challenge.surrender(game_id);
        }

        fn spawn_salt(self: @ContractState, player: ContractAddress) -> felt252 {
            self.challenge.spawn_salt(player)
        }

        fn set_missions(ref self: ContractState, missions: ContractAddress) {
            self.challenge.set_missions(missions);
        }

        fn set_economy(ref self: ContractState, economy: ContractAddress) {
            self.challenge.set_economy(economy);
        }

        fn set_collection(ref self: ContractState, collection: ContractAddress) {
            self.challenge.set_collection(collection);
        }

        fn wiring(self: @ContractState) -> Wiring {
            self.challenge.wiring()
        }

        fn set_guardian(ref self: ContractState, guardian: ContractAddress) {
            self.challenge.set_guardian(guardian);
        }

        fn pause_spawn(ref self: ContractState) {
            self.challenge.pause_spawn();
        }

        fn unpause_spawn(ref self: ContractState) {
            self.challenge.unpause_spawn();
        }

        fn set_unit(ref self: ContractState, unit: u256) {
            self.unit.write(unit);
        }

        fn set_over(ref self: ContractState, over: u128) {
            self.over.write(over);
        }

        fn give_credit(ref self: ContractState, player_id: felt252) {
            self.credits.write(player_id, self.credits.read(player_id) + 1);
        }

        fn credits(self: @ContractState, player_id: felt252) -> u32 {
            self.credits.read(player_id)
        }
    }

    // Ports, all local

    impl AccessLocal of AccessPort<ContractState> {
        fn owner(self: @ContractState) -> ContractAddress {
            self.owner.read()
        }

        fn assert_owner(self: @ContractState) {
            assert(get_caller_address() == self.owner.read(), NOT_OWNER);
        }

        fn assert_reporter(self: @ContractState, caller: ContractAddress) {
            core::panic_with_felt252(NO_REPORTER)
        }
    }

    impl EngineLocal of EnginePort<ContractState> {
        fn start(
            ref self: ContractState,
            mode: Mode,
            random: felt252,
            free: bool,
            seeding: paved::engine::Seeding,
        ) -> (u32, u256) {
            let game_id = self.games.read() + 1;
            self.games.write(game_id);
            self.emit(Started { game_id, mode: mode.into(), random, free });
            (game_id, self.unit.read())
        }

        fn build(
            ref self: ContractState,
            game_id: u32,
            orientation: Orientation,
            x: u32,
            y: u32,
            random: MoveRandom,
        ) -> u128 {
            self.moved(game_id, 1, orientation.into(), x, y, drawn(random))
        }

        fn discard(ref self: ContractState, game_id: u32, random: MoveRandom) -> u128 {
            self.moved(game_id, 2, 0, 0, 0, drawn(random))
        }

        fn finish(ref self: ContractState, game_id: u32) -> u128 {
            self.moved(game_id, 3, 0, 0, 0, 0)
        }
    }

    impl DrawLocal of DrawPort<ContractState> {
        fn draw_random(
            ref self: ContractState, kind: felt252, key: felt252, index: u32,
        ) -> felt252 {
            draw_salt(kind, key, index)
        }
    }

    impl MissionsLocal of MissionsPort<ContractState> {
        fn report(
            ref self: ContractState, missions: ContractAddress, player_id: felt252, over: u128,
        ) {
            // The entries `Missions` builds from the tally (#1191)
            let tally = decode(over, player_id);
            let quests = if is_free(over) {
                0
            } else {
                quest_entries(tally).len()
            };
            let achievements = achievement_entries(tally).len();
            self.emit(Reported { missions, player_id, quests, achievements });
        }

        fn spend_credit(
            ref self: ContractState, missions: ContractAddress, player_id: felt252, game_id: u32,
        ) {
            let credits = self.credits.read(player_id);
            assert(credits.is_non_zero(), NO_CREDIT);
            self.credits.write(player_id, credits - 1);
            self.emit(CreditSpent { missions, player_id, game_id });
        }
    }

    impl PurchaseLocal of PurchasePort<ContractState> {
        fn purchase(
            ref self: ContractState,
            economy: ContractAddress,
            game_id: u32,
            player: ContractAddress,
            day: u64,
            stake: u8,
            price: u256,
            referrer: ContractAddress,
            min_out: u256,
        ) {
            self.emit(Purchased { economy, game_id, player, day, stake, price, referrer, min_out });
        }

        fn record(ref self: ContractState, economy: ContractAddress, game_id: u32, score: u32) {
            self.emit(Recorded { economy, game_id, score });
        }
    }

    impl MintLocal of MintPort<ContractState> {
        fn mint(
            ref self: ContractState,
            collection: ContractAddress,
            to: ContractAddress,
            token_id: u256,
        ) {
            self.emit(Minted { collection, to, token_id });
        }
    }

    #[generate_trait]
    impl FakeEngineImpl of FakeEngineTrait {
        fn moved(
            ref self: ContractState,
            game_id: u32,
            kind: u8,
            orientation: u8,
            x: u32,
            y: u32,
            drawn: felt252,
        ) -> u128 {
            self.emit(Moved { game_id, kind, orientation, x, y, drawn });
            self.over.read()
        }
    }

    fn drawn(random: MoveRandom) -> felt252 {
        match random {
            MoveRandom::Drawn(kind) => kind,
            MoveRandom::Given(_) => 0,
        }
    }
}
