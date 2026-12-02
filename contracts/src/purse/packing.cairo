//! The account slot of the Cobbles ledger (in `Account` since #1182; moved from
//! `systems/setup.cairo`, #1181): its packing. The `Purse` record is in `paved::systems::account`,
//! whose ABI names it. The XP, the lifetime counts, the credits and the claimed achievements are in
//! `Missions`' record (`paved::missions::packing::RecordPacking`): a game over writes that one
//! slot.

use paved::helpers::packing::{MASK_64, halves, word};
use paved::systems::account::Purse;

/// Layout: `cobbles` [0, 64).
pub impl PursePacking of starknet::storage_access::StorePacking<Purse, felt252> {
    fn pack(value: Purse) -> felt252 {
        word(value.cobbles.into(), 0)
    }

    fn unpack(value: felt252) -> Purse {
        let (low, _) = halves(value);
        Purse { cobbles: (low & MASK_64).try_into().unwrap() }
    }
}
