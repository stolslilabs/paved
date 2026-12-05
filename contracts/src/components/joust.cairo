//! Joust component (#1196, C4; `docs/architecture/joust.md`, "On chain"): the weekly allegiance
//! event, in `Guild`, with no walk of the guilds or of their members.
//!
//! - `register(guild)` (the registration phase, an Officer or the Leader of that guild, read from
//!   `Roster` locally): the guild's band (its rating's hundreds) and its index there, a counter per
//!   band and week; refused while the guild's last joust is not settled (a week never paired never
//!   happened), so that its band is its rating's when the pairing reads it.
//! - `pair(week)`, from the joust's opening to the week's end, by anyone, in a transaction of its
//! own: the week's VRF word
//!   (`Draw` port), each band's shuffle and the carry between bands (`rules::draw_bands`), one felt
//!   per band with a guild. A guild's opponent is then computed from its index (`rules::opponent`).
//! - `enter` (`Organiser` port, remote: `Trial`'s start of a Joust game, on its day): the player's
//!   guild and joining time (`Roster`, local), the guild registered and the week paired, no game
//!   open and fewer than 3 this week. One felt per player and week.
//! - `record` (`Organiser` port, remote: `Trial`'s end of that game before the week's end): the
//!   player's best, then the guild's top ten kept sorted (`rules::rank`, two felts), its total, its
//!   11th and the members who played. It never reverts for `Trial`.
//! - `settle(week, guild)`, by anyone after the week: the two guilds' stored scores compared
//!   (`rules::outcome`), both results and both ratings written (`rules::rating_change`, a table of
//!   thresholds). Once a pair; a bye wins and moves no rating.
//! - `claim(week)`: 50 or 15 Cobbles to a member who finished a game (`Purse` port, one call).
//!
//! The calendar is `SchedulableComponent`'s (kind `KIND_JOUST`), embedded in the same contract: the
//! week is its period, registration its phase 0, the joust its phase 1. The pairing keeps the
//! week's start, opening and end, which the games, the settlements and the claims read.

/// The Joust's entry points.
#[starknet::interface]
pub trait IJoust<TContractState> {
    /// Registers `guild_id` for this week: its Officer or Leader, in the registration phase, its
    /// last joust settled. Returns the week.
    fn register(ref self: TContractState, guild_id: u32) -> u32;
    /// Pairs `week`, once its joust is open: anyone, once, in a transaction of its own with the
    /// provider's `request_random(Guild, Source::Salt(pair_salt(week)))` first. Returns the word.
    fn pair(ref self: TContractState, week: u32) -> felt252;
    /// Settles the joust of `guild_id` in `week` and its opponent's, once the week is over: anyone.
    /// Returns the guild's outcome (`rules::WIN` to `BYE`).
    fn settle(ref self: TContractState, week: u32, guild_id: u32) -> u8;
    /// Pays the caller's joust of `week`, once settled: the Cobbles of their guild's outcome, for a
    /// member who finished a game. Returns the Cobbles.
    fn claim(ref self: TContractState, week: u32) -> u32;
    /// The salt of `week`'s pairing.
    fn pair_salt(self: @TContractState, week: u32) -> felt252;
    /// A week's slot.
    fn joust_week(self: @TContractState, week: u32) -> paved::joust::packing::Week;
    /// The guilds registered in `band` for `week`.
    fn band_count(self: @TContractState, week: u32, band: u8) -> u32;
    /// `band`'s draw of `week` (`players` 0: none).
    fn band_draw(self: @TContractState, week: u32, band: u8) -> paved::joust::rules::BandDraw;
    /// A guild's slot of `week`.
    fn team(self: @TContractState, week: u32, guild_id: u32) -> paved::joust::packing::Team;
    /// A guild's top ten of `week`, the highest first: each member's number and best.
    fn top(self: @TContractState, week: u32, guild_id: u32) -> Array<paved::joust::rules::Place>;
    /// A player's slot of `week`.
    fn jouster(
        self: @TContractState, player: starknet::ContractAddress, week: u32,
    ) -> paved::joust::packing::Jouster;
    /// A guild's rating (1,000 before its first joust).
    fn rating(self: @TContractState, guild_id: u32) -> i32;
    /// A registered guild's opponent of `week`, once paired: 0 a bye.
    fn opponent_of(self: @TContractState, week: u32, guild_id: u32) -> u32;
}

pub mod errors {
    pub const NOT_OPEN: felt252 = 'Joust: not open';
    pub const REGISTRATION_CLOSED: felt252 = 'Joust: registration closed';
    pub const REGISTRATION_OPEN: felt252 = 'Joust: registration open';
    pub const NOT_IN_GUILD: felt252 = 'Joust: not in the guild';
    pub const RANK: felt252 = 'Joust: officer or leader';
    pub const REGISTERED: felt252 = 'Joust: registered';
    pub const NOT_SETTLED_LAST: felt252 = 'Joust: last joust not settled';
    pub const NOT_REGISTERED: felt252 = 'Joust: not registered';
    pub const NOT_LIVE: felt252 = 'Joust: joust not open';
    pub const PAIRED: felt252 = 'Joust: already paired';
    pub const NOT_PAIRED: felt252 = 'Joust: not paired';
    pub const NOT_TRIAL: felt252 = 'Joust: not Trial';
    pub const WRONG_KIND: felt252 = 'Joust: wrong kind';
    pub const NOT_THE_DAY: felt252 = 'Joust: not the day';
    pub const NO_GUILD: felt252 = 'Joust: in no guild';
    pub const JOINED_LATE: felt252 = 'Joust: joined after the draw';
    pub const OTHER_GUILD: felt252 = 'Joust: for another guild';
    pub const GAME_OPEN: felt252 = 'Joust: a game is open';
    pub const NO_GAME_LEFT: felt252 = 'Joust: no game left';
    pub const NOT_OVER: felt252 = 'Joust: not over';
    pub const SETTLED: felt252 = 'Joust: settled';
    pub const NO_GAME: felt252 = 'Joust: no game played';
    pub const CLAIMED: felt252 = 'Joust: claimed';
    pub const NOT_SETTLED: felt252 = 'Joust: not settled';
    pub const ZERO_TRIAL: felt252 = 'Joust: trial is zero';
}

/// The kind of the week's pairing draw (`paved::vrf::draw_salt`, keyed by the week, index 0).
pub const PAIR_KIND: felt252 = 'JOUST_PAIRING';

#[starknet::component]
pub mod JoustComponent {
    use core::num::traits::{Pow, Zero};
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::schedulable::SchedulableComponent::InternalTrait as CalendarTrait;
    use paved::guild::rules::OFFICER;
    use paved::joust::packing::{
        BandDrawPacking, JousterPacking, Ranks, Standing, StandingPacking, Team, TeamPacking, Week,
        WeekPacking, band_key, entry_key, places_of, ranks_of, team_key,
    };
    use paved::joust::rules::{
        BANDS, BYE, BandDraw, GAMES, Place, Score, band_of, cobbles, draw_bands, opponent, outcome,
        rank, rating_change, total_of,
    };
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::organiser::{unpack_entry, unpack_result};
    use paved::ports::purse::PursePort;
    use paved::ports::roster::{RosterPort, unpack as unpack_member};
    use paved::schedule::clock::{DAY_S, KIND_JOUST as SCHEDULE_KIND, is_open, period_at, phase_at};
    use paved::trial::context::{KIND_JOUST as CONTEXT_KIND, unpack};
    use paved::vrf::draw_salt;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::{PAIR_KIND, errors};

    #[storage]
    pub struct Storage {
        /// The `Trial` whose `enter` and `record` the Joust takes.
        pub joust_trial: ContractAddress,
        /// Each week (`Week`).
        pub joust_weeks: Map<u32, Week>,
        /// The guilds registered in each band of each week (`band_key`).
        pub joust_counts: Map<u64, u32>,
        /// The guild of each registration (`entry_key`: the week, the band, the index).
        pub joust_entries: Map<u128, u32>,
        /// Each band's draw of each week (`band_key`, `BandDraw`).
        pub joust_draws: Map<u64, BandDraw>,
        /// Each guild's week (`team_key`, `Team`).
        pub joust_teams: Map<u64, Team>,
        /// Each guild's top ten of each week (`team_key`, two felts).
        pub joust_tops: Map<u64, Ranks>,
        /// Each player's week (`Jouster`).
        pub joust_jousters: Map<(ContractAddress, u32), paved::joust::packing::Jouster>,
        /// Each guild's rating and last registration (`Standing`).
        pub joust_standings: Map<u32, Standing>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        JoustRegistered: JoustRegistered,
        JoustPaired: JoustPaired,
        JoustEntered: JoustEntered,
        JoustRecorded: JoustRecorded,
        JoustSettled: JoustSettled,
        JoustClaimed: JoustClaimed,
        JoustTrialSet: JoustTrialSet,
    }

    /// `guild_id` registered for `week` by `by`, in `band` (its rating's), its `index`-th there.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustRegistered {
        #[key]
        pub week: u32,
        #[key]
        pub guild_id: u32,
        pub by: ContractAddress,
        pub rating: i32,
        pub band: u8,
        pub index: u32,
    }

    /// The pairing of `week`: its word. The bands' counts are the registrations'; each band's
    /// shuffle, the carry and every opponent follow (`rules`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustPaired {
        #[key]
        pub week: u32,
        pub word: felt252,
    }

    /// `player` started their `game`-th game of `week` (`game_id`) for `guild_id`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustEntered {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub guild_id: u32,
        pub game_id: u32,
        pub game: u8,
    }

    /// The game `game_id` of `player` ended in the week with `score`: their best, their guild's
    /// total after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustRecorded {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub guild_id: u32,
        pub game_id: u32,
        pub score: u32,
        pub best: u32,
        pub total: u64,
    }

    /// The joust of `guild_id` in `week` settled: its opponent (0: a bye), its total, its outcome,
    /// its rating before and after.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustSettled {
        #[key]
        pub week: u32,
        #[key]
        pub guild_id: u32,
        pub opponent: u32,
        pub total: u64,
        pub outcome: u8,
        pub before: i32,
        pub after: i32,
    }

    /// `player`'s joust of `week` paid, for `guild_id`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustClaimed {
        #[key]
        pub week: u32,
        #[key]
        pub player: ContractAddress,
        pub guild_id: u32,
        pub cobbles: u32,
    }

    /// The owner set the `Trial` the Joust serves.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct JoustTrialSet {
        pub trial: ContractAddress,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Roster: RosterPort<TContractState>,
        impl Purse: PursePort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Calendar: SchedulableComponent::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Registers `guild_id` for this week. Returns the week.
        fn register(ref self: ComponentState<TContractState>, guild_id: u32) -> u32 {
            // [Check] The registration phase of an open week
            let now = get_block_timestamp();
            let schedule = get_dep_component!(@self, Calendar).at(SCHEDULE_KIND, now);
            assert(is_open(schedule, now), errors::NOT_OPEN);
            assert(phase_at(schedule, now) == 0, errors::REGISTRATION_CLOSED);
            let week = period_at(schedule, now);
            // [Check] An Officer or the Leader of the guild (`Roster`, local)
            let by = get_caller_address();
            let (guild, rank, _) = unpack_member(Roster::member(self.get_contract(), by));
            assert(guild == guild_id && guild != 0, errors::NOT_IN_GUILD);
            assert(rank >= OFFICER, errors::RANK);
            // [Check] Once a week, the last joust settled: the rating is the one of its band
            // [Info] A last week never paired never happened: no game could start, and it can no
            // longer be paired (`pair` refuses after the week's end), so nothing moves its rating
            let mut standing = self.joust_standings.read(guild_id);
            if standing.last != 0 {
                let last = standing.last - 1;
                assert(last != week, errors::REGISTERED);
                let team = self.joust_teams.read(team_key(last, guild_id));
                let paired = self.joust_weeks.read(last).paired;
                assert(team.outcome != 0 || !paired, errors::NOT_SETTLED_LAST);
            }
            // [Check] Not paired yet (a calendar with no phase keeps registration open all week)
            let mut slot = self.joust_weeks.read(week);
            assert(!slot.paired, errors::PAIRED);
            // [Effect] The band's next index, the band marked in the week
            let band = band_of(standing.rating);
            let key = band_key(week, band);
            let index = self.joust_counts.read(key);
            self.joust_counts.write(key, index + 1);
            if index == 0 {
                slot.bands = slot.bands | bit(band);
                self.joust_weeks.write(week, slot);
            }
            self.joust_entries.write(entry_key(week, band, index), guild_id);
            let team = Team { registered: true, band, index, ..Default::default() };
            self.joust_teams.write(team_key(week, guild_id), team);
            standing.last = week + 1;
            self.joust_standings.write(guild_id, standing);
            self.emit(JoustRegistered { week, guild_id, by, rating: standing.rating, band, index });
            week
        }

        /// The pairing of `week`, once its joust opens: the word, each band's draw.
        fn pair(ref self: ComponentState<TContractState>, week: u32) -> felt252 {
            // [Check] The joust open, not paired
            let calendar = get_dep_component!(@self, Calendar);
            let schedule = calendar.of_period(SCHEDULE_KIND, week);
            let start = calendar.starts_at(SCHEDULE_KIND, week);
            let opens = start + Into::<u8, u64>::into(schedule.phase_day_1) * DAY_S;
            let ends = start + schedule.period.into();
            let now = get_block_timestamp();
            assert(now >= opens, errors::REGISTRATION_OPEN);
            // [Check] Not over: a week nobody paired in time never happened (`register`)
            assert(now < ends, errors::NOT_LIVE);
            let mut slot = self.joust_weeks.read(week);
            assert(!slot.paired, errors::PAIRED);
            // [Interaction] The week's word: one VRF draw
            let mut contract = self.get_contract_mut();
            let word = Draw::draw_random(ref contract, PAIR_KIND, week.into(), 0);
            // [Effect] The week's times, each band's draw
            slot.paired = true;
            slot.start = start;
            slot.opens = opens;
            slot.ends = ends;
            self.joust_weeks.write(week, slot);
            let mut counts: Array<u32> = array![];
            let mut bands = slot.bands;
            let mut band: u8 = 0;
            while band < BANDS {
                let count = if bands % 2 == 1 {
                    self.joust_counts.read(band_key(week, band))
                } else {
                    0
                };
                counts.append(count);
                bands /= 2;
                band += 1;
            }
            for entry in draw_bands(counts.span(), word) {
                let (band, draw) = entry;
                self.joust_draws.write(band_key(week, band), draw);
            }
            self.emit(JoustPaired { week, word });
            word
        }

        /// `Organiser.enter` from `Trial`: admits `player` to the game of `entry` (a day of a
        /// week's joust) and returns the week's end.
        fn enter(
            ref self: ComponentState<TContractState>, player: ContractAddress, entry: felt252,
        ) -> u64 {
            // [Check] From `Trial`, a Joust context, on its day of the open joust
            assert(get_caller_address() == self.joust_trial.read(), errors::NOT_TRIAL);
            let (context, game_id) = unpack_entry(entry);
            let fields = unpack(context);
            assert(fields.kind == CONTEXT_KIND, errors::WRONG_KIND);
            let week = fields.period;
            let slot = self.joust_weeks.read(week);
            assert(slot.paired, errors::NOT_PAIRED);
            let now = get_block_timestamp();
            assert(now >= slot.opens && now < slot.ends, errors::NOT_LIVE);
            assert((now - slot.start) / DAY_S == fields.sub.into(), errors::NOT_THE_DAY);
            // [Check] In a guild since before the draw (`Roster`, local), the guild registered
            let (guild_id, _, joined_at) = unpack_member(
                Roster::member(self.get_contract(), player),
            );
            assert(guild_id != 0, errors::NO_GUILD);
            assert(joined_at < slot.opens, errors::JOINED_LATE);
            let key = team_key(week, guild_id);
            let mut team = self.joust_teams.read(key);
            assert(team.registered, errors::NOT_REGISTERED);
            // [Check] One guild a week, no game open, a game left
            let mut jouster = self.joust_jousters.read((player, week));
            assert(jouster.guild == 0 || jouster.guild == guild_id, errors::OTHER_GUILD);
            assert(!jouster.open, errors::GAME_OPEN);
            assert(jouster.games < GAMES, errors::NO_GAME_LEFT);
            // [Effect] A first game: the member's number in the guild's week
            if jouster.member == 0 {
                team.entrants += 1;
                jouster.member = team.entrants;
                self.joust_teams.write(key, team);
            }
            jouster.guild = guild_id;
            jouster.games += 1;
            jouster.open = true;
            jouster.game_id = game_id;
            self.joust_jousters.write((player, week), jouster);
            self.emit(JoustEntered { week, player, guild_id, game_id, game: jouster.games });
            slot.ends
        }

        /// `Organiser.record` from `Trial`: `player`'s open game ended in the week. A result that
        /// matches no open game is ignored: `record` never reverts for `Trial`.
        fn record(
            ref self: ComponentState<TContractState>, player: ContractAddress, result: felt252,
        ) {
            assert(get_caller_address() == self.joust_trial.read(), errors::NOT_TRIAL);
            let (context, game_id, score, _) = unpack_result(result);
            let fields = unpack(context);
            if fields.kind != CONTEXT_KIND {
                return;
            }
            let week = fields.period;
            let mut jouster = self.joust_jousters.read((player, week));
            if !jouster.open || jouster.game_id != game_id {
                return;
            }
            // [Effect] The game closed; a better best ranks the member again
            jouster.open = false;
            let first = !jouster.scored;
            let key = team_key(week, jouster.guild);
            let mut team = self.joust_teams.read(key);
            if first || score > jouster.best {
                jouster.best = score;
                jouster.scored = true;
                if first {
                    team.played += 1;
                }
                let places = places_of(self.joust_tops.read(key));
                let (places, eleventh) = rank(places.span(), jouster.member, score, team.eleventh);
                team.eleventh = eleventh;
                team.total = total_of(places.span());
                self.joust_tops.write(key, ranks_of(places.span()));
                self.joust_teams.write(key, team);
            }
            self.joust_jousters.write((player, week), jouster);
            self
                .emit(
                    JoustRecorded {
                        week,
                        player,
                        guild_id: jouster.guild,
                        game_id,
                        score,
                        best: jouster.best,
                        total: team.total,
                    },
                );
        }

        /// Settles `guild_id`'s joust of `week` and its opponent's. Returns the guild's outcome.
        fn settle(ref self: ComponentState<TContractState>, week: u32, guild_id: u32) -> u8 {
            // [Check] The week paired and over, the guild registered, not settled
            let slot = self.joust_weeks.read(week);
            assert(slot.paired, errors::NOT_PAIRED);
            assert(get_block_timestamp() >= slot.ends, errors::NOT_OVER);
            let key = team_key(week, guild_id);
            let mut team = self.joust_teams.read(key);
            assert(team.registered, errors::NOT_REGISTERED);
            assert(team.outcome == 0, errors::SETTLED);
            let draw = self.joust_draws.read(band_key(week, team.band));
            let standing = self.joust_standings.read(guild_id);
            match opponent(team.band, @draw, team.index) {
                // [Effect] A bye: a win, no rating moved
                Option::None => {
                    team.outcome = BYE;
                    self.joust_teams.write(key, team);
                    let rating = standing.rating;
                    self
                        .emit(
                            JoustSettled {
                                week,
                                guild_id,
                                opponent: 0,
                                total: team.total,
                                outcome: BYE,
                                before: rating,
                                after: rating,
                            },
                        );
                    BYE
                },
                // [Effect] Both sides: their outcomes from their scores, their ratings
                Option::Some((
                    band, index,
                )) => {
                    let other = self.joust_entries.read(entry_key(week, band, index));
                    let other_key = team_key(week, other);
                    let mut theirs = self.joust_teams.read(other_key);
                    let their_standing = self.joust_standings.read(other);
                    let (own_score, their_score) = (score_of(team), score_of(theirs));
                    team.outcome = outcome(own_score, their_score);
                    theirs.outcome = outcome(their_score, own_score);
                    self.joust_teams.write(key, team);
                    self.joust_teams.write(other_key, theirs);
                    let after = self.rate(guild_id, standing, their_standing.rating, team.outcome);
                    let their_after = self
                        .rate(other, their_standing, standing.rating, theirs.outcome);
                    self
                        .emit(
                            JoustSettled {
                                week,
                                guild_id,
                                opponent: other,
                                total: team.total,
                                outcome: team.outcome,
                                before: standing.rating,
                                after,
                            },
                        );
                    self
                        .emit(
                            JoustSettled {
                                week,
                                guild_id: other,
                                opponent: guild_id,
                                total: theirs.total,
                                outcome: theirs.outcome,
                                before: their_standing.rating,
                                after: their_after,
                            },
                        );
                    team.outcome
                },
            }
        }

        /// Pays the caller's joust of `week`. Returns the Cobbles.
        fn claim(ref self: ComponentState<TContractState>, week: u32) -> u32 {
            // [Check] A game finished in the week, not claimed, the guild's joust settled
            let player = get_caller_address();
            let mut jouster = self.joust_jousters.read((player, week));
            assert(jouster.scored, errors::NO_GAME);
            assert(!jouster.claimed, errors::CLAIMED);
            let team = self.joust_teams.read(team_key(week, jouster.guild));
            assert(team.outcome != 0, errors::NOT_SETTLED);
            // [Effect] Claimed
            jouster.claimed = true;
            self.joust_jousters.write((player, week), jouster);
            let amount = cobbles(team.outcome);
            self.emit(JoustClaimed { week, player, guild_id: jouster.guild, cobbles: amount });
            // [Interaction] The Cobbles, one credit
            let mut contract = self.get_contract_mut();
            Purse::credit(ref contract, player.into(), amount);
            amount
        }

        /// Sets the `Trial` the Joust serves: the owner only, never zero.
        fn set_trial(ref self: ComponentState<TContractState>, trial: ContractAddress) {
            Access::assert_owner(self.get_contract());
            assert(trial.is_non_zero(), errors::ZERO_TRIAL);
            self.joust_trial.write(trial);
            self.emit(JoustTrialSet { trial });
        }

        /// Writes a guild's rating moved by `outcome` against `theirs`. Returns it.
        fn rate(
            ref self: ComponentState<TContractState>,
            guild_id: u32,
            standing: Standing,
            theirs: i32,
            outcome: u8,
        ) -> i32 {
            let rating = standing.rating + rating_change(standing.rating, theirs, outcome);
            self.joust_standings.write(guild_id, Standing { rating, last: standing.last });
            rating
        }

        // Views

        /// A registered guild's opponent of `week`, once paired: 0 a bye.
        fn opponent_of(self: @ComponentState<TContractState>, week: u32, guild_id: u32) -> u32 {
            assert(self.joust_weeks.read(week).paired, errors::NOT_PAIRED);
            let team = self.joust_teams.read(team_key(week, guild_id));
            assert(team.registered, errors::NOT_REGISTERED);
            let draw = self.joust_draws.read(band_key(week, team.band));
            match opponent(team.band, @draw, team.index) {
                Option::None => 0,
                Option::Some((band, index)) => self
                    .joust_entries
                    .read(entry_key(week, band, index)),
            }
        }

        fn top(self: @ComponentState<TContractState>, week: u32, guild_id: u32) -> Array<Place> {
            places_of(self.joust_tops.read(team_key(week, guild_id)))
        }

        /// The salt of `week`'s pairing, for the VRF request before `pair`.
        fn pair_salt(self: @ComponentState<TContractState>, week: u32) -> felt252 {
            draw_salt(PAIR_KIND, week.into(), 0)
        }
    }

    /// A guild's score of its slot.
    fn score_of(team: Team) -> Score {
        Score { total: team.total, eleventh: team.eleventh, played: team.played }
    }

    /// The bit of `band` in a week's `bands`.
    fn bit(band: u8) -> u32 {
        2_u32.pow(band.into())
    }
}
