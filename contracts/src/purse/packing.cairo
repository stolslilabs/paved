//! The account slot of the Cobbles ledger (in `Account` since #1182; moved from
//! `systems/setup.cairo`, #1181): its packing. The `Purse` record is in `paved::systems::account`,
//! whose ABI names it. The lifetime counts, the credits and the claimed achievements are in
//! `Missions`' record (`paved::missions::packing::RecordPacking`): a game over writes that one
//! slot. The XP is here, with the cobbles (#1185): a grant and a purchase that asks a level read
//! one slot.

use paved::helpers::packing::{TWO_POW_64, TWO_POW_64_NZ, TWO_POW_96, halves, word};
use paved::systems::account::Purse;

const TWO_POW_32_NZ: NonZero<u128> = 0x100000000;

/// Layout: `cobbles` [0, 64) · `xp` [64, 96) (at most `XP_CAP` once credited) · `shop` [96, 128),
/// the day of the last tile bought and that day's offers bought (#1188; read by
/// `paved::shop::rules::bought_on`), in the low half, split by two divisions; `estate` [128, 136)
/// in the high half, the Town Hall's byte as stored (#1186; its fields are read by
/// `paved::estate::rules` only where they are used): a read or a write of the cobbles pays one
/// conversion more.
pub impl PursePacking of starknet::storage_access::StorePacking<Purse, felt252> {
    fn pack(value: Purse) -> felt252 {
        word(
            value.cobbles.into() + value.xp.into() * TWO_POW_64 + value.shop.into() * TWO_POW_96,
            value.estate.into(),
        )
    }

    fn unpack(value: felt252) -> Purse {
        let (low, high) = halves(value);
        let (above, cobbles) = DivRem::div_rem(low, TWO_POW_64_NZ);
        let (shop, xp) = DivRem::div_rem(above, TWO_POW_32_NZ);
        Purse {
            cobbles: cobbles.try_into().unwrap(),
            xp: xp.try_into().unwrap(),
            estate: high.try_into().unwrap(),
            shop: shop.try_into().unwrap(),
        }
    }
}

#[generate_trait]
pub impl PurseImpl of PurseTrait {
    /// Adds `xp` to the XP, stopped at `XP_CAP` (`paved::level::curve::add_xp`); returns the XP
    /// kept.
    fn add_xp(ref self: Purse, xp: u32) -> u32 {
        let (total, kept) = paved::level::curve::add_xp(self.xp, xp);
        self.xp = total;
        kept
    }
}
