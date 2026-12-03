//! A player's chests in one felt (#1187, B3; `docs/architecture/village-rewards.md`): the pending
//! queue, the chain day and the PvP chests granted that day (gas rule 3: the day in the felt, no
//! reset), and the open chest. A grant, an opening and a claim each read and write this one slot.

use paved::helpers::packing::{
    MASK_32, MASK_64, MASK_8, TWO_POW_32, TWO_POW_40, TWO_POW_64, TWO_POW_8, halves, word,
};

const TWO_POW_72: u128 = 0x1000000000000000000;
const TWO_POW_104: u128 = 0x100000000000000000000000000;

/// A pending chest, one byte: `rank` [0, 2) (1 basic, 2 rare, 3 epic) · `league` [2, 7) (0 to 22,
/// the caller's when granted) · `origin` [7] (0 PvP, 1 Story).
pub const ENTRY_RANK: u8 = 0x3;
pub const ENTRY_LEAGUE_UNIT: u8 = 0x4;
pub const ENTRY_LEAGUE_MASK: u8 = 0x1f;
pub const ENTRY_ORIGIN_UNIT: u8 = 0x80;

/// A player's chests (key `player_id`). Layout, low half: `pending` [0, 64) (up to 8 entries of a
/// byte, the oldest in the low byte) · `count` [64, 72) (the entries in `pending`) · `day`
/// [72, 104) (the chain day of the last PvP grant) · `today` [104, 112) (the PvP chests granted on
/// `day`); high half: `rank` [0, 8) (the open chest's, 0 none) · `plans` [8, 32) (its plans, a
/// byte each, the first in the low byte) · `cobbles` [32, 40) (the Cobbles it held, credited at
/// the opening) · `opened` [40, 72) (the chests opened so far, the draw's index).
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Chests {
    pub pending: u64,
    pub count: u8,
    pub day: u32,
    pub today: u8,
    pub rank: u8,
    pub plans: u32,
    pub cobbles: u8,
    pub opened: u32,
}

pub impl ChestsPacking of starknet::storage_access::StorePacking<Chests, felt252> {
    fn pack(value: Chests) -> felt252 {
        let low: u128 = value.pending.into()
            + value.count.into() * TWO_POW_64
            + value.day.into() * TWO_POW_72
            + value.today.into() * TWO_POW_104;
        let high: u128 = value.rank.into()
            + value.plans.into() * TWO_POW_8
            + value.cobbles.into() * TWO_POW_32
            + value.opened.into() * TWO_POW_40;
        word(low, high)
    }

    fn unpack(value: felt252) -> Chests {
        let (low, high) = halves(value);
        Chests {
            pending: (low & MASK_64).try_into().unwrap(),
            count: ((low / TWO_POW_64) & MASK_8).try_into().unwrap(),
            day: ((low / TWO_POW_72) & MASK_32).try_into().unwrap(),
            today: ((low / TWO_POW_104) & MASK_8).try_into().unwrap(),
            rank: (high & MASK_8).try_into().unwrap(),
            plans: ((high / TWO_POW_8) & 0xffffff).try_into().unwrap(),
            cobbles: ((high / TWO_POW_32) & MASK_8).try_into().unwrap(),
            opened: ((high / TWO_POW_40) & MASK_32).try_into().unwrap(),
        }
    }
}

/// A pending entry's byte.
pub fn entry(rank: u8, league: u8, origin: u8) -> u8 {
    rank + (league & ENTRY_LEAGUE_MASK) * ENTRY_LEAGUE_UNIT + origin * ENTRY_ORIGIN_UNIT
}

/// The rank, the league and the origin of an entry's byte.
pub fn entry_fields(entry: u8) -> (u8, u8, u8) {
    (entry & ENTRY_RANK, (entry / ENTRY_LEAGUE_UNIT) & ENTRY_LEAGUE_MASK, entry / ENTRY_ORIGIN_UNIT)
}

/// `2^(8 x index)`, the unit of the entry `index` (0 to 7) of the queue.
fn unit_of(index: u8) -> u64 {
    match index {
        0 => 0x1,
        1 => 0x100,
        2 => 0x10000,
        3 => 0x1000000,
        4 => 0x100000000,
        5 => 0x10000000000,
        6 => 0x1000000000000,
        _ => 0x100000000000000,
    }
}

#[generate_trait]
pub impl ChestsImpl of ChestsTrait {
    /// The PvP chests granted today, at chain day `day`: a felt of an earlier day reads 0.
    fn today_at(self: @Chests, day: u32) -> u8 {
        if *self.day == day {
            *self.today
        } else {
            0
        }
    }

    /// Appends `entry` at the end of the queue; the caller checked there is room.
    fn push(ref self: Chests, entry: u8) {
        self.pending += entry.into() * unit_of(self.count);
        self.count += 1;
    }

    /// The entry `index` of the queue; the caller checked it is under `count`.
    fn at(self: @Chests, index: u8) -> u8 {
        ((*self.pending / unit_of(index)) & 0xff).try_into().unwrap()
    }

    /// Removes the entry `index` (under `count`), the later ones moving down one place, and
    /// returns it.
    fn take(ref self: Chests, index: u8) -> u8 {
        let unit = unit_of(index);
        let taken = self.at(index);
        let below = self.pending % unit;
        let above: u64 = if index == 7 {
            0
        } else {
            self.pending / (unit * 0x100)
        };
        self.pending = below + above * unit;
        self.count -= 1;
        taken
    }
}
