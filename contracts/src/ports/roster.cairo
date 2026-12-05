//! The `Roster` port (#1195, C3; `docs/architecture/contracts-v2.md`, section 3): a player's guild,
//! rank and joining time in one felt, which `Guild` owns (`GuildComponent`). The Joust (#1196, C4)
//! lives in `Guild` and reads it locally, with no call; another contract reads the view `IRoster::
//! member`, which checks no caller.
//!
//! As built, the joining time is the second (`joined_at`, 48 bits), widened from the section 3
//! table's week: a week is a function of it, and the Joust's rules may need finer.

use paved::helpers::packing::{MASK_32, MASK_8, halves, word};
use starknet::ContractAddress;

pub trait RosterPort<TContractState> {
    /// `pack(guild, rank, joined_at)` of `player`; 0 for a player in no guild.
    fn member(self: @TContractState, player: ContractAddress) -> felt252;
}

/// The remote side: `Guild`'s view.
#[starknet::interface]
pub trait IRoster<TContractState> {
    fn member(self: @TContractState, player: ContractAddress) -> felt252;
}

/// Layout: `guild` [0, 32) · `rank` [32, 40) · `joined_at` [40, 88).
pub fn pack(guild: u32, rank: u8, joined_at: u64) -> felt252 {
    word(guild.into() + rank.into() * 0x100000000 + joined_at.into() * 0x10000000000, 0)
}

/// `(guild, rank, joined_at)` of a packed felt.
pub fn unpack(value: felt252) -> (u32, u8, u64) {
    let (low, _) = halves(value);
    (
        (low & MASK_32).try_into().unwrap(),
        ((low / 0x100000000) & MASK_8).try_into().unwrap(),
        (low / 0x10000000000).try_into().unwrap(),
    )
}

#[cfg(test)]
mod tests {
    use super::{pack, unpack};

    #[test]
    fn test_roster_round_trip() {
        assert_eq!(unpack(pack(0xffffffff, 4, 0xffffffffffff)), (0xffffffff, 4, 0xffffffffffff));
        assert_eq!(pack(0, 0, 0), 0);
    }
}
