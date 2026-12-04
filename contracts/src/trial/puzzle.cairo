//! The Puzzle's rules and slots (#1193, `docs/architecture/puzzle-mode.md`, "As built"):
//! game-core's `puzzle.ts` (the day, the prize, the order of a day's ranking) and the two felts
//! `PuzzleComponent` keeps, a player's (`Entrant`) and a day's first place (`Leader`).
//!
//! Each slot carries its day (`docs/architecture/contracts-v2.md`, gas rule 3): a player's best of
//! an earlier day reads as none, so nothing is reset. The standings are the indexer's, from the
//! events (`PuzzleRecorded`).

use paved::helpers::packing::{TWO_POW_32, TWO_POW_64, TWO_POW_96, halves, word};

/// A Puzzle day: a UTC day (game-core's `PUZZLE_DAY_S`), the Challenge's `day_id`.
pub const DAY_S: u64 = 86_400;
/// What a day's first place wins, claimed once the day is over (`PUZZLE_PRIZE_COBBLES`).
pub const PRIZE_COBBLES: u32 = 250;
/// The most days one claim takes (the bound of its loop).
pub const MAX_CLAIM_DAYS: u32 = 64;

pub mod errors {
    pub const GAME_OPEN: felt252 = 'Puzzle: a game is open';
    pub const DAY_OVER: felt252 = 'Puzzle: the day is over';
    pub const DAY_NOT_OPEN: felt252 = 'Puzzle: the day is not open';
    pub const DAY_NOT_OVER: felt252 = 'Puzzle: the day is not over';
    pub const NOT_WINNER: felt252 = 'Puzzle: not the day\'s winner';
    pub const CLAIMED: felt252 = 'Puzzle: already claimed';
    pub const NO_DAYS: felt252 = 'Puzzle: no days';
    pub const TOO_MANY_DAYS: felt252 = 'Puzzle: too many days';
    pub const NO_ROUND: felt252 = 'Puzzle: no round';
}

/// The day of a time (`puzzleDayOf`).
pub fn day_of(time: u64) -> u32 {
    (time / DAY_S).try_into().unwrap()
}

/// The first second after day `day` (`puzzleDayEnd`): a game ranks only when it ends before.
pub fn day_end(day: u32) -> u64 {
    (day.into() + 1) * DAY_S
}

/// A player's slot: their id in the Puzzle (from 1, given at their first start; the leader's felt
/// names it), their open game and its day (`game` 0: none), and their best result of `best_day`
/// (its score, its time and its completion order).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Entrant {
    pub id: u32,
    pub game: u32,
    pub game_day: u32,
    pub best_day: u32,
    pub best_score: u32,
    pub best_time: u64,
    pub best_order: u64,
}

/// A day's first place: the player's id (0: no result yet), the score, its time and its order,
/// and whether the prize was claimed.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Leader {
    pub id: u32,
    pub score: u32,
    pub time: u64,
    pub order: u64,
    pub claimed: bool,
}

#[generate_trait]
pub impl EntrantImpl of EntrantTrait {
    /// The open game of `day`, 0 for none: a game of an earlier day blocks nothing.
    fn open_on(self: @Entrant, day: u32) -> u32 {
        if *self.game_day == day {
            *self.game
        } else {
            0
        }
    }

    /// Whether `score` replaces the best of `day`: the first result of the day, or a strictly
    /// higher score (an equal score keeps the earlier result, `comparePuzzle`).
    fn improves(self: @Entrant, day: u32, score: u32) -> bool {
        *self.best_day != day || *self.best_order == 0 || score > *self.best_score
    }
}

#[generate_trait]
pub impl LeaderImpl of LeaderTrait {
    /// Whether a result of `score` takes the first place: the day's first result, or a strictly
    /// higher score. A later result has a later or equal time and a higher order, so at an equal
    /// score it ranks below (`comparePuzzle`): the leader is the first of the day's ranking.
    fn beaten_by(self: @Leader, score: u32) -> bool {
        *self.id == 0 || score > *self.score
    }
}

/// Layout: `id` [0, 32) · `game` [32, 64) · `game_day` [64, 96) · `best_day` [96, 128) ·
/// `best_score` [128, 160) · the best's second in its day [160, 192) · `best_order` [192, 248).
/// The time is stored as its offset in `best_day` (less than `DAY_S`) and read back whole.
pub impl EntrantPacking of starknet::storage_access::StorePacking<Entrant, felt252> {
    fn pack(value: Entrant) -> felt252 {
        let offset: u128 = (value.best_time % DAY_S).into();
        word(
            value.id.into()
                + value.game.into() * TWO_POW_32
                + value.game_day.into() * TWO_POW_64
                + value.best_day.into() * TWO_POW_96,
            value.best_score.into() + offset * TWO_POW_32 + value.best_order.into() * TWO_POW_64,
        )
    }

    fn unpack(value: felt252) -> Entrant {
        let (low, high) = halves(value);
        let best_day: u32 = (low / TWO_POW_96).try_into().unwrap();
        let offset: u64 = ((high / TWO_POW_32) % TWO_POW_32).try_into().unwrap();
        let best_time = if offset == 0 && best_day == 0 {
            0
        } else {
            best_day.into() * DAY_S + offset
        };
        Entrant {
            id: (low % TWO_POW_32).try_into().unwrap(),
            game: ((low / TWO_POW_32) % TWO_POW_32).try_into().unwrap(),
            game_day: ((low / TWO_POW_64) % TWO_POW_32).try_into().unwrap(),
            best_day,
            best_score: (high % TWO_POW_32).try_into().unwrap(),
            best_time,
            best_order: (high / TWO_POW_64).try_into().unwrap(),
        }
    }
}

/// Layout: `id` [0, 32) · `score` [32, 64) · `time` [64, 128) · `order` [128, 192) · `claimed`
/// [192].
pub impl LeaderPacking of starknet::storage_access::StorePacking<Leader, felt252> {
    fn pack(value: Leader) -> felt252 {
        let claimed: u128 = if value.claimed {
            TWO_POW_64
        } else {
            0
        };
        word(
            value.id.into() + value.score.into() * TWO_POW_32 + value.time.into() * TWO_POW_64,
            value.order.into() + claimed,
        )
    }

    fn unpack(value: felt252) -> Leader {
        let (low, high) = halves(value);
        Leader {
            id: (low % TWO_POW_32).try_into().unwrap(),
            score: ((low / TWO_POW_32) % TWO_POW_32).try_into().unwrap(),
            time: (low / TWO_POW_64).try_into().unwrap(),
            order: (high % TWO_POW_64).try_into().unwrap(),
            claimed: high / TWO_POW_64 != 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        DAY_S, Entrant, EntrantPacking, EntrantTrait, Leader, LeaderPacking, LeaderTrait, day_end,
        day_of,
    };

    const DAY: u32 = 20_400;

    #[test]
    fn test_the_day_is_the_utc_day() {
        assert_eq!(day_of(DAY_S * 20_400 + 3_600), 20_400);
        assert_eq!(day_end(20_400), DAY_S * 20_401);
        assert_eq!(day_of(day_end(DAY) - 1), DAY);
        assert_eq!(day_of(day_end(DAY)), DAY + 1);
    }

    #[test]
    fn test_entrant_round_trips() {
        let entrant = Entrant {
            id: 0xffffffff,
            game: 0xffffffff,
            game_day: DAY,
            best_day: DAY,
            best_score: 0xffffffff,
            best_time: DAY.into() * DAY_S + DAY_S - 1,
            best_order: 0xffffffffffffff,
        };
        assert_eq!(EntrantPacking::unpack(EntrantPacking::pack(entrant)), entrant);
        let none: Entrant = Default::default();
        assert_eq!(EntrantPacking::pack(none), 0);
        assert_eq!(EntrantPacking::unpack(0), none);
    }

    #[test]
    fn test_leader_round_trips() {
        let leader = Leader {
            id: 7,
            score: 0xffffffff,
            time: 0xffffffffffffffff,
            order: 0xffffffffffffffff,
            claimed: true,
        };
        assert_eq!(LeaderPacking::unpack(LeaderPacking::pack(leader)), leader);
        let free = Leader { claimed: false, ..leader };
        assert_eq!(LeaderPacking::unpack(LeaderPacking::pack(free)), free);
    }

    #[test]
    fn test_an_open_game_blocks_its_day_only() {
        let entrant = Entrant { id: 1, game: 9, game_day: DAY, ..Default::default() };
        assert_eq!(entrant.open_on(DAY), 9);
        assert_eq!(entrant.open_on(DAY + 1), 0);
    }

    #[test]
    fn test_a_best_is_replaced_by_a_higher_score_or_a_new_day() {
        let entrant = Entrant {
            id: 1,
            best_day: DAY,
            best_score: 900,
            best_time: 1,
            best_order: 3,
            ..Default::default(),
        };
        assert!(!entrant.improves(DAY, 900));
        assert!(!entrant.improves(DAY, 899));
        assert!(entrant.improves(DAY, 901));
        assert!(entrant.improves(DAY + 1, 0));
        // A first result of 0 is a best
        let new: Entrant = Entrant { id: 1, ..Default::default() };
        assert!(new.improves(0, 0));
    }

    #[test]
    fn test_the_leader_is_taken_by_a_strictly_higher_score() {
        let none: Leader = Default::default();
        assert!(none.beaten_by(0));
        let leader = Leader { id: 2, score: 900, time: 5, order: 1, claimed: false };
        assert!(!leader.beaten_by(900));
        assert!(leader.beaten_by(901));
    }
}
