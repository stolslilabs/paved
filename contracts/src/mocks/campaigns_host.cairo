// TEST ONLY: never deploy this contract. A host of `CampaignsComponent` (#1211, A7; #1178: a
// component is built and tested in a test host that implements its ports locally) for the snforge
// tests of `tests::campaigns_component`. Every port is local and names no other contract:
//   * `Access`: an owner in its own storage.
//   * `Replay`: a fake engine. It numbers the games from 1 and scores each run with the score set
//   by
//     `set_score`, and emits the board and the moves it was given (their counts, the first move).
//   * `Spoils`: emits the spoils it was given (one `SpoilsGranted` per grant), as a stand-in for
//     `Account.grant`, and counts the grants.

use paved::systems::story::{StoryCampaign, StoryLevel, StoryMove, StoryProgress, StoryTile};
use starknet::ContractAddress;

#[starknet::interface]
pub trait ICampaignsHostMock<TContractState> {
    // The component's operations, as `Story`'s entry points call them
    fn set_campaign(ref self: TContractState, campaign_id: u8, level_count: u8, unlock_average: u8);
    fn set_level(
        ref self: TContractState,
        campaign_id: u8,
        level_id: u8,
        plans: Span<u8>,
        starter: StoryTile,
        placed: Span<StoryTile>,
        target: u32,
    );
    fn submit_run(
        ref self: TContractState, campaign_id: u8, level_id: u8, moves: Span<StoryMove>,
    ) -> u8;
    fn set_account(ref self: TContractState, account: ContractAddress);
    fn campaign(self: @TContractState, campaign_id: u8) -> StoryCampaign;
    fn level(self: @TContractState, campaign_id: u8, level_id: u8) -> StoryLevel;
    fn progress(self: @TContractState, player_id: felt252, campaign_id: u8) -> StoryProgress;
    fn stars(self: @TContractState, player_id: felt252, campaign_id: u8, level_id: u8) -> u8;
    fn best_score(self: @TContractState, player_id: felt252, campaign_id: u8, level_id: u8) -> u32;
    // The local ports' knob
    fn set_score(ref self: TContractState, score: u32);
    fn grants(self: @TContractState) -> u32;
}

#[starknet::contract]
pub mod CampaignsHostMock {
    use paved::components::campaigns::CampaignsComponent;
    use paved::engine::{Board, ReplayMove, Replayed};
    use paved::ports::access::AccessPort;
    use paved::ports::replay::ReplayPort;
    use paved::ports::spoils::{Spoils, SpoilsPort};
    use paved::systems::story::{StoryCampaign, StoryLevel, StoryMove, StoryProgress, StoryTile};
    use starknet::storage::{
        StorageMapReadAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address};
    use super::ICampaignsHostMock;

    pub const NOT_OWNER: felt252 = 'Host: not owner';
    pub const NO_REPORTER: felt252 = 'Host: no reporters';

    component!(path: CampaignsComponent, storage: story, event: CampaignsEvent);
    impl CampaignsInternalImpl = CampaignsComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        story: CampaignsComponent::Storage,
        owner: ContractAddress,
        games: u32,
        score: u32,
        grants: u32,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        CampaignsEvent: CampaignsComponent::Event,
        ReplayCalled: ReplayCalled,
        SpoilsGranted: SpoilsGranted,
    }

    /// `Replay::replay`: the board's placed tiles, the moves, and the first move's plan.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ReplayCalled {
        pub game_id: u32,
        pub player_id: felt252,
        pub placed: u32,
        pub moves: u32,
        pub first_plan: u8,
    }

    /// `Spoils::grant`: the account of the wiring it would call, and what it was given.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SpoilsGranted {
        pub account: ContractAddress,
        pub player_id: felt252,
        pub xp: u32,
        pub chest: u8,
        pub source: u8,
        pub cobbles: u32,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress, account: ContractAddress) {
        self.story.initialize(account);
        self.owner.write(owner);
    }

    #[abi(embed_v0)]
    impl CampaignsHostMockImpl of ICampaignsHostMock<ContractState> {
        fn set_campaign(
            ref self: ContractState, campaign_id: u8, level_count: u8, unlock_average: u8,
        ) {
            self.story.set_campaign(campaign_id, level_count, unlock_average);
        }

        fn set_level(
            ref self: ContractState,
            campaign_id: u8,
            level_id: u8,
            plans: Span<u8>,
            starter: StoryTile,
            placed: Span<StoryTile>,
            target: u32,
        ) {
            self.story.set_level(campaign_id, level_id, plans, starter, placed, target);
        }

        fn submit_run(
            ref self: ContractState, campaign_id: u8, level_id: u8, moves: Span<StoryMove>,
        ) -> u8 {
            self.story.submit_run(campaign_id, level_id, moves)
        }

        fn set_account(ref self: ContractState, account: ContractAddress) {
            self.story.set_account(account);
        }

        fn grants(self: @ContractState) -> u32 {
            self.grants.read()
        }

        fn campaign(self: @ContractState, campaign_id: u8) -> StoryCampaign {
            self.story.campaign_of(campaign_id)
        }

        fn level(self: @ContractState, campaign_id: u8, level_id: u8) -> StoryLevel {
            self.story.level_of(campaign_id, level_id)
        }

        fn progress(self: @ContractState, player_id: felt252, campaign_id: u8) -> StoryProgress {
            self.story.progress_of(player_id, campaign_id)
        }

        fn stars(self: @ContractState, player_id: felt252, campaign_id: u8, level_id: u8) -> u8 {
            self.story.stars_of_level(player_id, campaign_id, level_id)
        }

        fn best_score(
            self: @ContractState, player_id: felt252, campaign_id: u8, level_id: u8,
        ) -> u32 {
            self.story.best_scores.read((player_id, campaign_id, level_id))
        }

        fn set_score(ref self: ContractState, score: u32) {
            self.score.write(score);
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

    impl ReplayLocal of ReplayPort<ContractState> {
        fn replay(ref self: ContractState, board: Board, moves: Span<ReplayMove>) -> Replayed {
            let game_id = self.games.read() + 1;
            self.games.write(game_id);
            let first_plan = match moves.get(0) {
                Option::Some(first) => *first.unbox().plan,
                Option::None => 0,
            };
            self
                .emit(
                    ReplayCalled {
                        game_id,
                        player_id: board.player_id,
                        placed: board.placed.len(),
                        moves: moves.len(),
                        first_plan,
                    },
                );
            Replayed { game_id, score: self.score.read(), last_tile: 0 }
        }
    }

    impl SpoilsLocal of SpoilsPort<ContractState> {
        fn grant(ref self: ContractState, player_id: felt252, spoils: Spoils) -> u64 {
            self.grants.write(self.grants.read() + 1);
            let account = self.story.account_address();
            self
                .emit(
                    SpoilsGranted {
                        account,
                        player_id,
                        xp: spoils.xp,
                        chest: spoils.chest,
                        source: spoils.source,
                        cobbles: spoils.cobbles,
                    },
                );
            0
        }
    }
}
