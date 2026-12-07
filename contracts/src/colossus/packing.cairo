//! The Colossus's felts (#1199, C7): a week's site, a board's counters, a builder's week, a place
//! of the top ten. Each is read once and written once by a transaction that changes it
//! (`docs/architecture/contracts-v2.md`, gas rule 1).

use paved::helpers::packing::{
    MASK_16, MASK_32, MASK_64, MASK_8, TWO_POW_16, TWO_POW_32, TWO_POW_64, halves, word,
};

const TWO_POW_48: u128 = 0x1000000000000;
const TWO_POW_72: u128 = 0x1000000000000000000;
const TWO_POW_76: u128 = 0x10000000000000000000;
const TWO_POW_77: u128 = 0x20000000000000000000;
const TWO_POW_80: u128 = 0x100000000000000000000;
const TWO_POW_84: u128 = 0x1000000000000000000000;
const TWO_POW_85: u128 = 0x2000000000000000000000;
const MASK_4: u128 = 0xf;

/// A week's site: opened (its seed drawn, its size set), its rings, the stones set on it (the
/// gauge: over its cells), the builders who laid a tile, the tiers reached (bit `t`) and the
/// boards raised (a tile only once every board is: the gauge counts every board's start).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Site {
    pub opened: bool,
    pub rings: u8,
    pub stones: u32,
    pub builders: u32,
    pub tiers: u8,
    pub raised: u16,
}

/// Layout: `stones` [0, 32) · `builders` [32, 64) · `rings` [64, 72) · `tiers` [72, 76) ·
/// `opened` [76, 77) · `raised` [77, 93).
pub impl SitePacking of starknet::storage_access::StorePacking<Site, felt252> {
    fn pack(value: Site) -> felt252 {
        let opened: u128 = if value.opened {
            1
        } else {
            0
        };
        (value.stones.into()
            + value.builders.into() * TWO_POW_32
            + value.rings.into() * TWO_POW_64
            + value.tiers.into() * TWO_POW_72
            + opened * TWO_POW_76
            + value.raised.into() * TWO_POW_77)
            .into()
    }

    fn unpack(value: felt252) -> Site {
        let (low, _) = halves(value);
        Site {
            opened: (low / TWO_POW_76) & 1 == 1,
            rings: ((low / TWO_POW_64) & MASK_8).try_into().unwrap(),
            stones: (low & MASK_32).try_into().unwrap(),
            builders: ((low / TWO_POW_32) & MASK_32).try_into().unwrap(),
            tiers: ((low / TWO_POW_72) & MASK_4).try_into().unwrap(),
            raised: ((low / TWO_POW_77) & MASK_16).try_into().unwrap(),
        }
    }
}

/// A board's counters: raised (its start drawn), its holes left and its stones (the sealed holes
/// included).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Board {
    pub raised: bool,
    pub holes: u16,
    pub stones: u16,
}

/// Layout: `holes` [0, 16) · `stones` [16, 32) · `raised` [32, 33).
pub impl BoardPacking of starknet::storage_access::StorePacking<Board, felt252> {
    fn pack(value: Board) -> felt252 {
        let raised: u128 = if value.raised {
            1
        } else {
            0
        };
        (value.holes.into() + value.stones.into() * TWO_POW_16 + raised * TWO_POW_32).into()
    }

    fn unpack(value: felt252) -> Board {
        let (low, _) = halves(value);
        Board {
            raised: (low / TWO_POW_32) & 1 == 1,
            holes: (low & MASK_16).try_into().unwrap(),
            stones: ((low / TWO_POW_16) & MASK_16).try_into().unwrap(),
        }
    }
}

/// A builder's week: the cards of the hand used (bit `3 d + s`), the tiles laid, the stones set
/// and when that total was reached (a tie of the top ten goes to the earlier), the tiers claimed
/// (bit `t`), whether the top ten's Cobbles were claimed, and whether the builder is in the top
/// ten.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Builder {
    pub used: u32,
    pub tiles: u16,
    pub stones: u32,
    pub at: u64,
    pub claimed: u8,
    pub top_claimed: bool,
    pub in_top: bool,
}

/// Layout, low half: `used` [0, 32) · `tiles` [32, 48) · `stones` [48, 80) · `claimed` [80, 84)
/// ·
/// `top_claimed` [84, 85) · `in_top` [85, 86); high half: `at` [0, 64).
pub impl BuilderPacking of starknet::storage_access::StorePacking<Builder, felt252> {
    fn pack(value: Builder) -> felt252 {
        let top_claimed: u128 = if value.top_claimed {
            1
        } else {
            0
        };
        let in_top: u128 = if value.in_top {
            1
        } else {
            0
        };
        word(
            value.used.into()
                + value.tiles.into() * TWO_POW_32
                + value.stones.into() * TWO_POW_48
                + value.claimed.into() * TWO_POW_80
                + top_claimed * TWO_POW_84
                + in_top * TWO_POW_85,
            value.at.into(),
        )
    }

    fn unpack(value: felt252) -> Builder {
        let (low, high) = halves(value);
        Builder {
            used: (low & MASK_32).try_into().unwrap(),
            tiles: ((low / TWO_POW_32) & MASK_16).try_into().unwrap(),
            stones: ((low / TWO_POW_48) & MASK_32).try_into().unwrap(),
            at: (high & MASK_64).try_into().unwrap(),
            claimed: ((low / TWO_POW_80) & MASK_4).try_into().unwrap(),
            top_claimed: (low / TWO_POW_84) & 1 == 1,
            in_top: (low / TWO_POW_85) & 1 == 1,
        }
    }
}

/// A place of the top ten: the builder (0: empty), their stones and when they reached them.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Place {
    pub player: felt252,
    pub stones: u32,
    pub at: u64,
}

/// The score felt of a place: `stones` [0, 32) · `at` [32, 96).
pub fn score_word(stones: u32, at: u64) -> felt252 {
    (stones.into() + at.into() * TWO_POW_32).into()
}

pub fn score_of(value: felt252) -> (u32, u64) {
    let (low, _) = halves(value);
    ((low & MASK_32).try_into().unwrap(), ((low / TWO_POW_32) & MASK_64).try_into().unwrap())
}

/// Whether `a` ranks before `b`: more stones, then the earlier total, then the lower address. An
/// empty place ranks last.
pub fn before(a: Place, b: Place) -> bool {
    if b.player == 0 {
        return a.player != 0;
    }
    if a.player == 0 {
        return false;
    }
    if a.stones != b.stones {
        return a.stones > b.stones;
    }
    if a.at != b.at {
        return a.at < b.at;
    }
    let pa: u256 = a.player.into();
    let pb: u256 = b.player.into();
    pa < pb
}

#[cfg(test)]
mod tests {
    use super::{
        Board, BoardPacking, Builder, BuilderPacking, Place, Site, SitePacking, before, score_of,
        score_word,
    };

    #[test]
    fn test_packing_round_trips() {
        let site = Site {
            opened: true, rings: 20, stones: 0xffffffff, builders: 7, tiers: 0xf, raised: 1677,
        };
        assert_eq!(SitePacking::unpack(SitePacking::pack(site)), site);
        let board = Board { raised: true, holes: 144, stones: 256 };
        assert_eq!(BoardPacking::unpack(BoardPacking::pack(board)), board);
        let builder = Builder {
            used: 0x1fffff,
            tiles: 21,
            stones: 0xffffffff,
            at: 0xffffffffffffffff,
            claimed: 0xf,
            top_claimed: true,
            in_top: true,
        };
        assert_eq!(BuilderPacking::unpack(BuilderPacking::pack(builder)), builder);
        assert_eq!(score_of(score_word(12, 34)), (12, 34));
    }

    #[test]
    fn test_packing_ranking() {
        let empty = Place { player: 0, stones: 0, at: 0 };
        let a = Place { player: 5, stones: 10, at: 100 };
        assert!(before(a, empty));
        assert!(!before(empty, a));
        assert!(before(Place { stones: 11, ..a }, a));
        assert!(before(Place { at: 99, ..a }, a));
        assert!(before(Place { player: 4, ..a }, a));
        assert!(!before(a, a));
    }
}
