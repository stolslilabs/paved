//! The account slot of the Cobbles ledger (in `Account` since #1182; moved from
//! `systems/setup.cairo`, #1181): its packing and the XP's saturating sum. The `Purse` record is in
//! `paved::systems::account`, whose ABI names it. The lifetime counts, the credits and the claimed
//! achievements moved to `Missions`' record (`paved::missions::packing::RecordPacking`).

use paved::helpers::packing::{MASK_64, TWO_POW_64, halves, word};
use paved::level::curve::MAX_XP;
use paved::systems::account::Purse;

/// Layout: `cobbles` [0, 64) · `xp` [64, 91).
pub impl PursePacking of starknet::storage_access::StorePacking<Purse, felt252> {
    fn pack(value: Purse) -> felt252 {
        word(value.cobbles.into() + value.xp.into() * TWO_POW_64, 0)
    }

    fn unpack(value: felt252) -> Purse {
        let (low, _) = halves(value);
        Purse {
            cobbles: (low & MASK_64).try_into().unwrap(),
            xp: (low / TWO_POW_64).try_into().unwrap(),
        }
    }
}

#[generate_trait]
pub impl PurseImpl of PurseTrait {
    /// Adds `xp` to the XP, saturating at `MAX_XP`; returns the XP added.
    fn add_xp(ref self: Purse, xp: u32) -> u32 {
        let room = MAX_XP - self.xp;
        let added = if xp > room {
            room
        } else {
            xp
        };
        self.xp += added;
        added
    }
}
