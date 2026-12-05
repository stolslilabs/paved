//! The Joust's slots (#1196, C4): a week's (`Week`), a guild's of a week (`Team`) and its top ten
//! (`Ranks`, two felts), a member's of a week (`Jouster`), a guild's rating (`Standing`) and a
//! band's draw (`rules::BandDraw`), each packed, and their keys. Each key carries its week
//! (`docs/architecture/contracts-v2.md`, gas rule 3): nothing is reset.

use paved::helpers::packing::{
    TWO_POW_16, TWO_POW_32, TWO_POW_40, TWO_POW_48, TWO_POW_64, TWO_POW_8, TWO_POW_80, TWO_POW_96,
    halves, word,
};
use super::rules::{BandDraw, Place, TOP};

/// A week: the bands with a guild registered (`bands`, bit `b` for band `b`); once paired, its
/// first second (`start`), the joust's opening (`opens`, the calendar's phase 1) and its end
/// (`ends`), read by the games, the settlements and the claims, never the calendar.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Week {
    pub bands: u32,
    pub paired: bool,
    pub start: u64,
    pub opens: u64,
    pub ends: u64,
}

/// A guild's week: whether it registered, its band and index there; the numbers given to its
/// members who entered a game (`entrants`), the members who finished one (`played`), its score
/// (`total` of the ten best, the `eleventh` best) and its outcome (`rules::WIN` to `BYE`, 0 not
/// settled).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Team {
    pub registered: bool,
    pub band: u8,
    pub index: u32,
    pub entrants: u8,
    pub played: u8,
    pub eleventh: u32,
    pub outcome: u8,
    pub total: u64,
}

/// A member's week: the guild they joust for, their games entered, whether one is open and its id,
/// their best (`scored`: a game ended in the week), their number in the guild's week (`member`,
/// from 1), whether they claimed.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Jouster {
    pub guild: u32,
    pub games: u8,
    pub open: bool,
    pub game_id: u32,
    pub best: u32,
    pub scored: bool,
    pub member: u8,
    pub claimed: bool,
}

/// A guild's rating (`rating`, biased by 2^31 in its slot: it may fall under 0) and the week it
/// last registered for (`last`, plus 1: 0 never).
#[derive(Copy, Drop, Serde, Debug, PartialEq)]
pub struct Standing {
    pub rating: i32,
    pub last: u32,
}

/// A guild's top ten, two felts of five places (`places`).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default, starknet::Store)]
pub struct Ranks {
    pub first: felt252,
    pub second: felt252,
}

const BIAS: felt252 = 0x80000000;

fn flag(value: bool) -> u128 {
    if value {
        1
    } else {
        0
    }
}

/// Layout, low half: `bands` [0, 32) · `paired` [32, 40) · `start` [40, 104); high half: `opens`
/// [0, 64) · `ends` [64, 123): the times are seconds, far under 2^59.
pub impl WeekPacking of starknet::storage_access::StorePacking<Week, felt252> {
    fn pack(value: Week) -> felt252 {
        word(
            value.bands.into() + flag(value.paired) * TWO_POW_32 + value.start.into() * TWO_POW_40,
            value.opens.into() + value.ends.into() * TWO_POW_64,
        )
    }

    fn unpack(value: felt252) -> Week {
        let (low, high) = halves(value);
        Week {
            bands: (low % TWO_POW_32).try_into().unwrap(),
            paired: (low / TWO_POW_32) % TWO_POW_8 != 0,
            start: (low / TWO_POW_40).try_into().unwrap(),
            opens: (high % TWO_POW_64).try_into().unwrap(),
            ends: (high / TWO_POW_64).try_into().unwrap(),
        }
    }
}

/// Layout, low half: `registered` [0, 8) · `band` [8, 16) · `index` [16, 48) · `entrants` [48,
/// 56)
/// · `played` [56, 64) · `eleventh` [64, 96) · `outcome` [96, 104); high half: `total`.
pub impl TeamPacking of starknet::storage_access::StorePacking<Team, felt252> {
    fn pack(value: Team) -> felt252 {
        word(
            flag(value.registered)
                + value.band.into() * TWO_POW_8
                + value.index.into() * TWO_POW_16
                + value.entrants.into() * TWO_POW_48
                + value.played.into() * 0x100000000000000
                + value.eleventh.into() * TWO_POW_64
                + value.outcome.into() * TWO_POW_96,
            value.total.into(),
        )
    }

    fn unpack(value: felt252) -> Team {
        let (low, high) = halves(value);
        Team {
            registered: low % TWO_POW_8 != 0,
            band: ((low / TWO_POW_8) % TWO_POW_8).try_into().unwrap(),
            index: ((low / TWO_POW_16) % TWO_POW_32).try_into().unwrap(),
            entrants: ((low / TWO_POW_48) % TWO_POW_8).try_into().unwrap(),
            played: ((low / 0x100000000000000) % TWO_POW_8).try_into().unwrap(),
            eleventh: ((low / TWO_POW_64) % TWO_POW_32).try_into().unwrap(),
            outcome: ((low / TWO_POW_96) % TWO_POW_8).try_into().unwrap(),
            total: high.try_into().unwrap(),
        }
    }
}

/// Layout, low half: `guild` [0, 32) · `games` [32, 40) · `open` [40, 48) · `game_id` [48, 80)
/// ·
/// `best` [80, 112) · `scored` [112, 120) · `member` [120, 128); high half: `claimed`.
pub impl JousterPacking of starknet::storage_access::StorePacking<Jouster, felt252> {
    fn pack(value: Jouster) -> felt252 {
        word(
            value.guild.into()
                + value.games.into() * TWO_POW_32
                + flag(value.open) * TWO_POW_40
                + value.game_id.into() * TWO_POW_48
                + value.best.into() * TWO_POW_80
                + flag(value.scored) * 0x10000000000000000000000000000
                + value.member.into() * 0x1000000000000000000000000000000,
            flag(value.claimed),
        )
    }

    fn unpack(value: felt252) -> Jouster {
        let (low, high) = halves(value);
        Jouster {
            guild: (low % TWO_POW_32).try_into().unwrap(),
            games: ((low / TWO_POW_32) % TWO_POW_8).try_into().unwrap(),
            open: (low / TWO_POW_40) % TWO_POW_8 != 0,
            game_id: ((low / TWO_POW_48) % TWO_POW_32).try_into().unwrap(),
            best: ((low / TWO_POW_80) % TWO_POW_32).try_into().unwrap(),
            scored: (low / 0x10000000000000000000000000000) % TWO_POW_8 != 0,
            member: (low / 0x1000000000000000000000000000000).try_into().unwrap(),
            claimed: high != 0,
        }
    }
}

/// Layout: `rating + 2^31` [0, 32) · `last` [32, 64). An empty slot reads the first rating.
pub impl StandingPacking of starknet::storage_access::StorePacking<Standing, u64> {
    fn pack(value: Standing) -> u64 {
        let rating: felt252 = value.rating.into() + BIAS;
        let biased: u32 = rating.try_into().unwrap();
        biased.into() + value.last.into() * 0x100000000
    }

    fn unpack(value: u64) -> Standing {
        if value == 0 {
            return Standing { rating: super::rules::START_RATING, last: 0 };
        }
        let biased: felt252 = (value % 0x100000000).into();
        Standing {
            rating: (biased - BIAS).try_into().unwrap(),
            last: (value / 0x100000000).try_into().unwrap(),
        }
    }
}

/// Layout, low half: `players` [0, 32) · `a` [32, 64) · `inverse` [64, 96) · `c` [96, 128); high
/// half: `carried` [0, 8) · `from_band` [8, 16) · `from_index` [16, 48) · `down` [48, 56) ·
/// `down_band` [56, 64) · `down_index` [64, 96).
pub impl BandDrawPacking of starknet::storage_access::StorePacking<BandDraw, felt252> {
    fn pack(value: BandDraw) -> felt252 {
        word(
            value.players.into()
                + value.a.into() * TWO_POW_32
                + value.inverse.into() * TWO_POW_64
                + value.c.into() * TWO_POW_96,
            flag(value.carried)
                + value.from_band.into() * TWO_POW_8
                + value.from_index.into() * TWO_POW_16
                + flag(value.down) * TWO_POW_48
                + value.down_band.into() * 0x100000000000000
                + value.down_index.into() * TWO_POW_64,
        )
    }

    fn unpack(value: felt252) -> BandDraw {
        let (low, high) = halves(value);
        BandDraw {
            players: (low % TWO_POW_32).try_into().unwrap(),
            a: ((low / TWO_POW_32) % TWO_POW_32).try_into().unwrap(),
            inverse: ((low / TWO_POW_64) % TWO_POW_32).try_into().unwrap(),
            c: (low / TWO_POW_96).try_into().unwrap(),
            carried: high % TWO_POW_8 != 0,
            from_band: ((high / TWO_POW_8) % TWO_POW_8).try_into().unwrap(),
            from_index: ((high / TWO_POW_16) % TWO_POW_32).try_into().unwrap(),
            down: (high / TWO_POW_48) % TWO_POW_8 != 0,
            down_band: ((high / 0x100000000000000) % TWO_POW_8).try_into().unwrap(),
            down_index: ((high / TWO_POW_64) % TWO_POW_32).try_into().unwrap(),
        }
    }
}

/// A place in 40 bits: `score` [0, 32) · `member` [32, 40).
fn place_bits(place: Place) -> u128 {
    place.score.into() + place.member.into() * TWO_POW_32
}

fn place_of(bits: u128) -> Place {
    Place {
        score: (bits % TWO_POW_32).try_into().unwrap(),
        member: ((bits / TWO_POW_32) % TWO_POW_8).try_into().unwrap(),
    }
}

/// Five places in a felt: three in the low half (40 bits each), two in the high.
fn pack_five(places: Span<Place>, from: u32) -> felt252 {
    let mut low: u128 = 0;
    let mut high: u128 = 0;
    let mut unit: u128 = 1;
    let mut j: u32 = 0;
    while j < 5 {
        if j == 3 {
            unit = 1;
        }
        if from + j < places.len() {
            let bits = place_bits(*places.at(from + j)) * unit;
            if j < 3 {
                low += bits;
            } else {
                high += bits;
            }
        }
        unit *= TWO_POW_40;
        j += 1;
    }
    word(low, high)
}

fn unpack_five(value: felt252, ref places: Array<Place>) {
    let (mut low, mut high) = halves(value);
    let mut j: u32 = 0;
    while j < 5 {
        let place = if j < 3 {
            let place = place_of(low % TWO_POW_40);
            low /= TWO_POW_40;
            place
        } else {
            let place = place_of(high % TWO_POW_40);
            high /= TWO_POW_40;
            place
        };
        // An empty place ends the list: the top has no gap
        if place.member == 0 {
            return;
        }
        places.append(place);
        j += 1;
    }
}

/// The places of a top ten, the highest first (at most `TOP`, none empty).
pub fn places_of(ranks: Ranks) -> Array<Place> {
    let mut places: Array<Place> = array![];
    unpack_five(ranks.first, ref places);
    if places.len() == 5 {
        unpack_five(ranks.second, ref places);
    }
    places
}

/// The slots of a top ten's places.
pub fn ranks_of(places: Span<Place>) -> Ranks {
    assert(places.len() <= TOP, 'Joust: top ten');
    Ranks { first: pack_five(places, 0), second: pack_five(places, 5) }
}

/// The key of a guild's slots of a week: `week` [0, 32) · `guild` [32, 64).
pub fn team_key(week: u32, guild: u32) -> u64 {
    week.into() + Into::<u32, u64>::into(guild) * 0x100000000
}

/// The key of a band's draw of a week: `week` [0, 32) · `band` [32, 40).
pub fn band_key(week: u32, band: u8) -> u64 {
    week.into() + Into::<u8, u64>::into(band) * 0x100000000
}

/// The key of a registration's guild: `week` [0, 32) · `band` [32, 40) · `index` [40, 72).
pub fn entry_key(week: u32, band: u8, index: u32) -> u128 {
    week.into() + band.into() * TWO_POW_32 + index.into() * TWO_POW_40
}

#[cfg(test)]
mod tests {
    use paved::joust::rules::{BandDraw, Place};
    use super::{
        BandDrawPacking, Jouster, JousterPacking, Standing, StandingPacking, Team, TeamPacking,
        Week, WeekPacking, entry_key, places_of, ranks_of, team_key,
    };

    #[test]
    fn test_slots_round_trip_at_bounds() {
        let week = Week {
            bands: 0xffffffff,
            paired: true,
            start: 0xffffffffffffff,
            opens: 0xffffffffffffffff,
            ends: 0x7ffffffffffffff,
        };
        assert_eq!(WeekPacking::unpack(WeekPacking::pack(week)), week);
        let team = Team {
            registered: true,
            band: 31,
            index: 0xffffffff,
            entrants: 50,
            played: 50,
            eleventh: 0xffffffff,
            outcome: 4,
            total: 0xffffffffffffffff,
        };
        assert_eq!(TeamPacking::unpack(TeamPacking::pack(team)), team);
        let jouster = Jouster {
            guild: 0xffffffff,
            games: 3,
            open: true,
            game_id: 0xffffffff,
            best: 0xffffffff,
            scored: true,
            member: 0xff,
            claimed: true,
        };
        assert_eq!(JousterPacking::unpack(JousterPacking::pack(jouster)), jouster);
        assert_eq!(JousterPacking::pack(Default::default()), 0);
        let draw = BandDraw {
            players: 0xffffffff,
            a: 0xfffffffe,
            inverse: 0xfffffffd,
            c: 0xfffffffc,
            carried: true,
            from_band: 31,
            from_index: 0xffffffff,
            down: true,
            down_band: 30,
            down_index: 0xfffffffb,
        };
        assert_eq!(BandDrawPacking::unpack(BandDrawPacking::pack(draw)), draw);
    }

    #[test]
    fn test_a_rating_may_fall_under_zero_and_starts_at_1000() {
        assert_eq!(StandingPacking::unpack(0), Standing { rating: 1_000, last: 0 });
        let low = Standing { rating: -2_147_483_648, last: 0xffffffff };
        assert_eq!(StandingPacking::unpack(StandingPacking::pack(low)), low);
        let high = Standing { rating: 2_147_483_647, last: 1 };
        assert_eq!(StandingPacking::unpack(StandingPacking::pack(high)), high);
        let zero = Standing { rating: 0, last: 3 };
        assert_eq!(StandingPacking::unpack(StandingPacking::pack(zero)), zero);
    }

    #[test]
    fn test_a_top_ten_round_trips() {
        let mut places: Array<Place> = array![];
        let mut k: u8 = 10;
        while k > 0 {
            places.append(Place { score: 0xffffff00 + k.into(), member: k + 40 });
            let back = places_of(ranks_of(places.span()));
            assert_eq!(back, places);
            k -= 1;
        }
        assert_eq!(places_of(ranks_of(array![].span())).len(), 0);
        // A best of 0 keeps its place
        let zero = array![Place { score: 0, member: 1 }];
        assert_eq!(places_of(ranks_of(zero.span())), zero);
    }

    #[test]
    fn test_keys_differ_by_each_field() {
        assert(team_key(1, 2) != team_key(2, 1), 'team');
        assert(entry_key(1, 2, 3) != entry_key(1, 3, 2), 'entry');
        assert(entry_key(1, 2, 3) != entry_key(2, 2, 3), 'entry week');
    }
}
