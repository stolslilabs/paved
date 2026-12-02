//! The `Spoils` port (#1185, B1; `docs/architecture/contracts-v2.md`, section 3): what a game over
//! gives a player, in one packed argument, so an attack's or a run's end makes one call to the
//! `Account`. Owned by `LevelComponent`'s host, `Account`: the remote side is `ISpoils::grant`.
//! The XP itself is `Missions`' (A4): `Account` forwards it through the `Experience` port, one
//! call. B1 builds the XP part; the chest (#1187, B3) and the cobbles (#1192, B8)
//! are refused until their issues read them.

use paved::helpers::packing::{MASK_32, MASK_8};

/// The spoils of one game over. Packed low to high: `xp` [0, 32) · `chest` [32, 40) (0 none, 1
/// basic, 2 rare, 3 epic) · `source` [40, 48) (the `XpGained` source) · `league` [48, 56) (the
/// caller's knowledge, for the chest's Cobble chance) · `cobbles` [56, 88).
#[derive(Copy, Drop, Debug, PartialEq, Default)]
pub struct Spoils {
    pub xp: u32,
    pub chest: u8,
    pub source: u8,
    pub league: u8,
    pub cobbles: u32,
}

const TWO_POW_32: u128 = 0x100000000;
const TWO_POW_40: u128 = 0x10000000000;
const TWO_POW_48: u128 = 0x1000000000000;
const TWO_POW_56: u128 = 0x100000000000000;

#[generate_trait]
pub impl SpoilsImpl of SpoilsTrait {
    fn pack(self: Spoils) -> felt252 {
        let word: u128 = self.xp.into()
            + self.chest.into() * TWO_POW_32
            + self.source.into() * TWO_POW_40
            + self.league.into() * TWO_POW_48
            + self.cobbles.into() * TWO_POW_56;
        word.into()
    }

    /// The spoils of a packed felt; a felt with bits above 88 does not unpack.
    fn unpack(value: felt252) -> Spoils {
        let word: u128 = value.try_into().expect('Spoils: invalid');
        let cobbles: u32 = (word / TWO_POW_56).try_into().expect('Spoils: invalid');
        Spoils {
            xp: (word & MASK_32).try_into().unwrap(),
            chest: ((word / TWO_POW_32) & MASK_8).try_into().unwrap(),
            source: ((word / TWO_POW_40) & MASK_8).try_into().unwrap(),
            league: ((word / TWO_POW_48) & MASK_8).try_into().unwrap(),
            cobbles,
        }
    }
}

/// What a feature that ends a game needs from the ledger: one grant per game over.
pub trait SpoilsPort<TContractState> {
    fn grant(ref self: TContractState, player_id: felt252, spoils: Spoils);
}

/// The remote side: the entry point the ledger's contract exposes. `spoils` is `Spoils` packed.
#[starknet::interface]
pub trait ISpoils<TContractState> {
    /// Grants `player_id` the spoils of one game over: an allowed caller only. The XP is stopped
    /// at the cap; `XpGained` carries what was kept.
    fn grant(ref self: TContractState, player_id: felt252, spoils: felt252);
}
