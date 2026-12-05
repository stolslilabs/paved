//! The Tournament's slots (#1194, C2): a player's of a week (`Entrant`), a group's draw of a week
//! (`GroupDraw`) and a side's game of a round (`rules::Duel`), each one felt, and their keys. Each
//! key carries its week (`docs/architecture/contracts-v2.md`, gas rule 3): nothing is reset.

use paved::helpers::packing::{
    TWO_POW_16, TWO_POW_32, TWO_POW_40, TWO_POW_48, TWO_POW_64, TWO_POW_8, halves, word,
};
use super::rules::Duel;

/// A player's slot of a week: their league group then (`group`, 0 to 8) and their index in it
/// (`index`, from 0), whether they registered; the last round they entered (`last`, 0: none) and
/// where they play, written by their first entry (the group they play in, their bracket and
/// seat); whether they claimed.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Entrant {
    pub registered: bool,
    pub group: u8,
    pub index: u32,
    pub last: u8,
    pub claimed: bool,
    pub into: u8,
    pub seat: u8,
    pub bracket: u32,
}

/// A group's draw of a week, written by the draw for each group with a player: the group it plays
/// in (`into`), its first index there (`offset`), the players there (`players`), and their shuffle
/// (`a`, `c`, `rules::shuffle`). `players` 0: not drawn.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct GroupDraw {
    pub into: u8,
    pub offset: u32,
    pub players: u32,
    pub a: u32,
    pub c: u32,
}

/// Layout: `registered` [0, 8) · `group` [8, 16) · `index` [16, 48) · `last` [48, 56) ·
/// `claimed`
/// [56, 64) · `into` [64, 72) · `seat` [72, 80) · `bracket` [80, 112).
pub impl EntrantPacking of starknet::storage_access::StorePacking<Entrant, u128> {
    fn pack(value: Entrant) -> u128 {
        let registered: u128 = if value.registered {
            1
        } else {
            0
        };
        let claimed: u128 = if value.claimed {
            1
        } else {
            0
        };
        registered
            + value.group.into() * TWO_POW_8
            + value.index.into() * TWO_POW_16
            + value.last.into() * TWO_POW_48
            + claimed * 0x100000000000000
            + value.into.into() * TWO_POW_64
            + value.seat.into() * 0x1000000000000000000
            + value.bracket.into() * 0x100000000000000000000
    }

    fn unpack(value: u128) -> Entrant {
        Entrant {
            registered: value % TWO_POW_8 != 0,
            group: ((value / TWO_POW_8) % TWO_POW_8).try_into().unwrap(),
            index: ((value / TWO_POW_16) % TWO_POW_32).try_into().unwrap(),
            last: ((value / TWO_POW_48) % TWO_POW_8).try_into().unwrap(),
            claimed: (value / 0x100000000000000) % TWO_POW_8 != 0,
            into: ((value / TWO_POW_64) % TWO_POW_8).try_into().unwrap(),
            seat: ((value / 0x1000000000000000000) % TWO_POW_8).try_into().unwrap(),
            bracket: (value / 0x100000000000000000000).try_into().unwrap(),
        }
    }
}

/// Layout, low half: `into` [0, 8) · `offset` [8, 40) · `players` [40, 72) · `a` [72, 104); high
/// half: `c`.
pub impl GroupDrawPacking of starknet::storage_access::StorePacking<GroupDraw, felt252> {
    fn pack(value: GroupDraw) -> felt252 {
        word(
            value.into.into()
                + value.offset.into() * TWO_POW_8
                + value.players.into() * TWO_POW_40
                + value.a.into() * 0x1000000000000000000,
            value.c.into(),
        )
    }

    fn unpack(value: felt252) -> GroupDraw {
        let (low, high) = halves(value);
        GroupDraw {
            into: (low % TWO_POW_8).try_into().unwrap(),
            offset: ((low / TWO_POW_8) % TWO_POW_32).try_into().unwrap(),
            players: ((low / TWO_POW_40) % TWO_POW_32).try_into().unwrap(),
            a: (low / 0x1000000000000000000).try_into().unwrap(),
            c: high.try_into().unwrap(),
        }
    }
}

/// Layout: `game_id` [0, 32) · `score` [32, 64) · `time` [64, 128).
pub impl DuelPacking of starknet::storage_access::StorePacking<Duel, u128> {
    fn pack(value: Duel) -> u128 {
        value.game_id.into() + value.score.into() * TWO_POW_32 + value.time.into() * TWO_POW_64
    }

    fn unpack(value: u128) -> Duel {
        Duel {
            game_id: (value % TWO_POW_32).try_into().unwrap(),
            score: ((value / TWO_POW_32) % TWO_POW_32).try_into().unwrap(),
            time: (value / TWO_POW_64).try_into().unwrap(),
        }
    }
}

/// The key of a group's count and draw of a week: `week` [0, 32) · `group` [32, 40).
pub fn group_key(week: u32, group: u8) -> u64 {
    week.into() + Into::<u8, u64>::into(group) * 0x100000000
}

/// The key of a side's game of a round: `week` [0, 32) · the group played in [32, 40) · `round`
/// [40, 48) · `side` [48, 56) · `bracket` [56, 88).
pub fn duel_key(week: u32, into: u8, bracket: u32, round: u8, side: u8) -> u128 {
    week.into()
        + into.into() * TWO_POW_32
        + round.into() * TWO_POW_40
        + side.into() * TWO_POW_48
        + bracket.into() * 0x100000000000000
}

#[cfg(test)]
mod tests {
    use super::{Duel, DuelPacking, Entrant, EntrantPacking, GroupDraw, GroupDrawPacking, duel_key};

    #[test]
    fn test_slots_round_trip() {
        let entrant = Entrant {
            registered: true,
            group: 8,
            index: 0xffffffff,
            last: 6,
            claimed: true,
            into: 7,
            seat: 63,
            bracket: 0xffffffff,
        };
        assert_eq!(EntrantPacking::unpack(EntrantPacking::pack(entrant)), entrant);
        let none: Entrant = Default::default();
        assert_eq!(EntrantPacking::pack(none), 0);
        let draw = GroupDraw {
            into: 8, offset: 0xffffffff, players: 0xffffffff, a: 0xfffffffe, c: 0xfffffffd,
        };
        assert_eq!(GroupDrawPacking::unpack(GroupDrawPacking::pack(draw)), draw);
        let duel = Duel { game_id: 0xffffffff, score: 0xffffffff, time: 0xffffffffffffffff };
        assert_eq!(DuelPacking::unpack(DuelPacking::pack(duel)), duel);
    }

    #[test]
    fn test_duel_keys_differ_by_each_field() {
        let key = duel_key(3, 2, 1, 4, 5);
        assert(key != duel_key(4, 2, 1, 4, 5), 'week');
        assert(key != duel_key(3, 3, 1, 4, 5), 'into');
        assert(key != duel_key(3, 2, 2, 4, 5), 'bracket');
        assert(key != duel_key(3, 2, 1, 5, 5), 'round');
        assert(key != duel_key(3, 2, 1, 4, 6), 'side');
    }
}
