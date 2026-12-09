//! The cobble packs (cobbles v1, 2.2; moved from `systems/setup.cairo`, #1181): their ids and the
//! packing of a pack. The `Pack` record itself is in `paved::systems::account`, whose ABI names
//! it.

use paved::helpers::packing::{MASK_32, TWO_POW_32, halves, word};
use paved::systems::account::Pack;

/// The pack ids: 1 to 8 (cobbles v1, 2.2).
pub const MAX_PACK_ID: u8 = 8;

pub impl PackPacking of starknet::storage_access::StorePacking<Pack, felt252> {
    fn pack(value: Pack) -> felt252 {
        let active: u128 = if value.active {
            TWO_POW_32
        } else {
            0
        };
        word(value.price, value.cobbles.into() + active)
    }

    fn unpack(value: felt252) -> Pack {
        let (low, high) = halves(value);
        Pack {
            cobbles: (high & MASK_32).try_into().unwrap(),
            price: low,
            active: high / TWO_POW_32 != 0,
        }
    }
}
