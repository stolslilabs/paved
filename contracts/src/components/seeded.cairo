//! Seeded component (#1193, C1; `docs/architecture/contracts-v2.md`, section 17): the games of 38
//! cards that every player of a context shares, each game drawing them in its own order. The
//! Puzzle, the Joust's and the Tournament's games are one engine and one move body; what differs is
//! the context (`paved::trial::context`) and its organiser.
//!
//! - **A start** (`start(context)`) asks the context's organiser (`Organiser` port) to admit the
//!   caller, which answers the context's end; then the spawn's VRF word (`Draw` port, one draw per
//!   transaction) is the game's random, and its deck is withdrawn with the context's deck seed:
//!   Poseidon(kind, period, sub, secret), the secret the word of the context's first start, the
//!   seed written once. The game keeps its context and its end in `GameConfig`.
//! - **A move** (`build`, `discard`, `surrender`) is the engine's (`Engine` port), with no call
//!   and no read of its own: the engine refuses a move at or after the game's end (a surrender
//!   excepted, so that a game can always be closed).
//! - **A game's end** reads `GameConfig` once (its player, context and end) and, if the game ended
//!   before its context's end, records the score with the organiser; a game that ends after it is
//!   recorded nowhere.
//!
//! It names no other contract: the organisers are a port the host implements by the context's
//! kind (locally for the Puzzle, remotely for the others, at the addresses of `organisers`).
//!
//! Storage, flat: `seeds`, `spawn_counts`, `organisers`. Events: `TrialStarted`, `TrialOver`,
//! `OrganiserSet`.

/// The kinds of `Trial`'s draws (`paved::vrf::draw_salt`): a start, salted with the player's
/// address and start count, and a move, salted with the game id and the id of the tile it queues.
pub const SPAWN_KIND: felt252 = 'TRIAL_SPAWN';
pub const MOVE_KIND: felt252 = 'TRIAL';

pub mod errors {
    pub const UNKNOWN_KIND: felt252 = 'Trial: unknown kind';
    pub const WRONG_GAME: felt252 = 'Trial: wrong game id';
    pub const CONTEXT_OVER: felt252 = 'Trial: context is over';
}

#[starknet::component]
pub mod SeededComponent {
    use paved::engine::{MoveRandom, Seeding, assert_position};
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::engine::EnginePort;
    use paved::ports::organiser::OrganiserPort;
    use paved::quests::decode;
    use paved::store::StoreImpl;
    use paved::trial::context::{KIND_COUNT, boost_of, deck_seed, unpack};
    use paved::types::mode::Mode;
    use paved::types::orientation::Orientation;
    use paved::vrf::draw_salt;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::{MOVE_KIND, SPAWN_KIND, errors};

    #[storage]
    pub struct Storage {
        /// The deck seed of each context, written by its first start (0: no game yet).
        pub seeds: Map<u64, felt252>,
        /// The starts each player drew: the index of the player's next start draw, in its salt.
        pub spawn_counts: Map<ContractAddress, u32>,
        /// The organiser of each kind served remotely (`OrganiserRemote` of the host); set by the
        /// owner.
        pub organisers: Map<u8, ContractAddress>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        TrialStarted: TrialStarted,
        TrialOver: TrialOver,
        OrganiserSet: OrganiserSet,
    }

    /// A seeded game started: its context (`paved::trial::context`) and the context's deck seed.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TrialStarted {
        #[key]
        pub game_id: u32,
        #[key]
        pub player: ContractAddress,
        pub context: u64,
        pub deck_seed: felt252,
    }

    /// A seeded game over: its score, and whether it ended before its context's end and was
    /// recorded by the organiser.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TrialOver {
        #[key]
        pub game_id: u32,
        #[key]
        pub player: ContractAddress,
        pub context: u64,
        pub score: u32,
        pub recorded: bool,
    }

    /// The owner set the organiser of `kind` (zero: none).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OrganiserSet {
        #[key]
        pub kind: u8,
        pub organiser: ContractAddress,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Engine: EnginePort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Organiser: OrganiserPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// A game of `context` for the caller: admitted by the context's organiser, its random the
        /// start's VRF word, its deck the context's.
        fn start(ref self: ComponentState<TContractState>, context: u64) -> u32 {
            // [Check] A context of a known kind
            let fields = unpack(context);
            let player = get_caller_address();
            // [Check] The organiser admits the player to the next game, and says when it ends
            let game_id = StoreImpl::new().next_id();
            let mut contract = self.get_contract_mut();
            let ends_at = Organiser::enter(ref contract, player, context, game_id);
            assert(ends_at > get_block_timestamp(), errors::CONTEXT_OVER);
            // [Interaction] The start's draw, salted with the player and its start count
            let index = self.spawn_counts.read(player);
            self.spawn_counts.write(player, index + 1);
            let mut contract = self.get_contract_mut();
            let random = Draw::draw_random(ref contract, SPAWN_KIND, player.into(), index);
            // [Effect] The context's deck seed: its first start's, written once
            let mut seed = self.seeds.read(context);
            if seed == 0 {
                seed = deck_seed(fields, random);
                self.seeds.write(context, seed);
            }
            // [Effect] The game, its deck from the seed, its draws from its own random
            // [Info] The boost of the context's kind (a Joust's), kept in `GameConfig` with it
            let seeding = Seeding { deck_seed: seed, context, ends_at, boost: boost_of(fields) };
            let mut contract = self.get_contract_mut();
            let (started, _) = Engine::start(ref contract, Mode::Trial, random, false, seeding);
            assert(started == game_id, errors::WRONG_GAME);
            self.emit(TrialStarted { game_id, player, context, deck_seed: seed });
            game_id
        }

        /// A build of `game_id`: the position has its 8 neighbours in `u32`, checked before any
        /// read; the queue's draw by the engine after its one read of the game.
        #[inline(always)]
        fn build(
            ref self: ComponentState<TContractState>,
            game_id: u32,
            orientation: Orientation,
            x: u32,
            y: u32,
        ) {
            assert_position(x, y);
            let mut contract = self.get_contract_mut();
            let over = Engine::build(
                ref contract, game_id, orientation, x, y, MoveRandom::Drawn(MOVE_KIND),
            );
            self.over(game_id, over);
        }

        /// A discard of `game_id`.
        #[inline(always)]
        fn discard(ref self: ComponentState<TContractState>, game_id: u32) {
            let mut contract = self.get_contract_mut();
            let over = Engine::discard(ref contract, game_id, MoveRandom::Drawn(MOVE_KIND));
            self.over(game_id, over);
        }

        /// `game_id` surrendered by its player: allowed after its end, recorded only before.
        #[inline(always)]
        fn surrender(ref self: ComponentState<TContractState>, game_id: u32) {
            let mut contract = self.get_contract_mut();
            let over = Engine::finish(ref contract, game_id);
            self.over(game_id, over);
        }

        /// The salt that the next start of `player` draws with.
        fn spawn_salt(self: @ComponentState<TContractState>, player: ContractAddress) -> felt252 {
            draw_salt(SPAWN_KIND, player.into(), self.spawn_counts.read(player))
        }

        /// Sets the organiser of a kind served remotely: the owner only.
        fn set_organiser(
            ref self: ComponentState<TContractState>, kind: u8, organiser: ContractAddress,
        ) {
            Access::assert_owner(self.get_contract());
            assert(kind != 0 && kind <= KIND_COUNT, errors::UNKNOWN_KIND);
            self.organisers.write(kind, organiser);
            self.emit(OrganiserSet { kind, organiser });
        }

        /// A game over (`over`, the tally of `paved::quests::encode`; 0 while the game goes on):
        /// one read of `GameConfig`, and the score recorded by the organiser if the game ended
        /// before its context's end. The caller is the game's player (the move reverted
        /// otherwise).
        fn over(ref self: ComponentState<TContractState>, game_id: u32, over: u128) {
            if over == 0 {
                return;
            }
            let (player_id, context, ends_at) = StoreImpl::new().seeded_of(game_id);
            let score = decode(over, player_id).score;
            let now = get_block_timestamp();
            let recorded = now < ends_at;
            let player = get_caller_address();
            if recorded {
                let mut contract = self.get_contract_mut();
                Organiser::record(ref contract, player, context, game_id, score, now);
            }
            self.emit(TrialOver { game_id, player, context, score, recorded });
        }
    }
}
