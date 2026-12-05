//! Tournament component (#1194, C2; `docs/architecture/tournament.md`, "On chain"): the weekly
//! knockout in brackets of 64 by league group, with a bracket that is never stored.
//!
//! - `register` (day 0 of an open week): the player's league by one read of `Matchmaker`
//!   (`Standing` port), their group (`rules::league_group`) and the group's next index; one felt
//!   per player and week (`Entrant`), one counter per group and week.
//! - `draw(week)`, once registration is closed, by anyone, in a transaction of its own: the week's
//!   VRF word (`Draw` port), the groups' carry (`rules::groups`, nine counters) and each played
//!   group's shuffle (`rules::shuffle`), one felt per group with a player (`GroupDraw`).
//! - `enter` (`Organiser` port, remote: `Trial`'s start of a round's game): the player's bracket
//!   and seat from their index (`rules::position`, `rules::place`); the round's game is theirs to
//!   play when the other half of their match holds a player and they won their previous match,
//!   resolved from two stored games (`rules::beats`). One game a round.
//! - `record` (`Organiser` port, remote: `Trial`'s end of that game before the round's end): its
//!   score and time on the player's side of the round. It never reverts for `Trial`.
//! - `claim(week)`: resolves the player's last match, pays the Cobbles of the last round reached
//!   (`Purse` port, one call).
//!
//! Every entry point reads and writes a fixed number of slots, whatever the number of players.
//! The calendar is `SchedulableComponent`'s, embedded in the same contract: the week is its period,
//! registration its day 0, round `r` its day `r`. The draw keeps the week's start, which its rounds
//! and claims read: a later change of the calendar never blocks them.

pub mod errors {
    pub const NOT_OPEN: felt252 = 'Tournament: not open';
    pub const REGISTRATION_CLOSED: felt252 = 'Tournament: registration closed';
    pub const REGISTERED: felt252 = 'Tournament: registered';
    pub const NOT_REGISTERED: felt252 = 'Tournament: not registered';
    pub const REGISTRATION_OPEN: felt252 = 'Tournament: registration open';
    pub const DRAWN: felt252 = 'Tournament: already drawn';
    pub const NOT_DRAWN: felt252 = 'Tournament: not drawn';
    pub const NOT_TRIAL: felt252 = 'Tournament: not Trial';
    pub const WRONG_KIND: felt252 = 'Tournament: wrong kind';
    pub const NO_ROUND: felt252 = 'Tournament: no such round';
    pub const NOT_ROUND_DAY: felt252 = 'Tournament: not the round day';
    pub const BYE: felt252 = 'Tournament: a bye';
    pub const PLAYED: felt252 = 'Tournament: round played';
    pub const OUT: felt252 = 'Tournament: knocked out';
    pub const CLAIMED: felt252 = 'Tournament: claimed';
    pub const NO_GAME: felt252 = 'Tournament: no game played';
    pub const NOT_OVER: felt252 = 'Tournament: run not over';
    pub const ZERO_TRIAL: felt252 = 'Tournament: trial is zero';
}

/// The kind of the week's draw (`paved::vrf::draw_salt`, keyed by the week, index 0).
pub const DRAW_KIND: felt252 = 'TOURNAMENT_DRAW';

#[starknet::component]
pub mod TournamentComponent {
    use core::hash::HashStateTrait;
    use core::num::traits::Zero;
    use core::poseidon::PoseidonTrait;
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::schedulable::SchedulableComponent::InternalTrait as CalendarTrait;
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::organiser::{unpack_entry, unpack_result};
    use paved::ports::purse::PursePort;
    use paved::ports::standing::StandingPort;
    use paved::schedule::clock::{
        DAY_S, KIND_TOURNAMENT as SCHEDULE_KIND, day_in_period, is_open, period_at,
    };
    use paved::tournament::packing::{DuelPacking, Entrant, GroupDraw, duel_key, group_key};
    use paved::tournament::rules::{
        Duel, GROUPS, ROUNDS, beats, bracket_size, cobbles, groups, league_group, next_match, place,
        plays, position, previous_match, shuffle, side_of,
    };
    use paved::trial::context::{KIND_TOURNAMENT as CONTEXT_KIND, unpack};
    use paved::vrf::draw_salt;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::{DRAW_KIND, errors};

    #[storage]
    pub struct Storage {
        /// The `Trial` whose `enter` and `record` the Tournament takes.
        pub tournament_trial: ContractAddress,
        /// The players registered in each group of each week (`group_key`).
        pub tournament_counts: Map<u64, u32>,
        /// Each player's slot of each week (`Entrant`).
        pub tournament_entrants: Map<(ContractAddress, u32), Entrant>,
        /// The week's VRF word (0: not drawn).
        pub tournament_words: Map<u32, felt252>,
        /// The week's first second, kept by its draw: its rounds and its claims read it, never the
        /// calendar, whose later changes may drop the schedule that numbered it (0: not drawn).
        pub tournament_starts: Map<u32, u64>,
        /// Each group's draw of each week (`group_key`, `GroupDraw`).
        pub tournament_draws: Map<u64, GroupDraw>,
        /// Each side's game of each round (`duel_key`, `Duel`).
        pub tournament_duels: Map<u128, Duel>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        TournamentRegistered: TournamentRegistered,
        TournamentDrawn: TournamentDrawn,
        TournamentEntered: TournamentEntered,
        TournamentRecorded: TournamentRecorded,
        TournamentClaimed: TournamentClaimed,
        TournamentTrialSet: TournamentTrialSet,
    }

    /// `player` registered for `week` in `group` (0 Wood to 8), its `index`-th.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TournamentRegistered {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub group: u8,
        pub index: u32,
    }

    /// The draw of `week`: its word. The groups' counts are the registrations'; the carry, the
    /// shuffles and every seat follow (`rules`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TournamentDrawn {
        #[key]
        pub week: u32,
        pub word: felt252,
    }

    /// `player` started the game `game_id` of `round`, from `seat` of `bracket` of group `into`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TournamentEntered {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub round: u8,
        pub game_id: u32,
        pub into: u8,
        pub bracket: u32,
        pub seat: u8,
    }

    /// The game `game_id` of `player`'s `round` ended in the round with `score` at `time`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TournamentRecorded {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub round: u8,
        pub game_id: u32,
        pub score: u32,
        pub time: u64,
    }

    /// `player`'s run of `week` paid: the last round reached, whether they won the bracket.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TournamentClaimed {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub reached: u8,
        pub champion: bool,
        pub cobbles: u32,
    }

    /// The owner set the `Trial` the Tournament serves.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TournamentTrialSet {
        pub trial: ContractAddress,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Standing: StandingPort<TContractState>,
        impl Purse: PursePort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Calendar: SchedulableComponent::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Registers the caller for this week, in their league's group. Returns the week.
        fn register(ref self: ComponentState<TContractState>) -> u32 {
            // [Check] Day 0 of an open week
            let now = get_block_timestamp();
            let schedule = get_dep_component!(@self, Calendar).at(SCHEDULE_KIND, now);
            assert(is_open(schedule, now), errors::NOT_OPEN);
            assert(day_in_period(schedule, now) == 0, errors::REGISTRATION_CLOSED);
            let week = period_at(schedule, now);
            // [Check] Once a week
            let player = get_caller_address();
            let entrant = self.tournament_entrants.read((player, week));
            assert(!entrant.registered, errors::REGISTERED);
            // [Interaction] The league, one read of `Matchmaker`
            let group = league_group(Standing::league(self.get_contract(), player));
            // [Effect] The group's next index
            let key = group_key(week, group);
            let index = self.tournament_counts.read(key);
            self.tournament_counts.write(key, index + 1);
            let entrant = Entrant { registered: true, group, index, ..Default::default() };
            self.tournament_entrants.write((player, week), entrant);
            self.emit(TournamentRegistered { week, player, group, index });
            week
        }

        /// The draw of `week`, once its registration is closed: the word, the carry, the shuffles.
        fn draw(ref self: ComponentState<TContractState>, week: u32) -> felt252 {
            // [Check] Registration closed, not drawn
            let start = get_dep_component!(@self, Calendar).starts_at(SCHEDULE_KIND, week);
            assert(get_block_timestamp() >= start + DAY_S, errors::REGISTRATION_OPEN);
            assert(self.tournament_words.read(week) == 0, errors::DRAWN);
            // [Interaction] The week's word: one VRF draw, never 0 (0 reads as not drawn)
            let mut contract = self.get_contract_mut();
            let mut word = Draw::draw_random(ref contract, DRAW_KIND, week.into(), 0);
            if word == 0 {
                word = 1;
            }
            self.tournament_words.write(week, word);
            self.tournament_starts.write(week, start);
            // [Effect] Each block of groups: its players, its shuffle, each group's offset in it
            let mut counts: Array<u32> = array![];
            let mut g: u8 = 0;
            while g < GROUPS {
                counts.append(self.tournament_counts.read(group_key(week, g)));
                g += 1;
            }
            let counts = counts.span();
            let into = groups(counts);
            let mut low: u8 = 0;
            while low < GROUPS {
                // The block of `low` (its lowest group): the groups above that play in it
                let mut end = low + 1;
                let mut players: u32 = *counts.at(low.into());
                while end < GROUPS && *into.at(end.into()) == low {
                    players += *counts.at(end.into());
                    end += 1;
                }
                if players != 0 {
                    let seed = PoseidonTrait::new().update(word).update(low.into()).finalize();
                    let (a, c) = shuffle(players, seed);
                    let mut offset: u32 = 0;
                    let mut h = low;
                    while h < end {
                        let count = *counts.at(h.into());
                        if count != 0 {
                            let draw = GroupDraw { into: low, offset, players, a, c };
                            self.tournament_draws.write(group_key(week, h), draw);
                            offset += count;
                        }
                        h += 1;
                    }
                }
                low = end;
            }
            self.emit(TournamentDrawn { week, word });
            word
        }

        /// `Organiser.enter` from `Trial`: admits `player` to the game of `entry` (a round of a
        /// week) and returns the round's end.
        fn enter(
            ref self: ComponentState<TContractState>, player: ContractAddress, entry: felt252,
        ) -> u64 {
            // [Check] From `Trial`, a round of the Tournament, on its day
            assert(get_caller_address() == self.tournament_trial.read(), errors::NOT_TRIAL);
            let (context, game_id) = unpack_entry(entry);
            let fields = unpack(context);
            assert(fields.kind == CONTEXT_KIND, errors::WRONG_KIND);
            let (week, round) = (fields.period, fields.sub);
            assert(round >= 1 && round <= ROUNDS, errors::NO_ROUND);
            let start = self.tournament_starts.read(week);
            assert(start != 0, errors::NOT_DRAWN);
            let opens = start + Into::<u8, u64>::into(round) * DAY_S;
            let now = get_block_timestamp();
            assert(now >= opens && now < opens + DAY_S, errors::NOT_ROUND_DAY);
            // [Check] Registered, drawn: the player's bracket and seat
            let mut entrant = self.tournament_entrants.read((player, week));
            assert(entrant.registered, errors::NOT_REGISTERED);
            let draw = self.tournament_draws.read(group_key(week, entrant.group));
            assert(draw.players != 0, errors::NOT_DRAWN);
            let k = position(draw.offset + entrant.index, draw.players, draw.a, draw.c);
            let (bracket, seat, size) = place(k, draw.players);
            // [Check] A match this round, not played, and the previous one played and won
            assert(plays(seat, size, round), errors::BYE);
            assert(entrant.last < round, errors::PLAYED);
            let previous = previous_match(seat, size, round);
            assert(entrant.last == previous, errors::OUT);
            if previous != 0 {
                assert(self.won(week, draw.into, bracket, seat, previous), errors::OUT);
            }
            // [Effect] The round's game on the player's side, the player's last round
            let key = duel_key(week, draw.into, bracket, round, side_of(seat, round));
            self.tournament_duels.write(key, Duel { game_id, score: 0, time: 0 });
            entrant.last = round;
            entrant.into = draw.into;
            entrant.bracket = bracket;
            entrant.seat = seat;
            self.tournament_entrants.write((player, week), entrant);
            self
                .emit(
                    TournamentEntered {
                        week, player, round, game_id, into: draw.into, bracket, seat,
                    },
                );
            opens + DAY_S
        }

        /// `Organiser.record` from `Trial`: the round's game of `player` ended in the round. A
        /// result that matches no entered game is ignored: `record` never reverts for `Trial`.
        fn record(
            ref self: ComponentState<TContractState>, player: ContractAddress, result: felt252,
        ) {
            assert(get_caller_address() == self.tournament_trial.read(), errors::NOT_TRIAL);
            let (context, game_id, score, time) = unpack_result(result);
            let fields = unpack(context);
            let (week, round) = (fields.period, fields.sub);
            if fields.kind != CONTEXT_KIND || round == 0 || round > ROUNDS {
                return;
            }
            let entrant = self.tournament_entrants.read((player, week));
            if entrant.last != round {
                return;
            }
            let side = side_of(entrant.seat, round);
            let key = duel_key(week, entrant.into, entrant.bracket, round, side);
            let duel = self.tournament_duels.read(key);
            if duel.game_id != game_id || duel.time != 0 {
                return;
            }
            self.tournament_duels.write(key, Duel { game_id, score, time });
            self.emit(TournamentRecorded { week, player, round, game_id, score, time });
        }

        /// Pays the caller's run of `week`: the Cobbles of the last round they reached, once it is
        /// over. Returns the Cobbles.
        fn claim(ref self: ComponentState<TContractState>, week: u32) -> u32 {
            // [Check] Registered, played, not claimed
            let player = get_caller_address();
            let mut entrant = self.tournament_entrants.read((player, week));
            assert(entrant.registered, errors::NOT_REGISTERED);
            assert(!entrant.claimed, errors::CLAIMED);
            let last = entrant.last;
            assert(last != 0, errors::NO_GAME);
            // [Check] The last match resolved: lost, the run ends there; won, it ends at the next
            // match (not played) or with the bracket
            let draw = self.tournament_draws.read(group_key(week, entrant.group));
            let (into, bracket, seat) = (entrant.into, entrant.bracket, entrant.seat);
            let (reached, champion) = if self.won(week, into, bracket, seat, last) {
                let next = next_match(seat, bracket_size(bracket, draw.players), last);
                if next == 0 {
                    (ROUNDS, true)
                } else {
                    (next, false)
                }
            } else {
                (last, false)
            };
            // [Check] The run over: the end of the last round reached (the champion's, the
            // final's), from the week's start its draw kept
            let start = self.tournament_starts.read(week);
            let over = start + (Into::<u8, u64>::into(reached) + 1) * DAY_S;
            assert(get_block_timestamp() >= over, errors::NOT_OVER);
            // [Effect] Claimed
            entrant.claimed = true;
            self.tournament_entrants.write((player, week), entrant);
            let amount = cobbles(reached, champion);
            self.emit(TournamentClaimed { week, player, reached, champion, cobbles: amount });
            // [Interaction] The Cobbles, one credit
            let mut contract = self.get_contract_mut();
            Purse::credit(ref contract, player.into(), amount);
            amount
        }

        /// Sets the `Trial` the Tournament serves: the owner only, never zero.
        fn set_trial(ref self: ComponentState<TContractState>, trial: ContractAddress) {
            Access::assert_owner(self.get_contract());
            assert(trial.is_non_zero(), errors::ZERO_TRIAL);
            self.tournament_trial.write(trial);
            self.emit(TournamentTrialSet { trial });
        }

        // Views

        /// Whether the side of `seat` won its match of `round`, from the two games.
        fn won(
            self: @ComponentState<TContractState>,
            week: u32,
            into: u8,
            bracket: u32,
            seat: u8,
            round: u8,
        ) -> bool {
            let side = side_of(seat, round);
            let mine = self.tournament_duels.read(duel_key(week, into, bracket, round, side));
            let theirs = self.tournament_duels.read(duel_key(week, into, bracket, round, side ^ 1));
            beats(mine, theirs, side % 2 == 0)
        }

        /// Where `player` plays `week`, once drawn: the group played in, the bracket, the seat and
        /// the bracket's players; zeros before the draw.
        fn place_of(
            self: @ComponentState<TContractState>, player: ContractAddress, week: u32,
        ) -> (u8, u32, u8, u32) {
            let entrant = self.tournament_entrants.read((player, week));
            assert(entrant.registered, errors::NOT_REGISTERED);
            let draw = self.tournament_draws.read(group_key(week, entrant.group));
            if draw.players == 0 {
                return (0, 0, 0, 0);
            }
            let k = position(draw.offset + entrant.index, draw.players, draw.a, draw.c);
            let (bracket, seat, size) = place(k, draw.players);
            (draw.into, bracket, seat, size)
        }

        /// The salt of `week`'s draw, for the VRF request before `draw`.
        fn draw_salt(self: @ComponentState<TContractState>, week: u32) -> felt252 {
            draw_salt(DRAW_KIND, week.into(), 0)
        }
    }
}
