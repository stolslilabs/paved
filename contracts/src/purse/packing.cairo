//! The account slot of the Cobbles ledger (moved from `systems/setup.cairo`, #1181): its packing
//! and the sums the reports and the credits make in it. The `Account` record itself stays in
//! `paved::systems::setup`, whose ABI names it.

use paved::helpers::packing::{
    MASK_16, MASK_64, TWO_POW_112, TWO_POW_16, TWO_POW_32, TWO_POW_64, TWO_POW_64_NZ, TWO_POW_80,
    TWO_POW_96, add_u16, field, halves, word,
};
use paved::level::curve::MAX_XP;
use paved::systems::setup::Account;
use quiver_achievement::types::batch::TaskProgress as AchievementProgress;

pub impl AccountPacking of starknet::storage_access::StorePacking<Account, felt252> {
    fn pack(value: Account) -> felt252 {
        let low: u128 = value.cobbles.into()
            + value.credits.into() * TWO_POW_64
            + value.games.into() * TWO_POW_80
            + value.forests.into() * TWO_POW_96
            + value.wonders.into() * TWO_POW_112;
        let high: u128 = value.big.into()
            + value.high.into() * TWO_POW_16
            + value.achievements_claimed.into() * TWO_POW_32
            + value.xp.into() * TWO_POW_96;
        word(low, high)
    }

    fn unpack(value: felt252) -> Account {
        let (low, high) = halves(value);
        let (xp, claimed) = DivRem::div_rem(high / TWO_POW_32, TWO_POW_64_NZ);
        Account {
            cobbles: (low & MASK_64).try_into().unwrap(),
            credits: field(low, TWO_POW_64, MASK_16).try_into().unwrap(),
            games: field(low, TWO_POW_80, MASK_16).try_into().unwrap(),
            forests: field(low, TWO_POW_96, MASK_16).try_into().unwrap(),
            wonders: (low / TWO_POW_112).try_into().unwrap(),
            big: (high & MASK_16).try_into().unwrap(),
            high: field(high, TWO_POW_16, MASK_16).try_into().unwrap(),
            achievements_claimed: claimed.try_into().unwrap(),
            xp: xp.try_into().unwrap(),
        }
    }
}

#[generate_trait]
pub impl AccountImpl of AccountTrait {
    /// Adds the achievement entries of a game over to the lifetime counts (tasks 1, 4, 5, 6, 7).
    fn add(ref self: Account, entries: Span<AchievementProgress>) {
        for entry in entries {
            let count = *entry.count;
            match *entry.task_id {
                0 => {},
                1 => { self.games = add_u16(self.games, count); },
                2 | 3 => {},
                4 => { self.forests = add_u16(self.forests, count); },
                5 => { self.wonders = add_u16(self.wonders, count); },
                6 => { self.big = add_u16(self.big, count); },
                7 => { self.high = add_u16(self.high, count); },
                _ => {},
            }
        }
    }

    /// Adds `xp` to the XP, saturating at `MAX_XP`; returns the XP added.
    fn add_xp(ref self: Account, xp: u32) -> u32 {
        let room = MAX_XP - self.xp;
        let added = if xp > room {
            room
        } else {
            xp
        };
        self.xp += added;
        added
    }

    /// The lifetime count of an achievement task (1, 4, 5, 6 or 7); 0 for any other. Task 10 (the
    /// tutorial) is read from `tutorial_claims`, task 23 (the groups reached) from `league_groups`,
    /// by the claim.
    fn count(self: @Account, task: u32) -> u32 {
        match task {
            0 => 0,
            1 => (*self.games).into(),
            2 | 3 => 0,
            4 => (*self.forests).into(),
            5 => (*self.wonders).into(),
            6 => (*self.big).into(),
            7 => (*self.high).into(),
            _ => 0,
        }
    }
}
