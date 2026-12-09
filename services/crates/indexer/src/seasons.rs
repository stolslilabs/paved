//! The Matchmaker's seasons (#644), as `contracts/src/matchmaker/leagues.cairo` counts them, for the crowns a guild's
//! requirements read (#1230, part 1a''): the calendar seasons from its own table of equinoxes and solstices (read from that
//! file, so they cannot drift), a clock's season of a time, and the reset at a season's end; and the leagues of a count
//! (`league_of`), for a player's Hall of Fame (#1228, part 5b).

use std::sync::LazyLock;

/// At a season's end, crowns above this come back to it (`RESET_CROWNS`).
pub const RESET_CROWNS: i64 = 5000;
const SEASONS_PER_YEAR: u64 = 4;
/// The mean tropical year in seconds: the step past the table's last year (`TROPICAL_YEAR`).
const TROPICAL_YEAR: u64 = 31_556_925;

const LEAGUES: &str = include_str!("../../../../contracts/src/matchmaker/leagues.cairo");

/// The numbers of the contract's table that starts with `head` (`NAME: [type; length] = [`), comments left out.
fn table<T: std::str::FromStr>(head: &str) -> Vec<T> {
    let table = LEAGUES.split_once(head).map_or("", |(_, rest)| rest);
    let table = table.split_once("];").map_or("", |(table, _)| table);
    let numbers = table.lines().map(|line| line.split("//").next().unwrap_or_default());
    numbers
        .flat_map(|line| line.split(','))
        .filter_map(|n| n.trim().parse().ok())
        .collect()
}

/// `SEASON_STARTS`: the first second of each calendar season, 2026 to 2075, as the contract's source writes it.
pub static SEASON_STARTS: LazyLock<Vec<u64>> = LazyLock::new(|| table("SEASON_STARTS: [u64; 200] = ["));

/// `LEAGUE_FLOORS`: the first crown count of leagues 1 to 22, as the contract's source writes it.
pub static LEAGUE_FLOORS: LazyLock<Vec<i64>> = LazyLock::new(|| table("LEAGUE_FLOORS: [u32; 22] = ["));

/// The league of `crowns` (`league_of`): the highest whose floor is at or below them, 0 (Unranked) under the first.
pub fn league_of(crowns: i64) -> usize {
    LEAGUE_FLOORS.partition_point(|&floor| floor <= crowns)
}

/// The first second of calendar season `index` (0: spring 2026); past the table, its last year's same season plus whole
/// tropical years (`season_boundary`).
pub fn season_boundary(index: u64) -> u64 {
    let table = &*SEASON_STARTS;
    let length = table.len() as u64;
    if index < length {
        return table[index as usize];
    }
    let past = index - length;
    let last = (length - SEASONS_PER_YEAR + past % SEASONS_PER_YEAR) as usize;
    table.get(last).copied().unwrap_or_default() + (past / SEASONS_PER_YEAR + 1) * TROPICAL_YEAR
}

/// The calendar seasons started at or before `time` (`calendar_season`).
pub fn calendar_season(time: u64) -> u64 {
    let table = &*SEASON_STARTS;
    let (Some(&last), Some(&spring)) = (table.last(), table.len().checked_sub(4).and_then(|i| table.get(i))) else {
        return 0;
    };
    if time < last {
        return table.partition_point(|&start| start <= time) as u64;
    }
    let length = table.len() as u64;
    let mut count = length - SEASONS_PER_YEAR + SEASONS_PER_YEAR * ((time - spring) / TROPICAL_YEAR);
    while count > 0 && season_boundary(count - 1) > time {
        count -= 1;
    }
    while season_boundary(count) <= time {
        count += 1;
    }
    count
}

/// The season of `time` on a clock whose season 1 starts at `start`: 0 on an unset clock or before it (`season_of`).
pub fn season_of(start: u64, time: u64) -> u64 {
    if start == 0 || time < start {
        return 0;
    }
    (calendar_season(time) - calendar_season(start) + 1).min(u32::MAX.into())
}

/// The first second of season `season` (at least 1) on a clock whose season 1 starts at `start` (`season_start`).
pub fn season_start(start: u64, season: u32) -> u64 {
    season_boundary((calendar_season(start) + u64::from(season)).saturating_sub(2))
}

/// The crowns `Matchmaker.league(village).crowns` gives at `time`: its `count` and `held` (a hold is out of the count),
/// last rolled at `rolled` (0: never), on the clock `start`. Rolled into a later season, the whole count is reset
/// (`roll_of`; a record of season 0 only past season 1), then the hold is taken from it again.
pub fn crowns_at(count: i64, held: i64, rolled: u64, start: u64, time: u64) -> i64 {
    let (record, season) = (
        if rolled == 0 { 0 } else { season_of(start, rolled) },
        season_of(start, time),
    );
    let whole = count + held;
    let whole = if record < season && (record != 0 || season > 1) {
        whole.min(RESET_CROWNS)
    } else {
        whole
    };
    whole - held.min(whole)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Spring, summer and winter of 2027, spring 2028 (`tests/leagues.cairo`).
    const MAR_2027: u64 = 1_805_574_281;
    const JUN_2027: u64 = 1_813_587_050;
    const DEC_2027: u64 = 1_829_443_330;
    const MAR_2028: u64 = 1_837_131_428;

    #[test]
    fn the_table_is_the_contract_s() {
        let table = &*SEASON_STARTS;
        assert_eq!(table.len(), 200);
        assert_eq!((table[0], table[4], table[8]), (1_774_017_957, MAR_2027, MAR_2028));
        assert!(table.windows(2).all(|pair| pair[0] < pair[1]));
    }

    #[test]
    fn the_seasons_are_counted_as_the_contract_counts_them() {
        assert_eq!((calendar_season(MAR_2027), calendar_season(MAR_2027 - 1)), (5, 4));
        assert_eq!(season_of(0, MAR_2027), 0);
        assert_eq!(season_of(MAR_2027, MAR_2027 - 1), 0);
        assert_eq!(season_of(MAR_2027, MAR_2027), 1);
        assert_eq!(season_of(MAR_2027, JUN_2027 - 1), 1);
        assert_eq!(season_of(MAR_2027, JUN_2027), 2);
        assert_eq!(season_of(MAR_2027, DEC_2027 + 5), 4);
        assert_eq!(season_of(MAR_2027, MAR_2028), 5);
        // Past the table: a tropical year after its last year's seasons, and far past it.
        for index in 200..208 {
            let boundary = season_boundary(index);
            assert_eq!(boundary, season_boundary(index - 4) + TROPICAL_YEAR);
            assert_eq!(
                (calendar_season(boundary), calendar_season(boundary - 1)),
                (index + 1, index)
            );
        }
        assert_eq!(calendar_season(season_boundary(4200)), 4201);
    }

    #[test]
    fn the_leagues_and_the_season_starts_are_the_contract_s() {
        assert_eq!(LEAGUE_FLOORS.len(), 22);
        assert_eq!((LEAGUE_FLOORS[0], LEAGUE_FLOORS[21]), (400, 5000));
        let leagues = [0, 399, 400, 999, 1000, 4999, 5000, 9000].map(league_of);
        assert_eq!(leagues, [0, 0, 1, 4, 5, 21, 22, 22]);
        assert_eq!(season_start(MAR_2027, 1), MAR_2027);
        assert_eq!(season_start(MAR_2027, 2), JUN_2027);
        assert_eq!(season_start(MAR_2027 + 5, 5), MAR_2028);
    }

    #[test]
    fn a_roll_into_a_later_season_resets_the_whole_count_then_holds_again() {
        let (spring, summer) = (MAR_2027, JUN_2027);
        assert_eq!(crowns_at(7000, 0, spring, spring, summer - 1), 7000);
        assert_eq!(crowns_at(7000, 0, spring, spring, summer), 5000);
        assert_eq!(crowns_at(4980, 40, spring, spring, summer), 4960);
        // Never rolled: season 1 keeps the count, a later one resets it; no clock, no season.
        assert_eq!(crowns_at(7000, 0, 0, spring, summer - 1), 7000);
        assert_eq!(crowns_at(7000, 0, 0, spring, summer), 5000);
        assert_eq!(crowns_at(7000, 0, spring, 0, summer), 7000);
    }
}
