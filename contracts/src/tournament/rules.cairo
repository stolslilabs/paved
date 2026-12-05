//! The Tournament's rules (#1194, C2; `docs/architecture/tournament.md`, "On chain"): game-core's
//! `tournament.ts` with no storage, checked by the parity fixture (`contracts/fixtures/
//! tournament.json`). The bracket is never stored: a player's bracket and seat are a function of
//! their index in their group, the group's count and the week's word, and who faces a bye follows
//! from the seats' arithmetic. Every function here is constant in the number of players: its loops
//! are bounded by the nine groups, the six rounds or `UNIT_TRIES`.

use paved::helpers::packing::{TWO_POW_64, halves};

/// The seats of a bracket (`TOURNAMENT_SEATS`).
pub const SEATS: u32 = 64;
/// The rounds of a bracket, the round of 64 (1) to the final (6) (`TOURNAMENT_ROUNDS`).
pub const ROUNDS: u8 = 6;
/// The league groups, Wood (0) to Grand Master (8) (`TOURNAMENT_LEAGUES`).
pub const GROUPS: u8 = 9;
/// A group with fewer registered players joins the group below (`TOURNAMENT_MIN_GROUP`).
pub const MIN_GROUP: u32 = 16;
/// The champion's Cobbles (`TOURNAMENT_CHAMPION_COBBLES`).
pub const CHAMPION_COBBLES: u32 = 300;
/// The tries of the search for a multiplier prime to a group's count: among any 40 consecutive
/// integers one is prime to a number with at most 9 distinct prime factors (Jacobsthal's h(9) =
/// 40), and every `u32` has at most 9. The bound is never reached; past it the multiplier is 1.
pub const UNIT_TRIES: u128 = 64;

/// The Cobbles of the last round reached, the round of 64 first (`TOURNAMENT_COBBLES`).
pub fn round_cobbles(round: u8) -> u32 {
    match round {
        0 => 0,
        1 => 5,
        2 => 10,
        3 => 20,
        4 => 40,
        5 => 80,
        6 => 150,
        _ => 0,
    }
}

/// The Cobbles of a run that played at least one game (`tournamentCobbles`).
pub fn cobbles(reached: u8, champion: bool) -> u32 {
    if champion {
        CHAMPION_COBBLES
    } else {
        round_cobbles(reached)
    }
}

/// The league group of a league's number (`tournamentLeagueGroup`: 0 Wood, then three leagues a
/// group, the last group holding every league above).
pub fn league_group(league: u8) -> u8 {
    if league == 0 {
        return 0;
    }
    let group = 1 + (league - 1) / 3;
    if group >= GROUPS {
        GROUPS - 1
    } else {
        group
    }
}

/// `2^n` for `n` below 64.
fn pow2(n: u8) -> u64 {
    let mut value: u64 = 1;
    let mut i: u8 = 0;
    while i < n {
        value *= 2;
        i += 1;
    }
    value
}

/// Where each group plays (`tournamentGroups`), from the nine groups' counts, Wood first: a group
/// with fewer than `MIN_GROUP` players, those carried into it included, joins the group below,
/// with those it carries; the lowest keeps whoever it has. The groups carried into one form a
/// block above it: the answer names, for each group, the lowest of its block.
pub fn groups(counts: Span<u32>) -> Array<u8> {
    assert(counts.len() == GROUPS.into(), 'Tournament: nine groups');
    // From the top down: a block closes at the first group that holds `MIN_GROUP` with what it
    // carries, or at Wood; each group then plays in the block's lowest
    let mut lowest: Array<u8> = array![];
    let mut carried: u32 = 0;
    let mut i: u8 = GROUPS;
    let mut open: u8 = 0;
    while i > 0 {
        i -= 1;
        let here = *counts.at(i.into()) + carried;
        open += 1;
        if i == 0 || here >= MIN_GROUP {
            let mut k: u8 = 0;
            while k < open {
                lowest.append(i);
                k += 1;
            }
            open = 0;
            carried = 0;
        } else {
            carried = here;
        }
    }
    // `lowest` lists the groups from the top down: reversed
    let mut into: Array<u8> = array![];
    let mut j: u32 = GROUPS.into();
    while j > 0 {
        j -= 1;
        into.append(*lowest.at(j));
    }
    into
}

/// The brackets a group's `players` fill: as few as hold them, 64 seats each
/// (`tournamentBracketCount`).
pub fn bracket_count(players: u32) -> u32 {
    if players <= SEATS {
        1
    } else {
        (players + SEATS - 1) / SEATS
    }
}

/// The `width` low bits of `value`, reversed.
pub fn reverse_bits(value: u32, width: u8) -> u32 {
    let mut value = value;
    let mut out: u32 = 0;
    let mut i: u8 = 0;
    while i < width {
        out = out * 2 + value % 2;
        value /= 2;
        i += 1;
    }
    out
}

/// The seat of a bracket's `turn`-th player (`tournamentSeatOf`): its six bits reversed, so the
/// empty seats are spread out.
pub fn seat_of(turn: u32) -> u8 {
    reverse_bits(turn, ROUNDS).try_into().unwrap()
}

fn gcd(a: u128, b: u128) -> u128 {
    let mut a = a;
    let mut b = b;
    while b != 0 {
        let r = a % b;
        a = b;
        b = r;
    }
    a
}

/// The shuffle of a group of `players` (`tournamentShuffle`): the affine map `i -> (a * i + c) %
/// players` with `a` prime to `players`, a bijection of the indices. From the group's seed (the
/// low 128 bits): `c` its high 64 bits mod the count, `a` the first integer prime to the count from
/// `1 + (its low 64 bits mod (count - 1))`, mod the count. A group of 0 or 1: (0, 0).
pub fn shuffle(players: u32, seed: felt252) -> (u32, u32) {
    if players <= 1 {
        return (0, 0);
    }
    let (low, _) = halves(seed);
    let n: u128 = players.into();
    let c: u32 = ((low / TWO_POW_64) % n).try_into().unwrap();
    let first = 1 + (low % TWO_POW_64) % (n - 1);
    let mut t: u128 = 0;
    let mut a: u128 = 1;
    while t < UNIT_TRIES {
        if gcd(first + t, n) == 1 {
            a = (first + t) % n;
            break;
        }
        t += 1;
    }
    (a.try_into().unwrap(), c)
}

/// The place in the group's deal of the player of index `index` (`tournamentPosition`).
pub fn position(index: u32, players: u32, a: u32, c: u32) -> u32 {
    if players <= 1 {
        return 0;
    }
    let value: u128 = Into::<u32, u128>::into(a) * index.into() + c.into();
    (value % players.into()).try_into().unwrap()
}

/// Where the `position`-th of the deal of a group of `players` sits (`tournamentDraw`): dealt in
/// turn to the brackets, seated by their turn. Returns the bracket, the seat, and the players of
/// that bracket.
pub fn place(position: u32, players: u32) -> (u32, u8, u32) {
    let brackets = bracket_count(players);
    let bracket = position % brackets;
    (bracket, seat_of(position / brackets), bracket_size(bracket, players))
}

/// The players of `bracket` in a group of `players`: those dealt to it, one turn in
/// `bracket_count`.
pub fn bracket_size(bracket: u32, players: u32) -> u32 {
    let brackets = bracket_count(players);
    (players - bracket + brackets - 1) / brackets
}

/// The side of the bracket a player in `seat` plays `round` from: their match's half, the node of
/// level `round - 1` over the seat.
pub fn side_of(seat: u8, round: u8) -> u8 {
    let side: u64 = seat.into() / pow2(round - 1);
    side.try_into().unwrap()
}

/// Whether the player in `seat` of a bracket of `size` players has a match in `round`
/// (`tournamentPlaysIn`): the other half of their match holds a player. The half's seats are
/// those whose turn's low bits are its node reversed, so it holds one when that number is below
/// the bracket's size.
pub fn plays(seat: u8, size: u32, round: u8) -> bool {
    let other = side_of(seat, round) ^ 1;
    reverse_bits(other.into(), ROUNDS + 1 - round) < size
}

/// The last round before `round` in which `seat` has a match, 0 for none: before it, only byes.
pub fn previous_match(seat: u8, size: u32, round: u8) -> u8 {
    let mut r = round;
    while r > 1 {
        r -= 1;
        if plays(seat, size, r) {
            return r;
        }
    }
    0
}

/// The first round after `round` in which `seat` has a match, 0 for none: past it, only byes.
pub fn next_match(seat: u8, size: u32, round: u8) -> u8 {
    let mut r = round;
    while r < ROUNDS {
        r += 1;
        if plays(seat, size, r) {
            return r;
        }
    }
    0
}

/// A side's game of a round: its id (0: not played), its score and the time of its end (0: its
/// end was not recorded, the game ended after the round's or never; it then counts with a score
/// of 0, the latest).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Duel {
    pub game_id: u32,
    pub score: u32,
    pub time: u64,
}

/// Whether `mine` sends its side through against `theirs` (`tournamentWinner`): the higher score,
/// then the earlier game; at an equal score and time the lower side (`even`) goes through; not
/// playing loses to any game.
pub fn beats(mine: Duel, theirs: Duel, even: bool) -> bool {
    if mine.game_id == 0 {
        return false;
    }
    if theirs.game_id == 0 {
        return true;
    }
    let (my_score, my_time) = counted(mine);
    let (their_score, their_time) = counted(theirs);
    if my_score != their_score {
        return my_score > their_score;
    }
    if my_time != their_time {
        return my_time < their_time;
    }
    even
}

/// A played game's score and time: an unrecorded one counts 0, at the latest time.
fn counted(duel: Duel) -> (u32, u64) {
    if duel.time == 0 {
        (0, 0xffffffffffffffff)
    } else {
        (duel.score, duel.time)
    }
}

#[cfg(test)]
mod tests {
    use super::{
        Duel, beats, bracket_count, cobbles, groups, league_group, next_match, place, plays,
        position, previous_match, seat_of, shuffle,
    };

    #[test]
    fn test_groups_carry_a_small_group_down_with_what_it_carries() {
        assert_eq!(
            groups(array![40, 20, 16, 30, 142, 0, 0, 0, 0].span()),
            array![0, 1, 2, 3, 4, 4, 4, 4, 4],
        );
        assert_eq!(
            groups(array![40, 20, 16, 30, 142, 20, 9, 5, 0].span()),
            array![0, 1, 2, 3, 4, 5, 5, 5, 5],
        );
        assert_eq!(
            groups(array![3, 2, 0, 0, 0, 0, 0, 0, 0].span()), array![0, 0, 0, 0, 0, 0, 0, 0, 0],
        );
    }

    #[test]
    fn test_league_groups_and_cobbles() {
        assert_eq!(league_group(0), 0);
        assert_eq!(league_group(1), 1);
        assert_eq!(league_group(3), 1);
        assert_eq!(league_group(4), 2);
        assert_eq!(league_group(21), 7);
        assert_eq!(league_group(22), 8);
        assert_eq!(cobbles(1, false), 5);
        assert_eq!(cobbles(6, false), 150);
        assert_eq!(cobbles(6, true), 300);
    }

    #[test]
    fn test_seats_spread_and_brackets_balance() {
        assert_eq!(seat_of(0), 0);
        assert_eq!(seat_of(1), 32);
        assert_eq!(seat_of(2), 16);
        assert_eq!(seat_of(3), 48);
        assert_eq!(seat_of(4), 8);
        assert_eq!(bracket_count(1), 1);
        assert_eq!(bracket_count(64), 1);
        assert_eq!(bracket_count(65), 2);
        assert_eq!(bracket_count(150), 3);
        let (_, _, size) = place(0, 65);
        assert_eq!(size, 33);
        let (_, _, size) = place(1, 65);
        assert_eq!(size, 32);
    }

    #[test]
    fn test_the_shuffle_is_a_bijection() {
        let players: u32 = 150;
        let (a, c) = shuffle(players, 'WEEK');
        let mut seen: Felt252Dict<bool> = Default::default();
        let mut i: u32 = 0;
        while i < players {
            let k = position(i, players, a, c);
            assert(k < players, 'in range');
            assert(!seen.get(k.into()), 'twice');
            seen.insert(k.into(), true);
            i += 1;
        }
        assert_eq!(shuffle(1, 'WEEK'), (0, 0));
    }

    #[test]
    fn test_byes_follow_from_the_seats() {
        // 17 players: turns 0 to 16; seat 0 (turn 0) faces seat 1 (turn 32, empty) in round 1,
        // then seats 2 and 3 (turns 16 and 48: 16 holds a player) in round 2
        assert!(!plays(0, 17, 1));
        assert!(plays(0, 17, 2));
        assert_eq!(previous_match(0, 17, 2), 0);
        assert_eq!(next_match(0, 17, 2), 3);
        assert_eq!(previous_match(0, 17, 4), 3);
        // Alone in a bracket: no match at all
        assert_eq!(next_match(0, 1, 0), 0);
    }

    #[test]
    fn test_who_goes_through() {
        let none: Duel = Default::default();
        let a = Duel { game_id: 1, score: 500, time: 100 };
        let b = Duel { game_id: 2, score: 500, time: 200 };
        let c = Duel { game_id: 3, score: 600, time: 300 };
        let unrecorded = Duel { game_id: 4, score: 0, time: 0 };
        assert!(beats(a, b, false));
        assert!(!beats(b, a, true));
        assert!(beats(c, a, false));
        assert!(beats(a, none, false));
        assert!(!beats(none, a, true));
        assert!(!beats(none, none, true));
        assert!(beats(unrecorded, none, false));
        assert!(!beats(unrecorded, Duel { game_id: 5, score: 0, time: 9 }, true));
        assert!(beats(a, Duel { game_id: 6, score: 500, time: 100 }, true));
        assert!(!beats(a, Duel { game_id: 6, score: 500, time: 100 }, false));
    }
}
