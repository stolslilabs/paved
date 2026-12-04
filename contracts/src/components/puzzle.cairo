//! Puzzle component (#1193, C1; `docs/architecture/puzzle-mode.md`, "As built"): the Puzzle's
//! organiser, local to `Trial`. Every player plays the day's 38 cards, as often as they like, one
//! game open at a time; the day's first place wins 250 Cobbles, claimed once the day is over.
//!
//! - `enter` (`Organiser` port, local: no call) admits a game of today's context only, when the
//!   player has no game of today open, and gives the player an id on their first game;
//! - `record` keeps the player's best of the day and the day's first place (`Leader`), each one
//!   felt, and gives the result its completion order (a counter), the last tie-break;
//! - `claim(days)` pays the prize of each day the caller led at its end, in one call to the purse
//!   (`Purse` port) for the batch.
//!
//! The standings are the indexer's, from `PuzzleRecorded`. Rules and slots: `paved::trial::puzzle`.
//! Storage, flat: `puzzle_entrants`, `puzzle_ids`, `puzzle_entrant_count`, `puzzle_order`,
//! `puzzle_leaders`.

#[starknet::component]
pub mod PuzzleComponent {
    use core::num::traits::Zero;
    use paved::ports::purse::PursePort;
    use paved::trial::context::Context;
    use paved::trial::puzzle::{
        Entrant, EntrantTrait, Leader, LeaderTrait, MAX_CLAIM_DAYS, PRIZE_COBBLES, day_end, day_of,
        errors,
    };
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};

    #[storage]
    pub struct Storage {
        /// Each player's slot (`Entrant`): their id, their open game, their best of a day.
        pub puzzle_entrants: Map<ContractAddress, Entrant>,
        /// The player of each id, for the leader's view.
        pub puzzle_ids: Map<u32, ContractAddress>,
        /// The ids given.
        pub puzzle_entrant_count: u32,
        /// The results recorded: the completion order of the last.
        pub puzzle_order: u64,
        /// Each day's first place (`Leader`).
        pub puzzle_leaders: Map<u32, Leader>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        PuzzleRecorded: PuzzleRecorded,
        PuzzlePrizeClaimed: PuzzlePrizeClaimed,
    }

    /// A game of `day` ranked: its score, time (the block of its last move) and completion order;
    /// `best`, it is the player's best of the day now; `leader`, the day's first place now.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PuzzleRecorded {
        #[key]
        pub day: u32,
        #[key]
        pub player: ContractAddress,
        pub game_id: u32,
        pub score: u32,
        pub time: u64,
        pub order: u64,
        pub best: bool,
        pub leader: bool,
    }

    /// The prize of `day` claimed by its winner.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PuzzlePrizeClaimed {
        #[key]
        pub player: ContractAddress,
        pub day: u32,
        pub cobbles: u32,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Purse: PursePort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Admits `player` to the game `game_id` of the Puzzle's `context`: today's, with no game
        /// of today open. Returns today's end.
        fn enter(
            ref self: ComponentState<TContractState>,
            player: ContractAddress,
            context: Context,
            game_id: u32,
        ) -> u64 {
            // [Check] Today's context, with no round
            assert(context.sub == 0, errors::NO_ROUND);
            let today = day_of(get_block_timestamp());
            assert(context.period >= today, errors::DAY_OVER);
            assert(context.period == today, errors::DAY_NOT_OPEN);
            // [Check] No game of today open
            let mut entrant = self.puzzle_entrants.read(player);
            assert(entrant.open_on(today) == 0, errors::GAME_OPEN);
            // [Effect] An id on the first game, then the game open
            if entrant.id == 0 {
                let id = self.puzzle_entrant_count.read() + 1;
                self.puzzle_entrant_count.write(id);
                self.puzzle_ids.write(id, player);
                entrant.id = id;
            }
            entrant.game = game_id;
            entrant.game_day = today;
            self.puzzle_entrants.write(player, entrant);
            day_end(today)
        }

        /// The game `game_id` of `player` ended before its day's end with `score` at `time`: its
        /// completion order, the player's best and the day's first place.
        fn record(
            ref self: ComponentState<TContractState>,
            player: ContractAddress,
            context: Context,
            game_id: u32,
            score: u32,
            time: u64,
        ) {
            let day = context.period;
            // [Effect] The completion order
            let order = self.puzzle_order.read() + 1;
            self.puzzle_order.write(order);
            // [Effect] The game closed, the player's best of the day
            let mut entrant = self.puzzle_entrants.read(player);
            if entrant.game == game_id {
                entrant.game = 0;
            }
            let best = entrant.improves(day, score);
            if best {
                entrant.best_day = day;
                entrant.best_score = score;
                entrant.best_time = time;
                entrant.best_order = order;
            }
            self.puzzle_entrants.write(player, entrant);
            // [Effect] The day's first place
            let leader = self.puzzle_leaders.read(day);
            let lead = leader.beaten_by(score);
            if lead {
                let first = Leader { id: entrant.id, score, time, order, claimed: false };
                self.puzzle_leaders.write(day, first);
            }
            self
                .emit(
                    PuzzleRecorded { day, player, game_id, score, time, order, best, leader: lead },
                );
        }

        /// Pays the caller the prize of each of `days` they won: each over, led by them at its
        /// end, not claimed. One call to the purse for the whole batch. Returns the Cobbles.
        fn claim(ref self: ComponentState<TContractState>, days: Span<u32>) -> u32 {
            // [Check] One to `MAX_CLAIM_DAYS` days
            let count = days.len();
            assert(count != 0, errors::NO_DAYS);
            assert(count <= MAX_CLAIM_DAYS, errors::TOO_MANY_DAYS);
            let player = get_caller_address();
            let id = self.puzzle_entrants.read(player).id;
            let today = day_of(get_block_timestamp());
            for day in days {
                let day = *day;
                // [Check] Over, won by the caller, not claimed
                assert(day < today, errors::DAY_NOT_OVER);
                let mut leader = self.puzzle_leaders.read(day);
                assert(id != 0 && leader.id == id, errors::NOT_WINNER);
                assert(!leader.claimed, errors::CLAIMED);
                // [Effect] Claimed
                leader.claimed = true;
                self.puzzle_leaders.write(day, leader);
                self.emit(PuzzlePrizeClaimed { player, day, cobbles: PRIZE_COBBLES });
            }
            // [Interaction] The prizes, in one credit
            let cobbles = PRIZE_COBBLES * count;
            let mut contract = self.get_contract_mut();
            Purse::credit(ref contract, player.into(), cobbles);
            cobbles
        }

        // Views

        /// The player's open game of today (0: none).
        fn open_game(self: @ComponentState<TContractState>, player: ContractAddress) -> u32 {
            self.puzzle_entrants.read(player).open_on(day_of(get_block_timestamp()))
        }

        /// The player's best of `day`: its score, time and order (0s for none). Only the player's
        /// last day with a result is kept: an earlier day's is the indexer's.
        fn best(
            self: @ComponentState<TContractState>, day: u32, player: ContractAddress,
        ) -> (u32, u64, u64) {
            let entrant = self.puzzle_entrants.read(player);
            if entrant.best_day != day || entrant.best_order == 0 {
                return (0, 0, 0);
            }
            (entrant.best_score, entrant.best_time, entrant.best_order)
        }

        /// The day's first place: the player (zero for none), the score, its time and order, and
        /// whether the prize was claimed. Read after the day's end, it is the day's winner.
        fn leader(
            self: @ComponentState<TContractState>, day: u32,
        ) -> (ContractAddress, u32, u64, u64, bool) {
            let leader = self.puzzle_leaders.read(day);
            let player = if leader.id == 0 {
                Zero::zero()
            } else {
                self.puzzle_ids.read(leader.id)
            };
            (player, leader.score, leader.time, leader.order, leader.claimed)
        }
    }
}
