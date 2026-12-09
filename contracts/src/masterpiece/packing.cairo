//! The Masterpiece's board (#1198, C6): one felt per `(player, period)`, read once and written once
//! by an open and by a move (`docs/architecture/contracts-v2.md`, gas rule 1), and a wonder's entry
//! (summer weeks only).

use paved::helpers::packing::{TWO_POW_32, halves, word};

/// A board: its engine game (`game_id`, 0: none), the days opened (`last`: the last day opened
/// plus 1), the week's cards gone from the days (`gone`, bit `12 d + c` for card `c` of day `d`:
/// played or in hand), the card in hand (`hand`, `1 + 12 d + c`, 0: none), the order's seed (the
/// last open's word, its low 32 bits), the tiles played and discarded, its masterpiece (`points`,
/// `size`; a size of 0: none), its place in the histogram (`bucket`, the bucket plus 1, 0: not
/// counted), whether its tier was claimed, and the engine's score and count of forests scored
/// after the last move (`engine`, at most `ENGINE_MAX`; `forests`, the engine's 6 bits): a move
/// that changes neither closed nothing that scored.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Board {
    pub game_id: u32,
    pub last: u8,
    pub gone: u128,
    pub hand: u8,
    pub seed: u32,
    pub moves: u8,
    pub discards: u8,
    pub points: u32,
    pub size: u16,
    pub bucket: u8,
    pub claimed: bool,
    pub engine: u32,
    pub forests: u8,
}

/// The highest engine score a board keeps (24 bits): a board at it reads every move's closings.
pub const ENGINE_MAX: u32 = 0xffffff;

const TWO_POW_64: u128 = 0x10000000000000000;
const TWO_POW_91: u128 = 0x80000000000000000000000;
const TWO_POW_115: u128 = 0x80000000000000000000000000000;
const TWO_POW_84: u128 = 0x1000000000000000000000;
const TWO_POW_95: u128 = 0x800000000000000000000000;
const TWO_POW_102: u128 = 0x40000000000000000000000000;
const TWO_POW_109: u128 = 0x2000000000000000000000000000;
const TWO_POW_116: u128 = 0x100000000000000000000000000000;
const TWO_POW_117: u128 = 0x200000000000000000000000000000;
const MASK_4: u128 = 0xf;
const MASK_6: u128 = 0x3f;
const MASK_24: u128 = 0xffffff;
const MASK_7: u128 = 0x7f;
const MASK_10: u128 = 0x3ff;
const MASK_27: u128 = 0x7ffffff;
const MASK_32: u128 = 0xffffffff;
const MASK_84: u128 = 0xfffffffffffffffffffff;

/// Layout, low half: `gone` [0, 84) · `hand` [84, 91) · `last` [91, 95) · `moves` [95, 102) ·
/// `discards` [102, 109) · `bucket` [109, 116) · `claimed` [116, 117) · `size` [117, 127); high
/// half: `game_id` [0, 32) · `seed` [32, 64) · `points` [64, 91) · `engine` [91, 115) ·
/// `forests`
/// [115, 121).
pub impl BoardPacking of starknet::storage_access::StorePacking<Board, felt252> {
    fn pack(value: Board) -> felt252 {
        let claimed: u128 = if value.claimed {
            1
        } else {
            0
        };
        word(
            value.gone
                + value.hand.into() * TWO_POW_84
                + value.last.into() * TWO_POW_91
                + value.moves.into() * TWO_POW_95
                + value.discards.into() * TWO_POW_102
                + value.bucket.into() * TWO_POW_109
                + claimed * TWO_POW_116
                + value.size.into() * TWO_POW_117,
            value.game_id.into()
                + value.seed.into() * TWO_POW_32
                + value.points.into() * TWO_POW_64
                + value.engine.into() * TWO_POW_91
                + value.forests.into() * TWO_POW_115,
        )
    }

    fn unpack(value: felt252) -> Board {
        let (low, high) = halves(value);
        Board {
            game_id: (high & MASK_32).try_into().unwrap(),
            last: ((low / TWO_POW_91) & MASK_4).try_into().unwrap(),
            gone: low & MASK_84,
            hand: ((low / TWO_POW_84) & MASK_7).try_into().unwrap(),
            seed: ((high / TWO_POW_32) & MASK_32).try_into().unwrap(),
            moves: ((low / TWO_POW_95) & MASK_7).try_into().unwrap(),
            discards: ((low / TWO_POW_102) & MASK_7).try_into().unwrap(),
            points: ((high / TWO_POW_64) & MASK_27).try_into().unwrap(),
            size: ((low / TWO_POW_117) & MASK_10).try_into().unwrap(),
            bucket: ((low / TWO_POW_109) & MASK_7).try_into().unwrap(),
            claimed: (low / TWO_POW_116) & 1 != 0,
            engine: ((high / TWO_POW_91) & MASK_24).try_into().unwrap(),
            forests: ((high / TWO_POW_115) & MASK_6).try_into().unwrap(),
        }
    }
}

/// A wonder laid on a summer board: its cell and whether it is complete (the 8 cells around it
/// taken: the engine scored it).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Wonder {
    pub x: u32,
    pub y: u32,
    pub complete: bool,
}

/// Layout: `x` [0, 32) · `y` [32, 64) · `complete` [64, 65).
pub impl WonderPacking of starknet::storage_access::StorePacking<Wonder, u128> {
    fn pack(value: Wonder) -> u128 {
        let complete: u128 = if value.complete {
            1
        } else {
            0
        };
        value.x.into() + value.y.into() * TWO_POW_32 + complete * TWO_POW_64
    }

    fn unpack(value: u128) -> Wonder {
        Wonder {
            x: (value & MASK_32).try_into().unwrap(),
            y: ((value / TWO_POW_32) & MASK_32).try_into().unwrap(),
            complete: (value / TWO_POW_64) & 1 != 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Board, BoardPacking, Wonder, WonderPacking};

    #[test]
    fn test_board_round_trip() {
        let board = Board {
            game_id: 0xffffffff,
            last: 7,
            gone: 0xfffffffffffffffffffff,
            hand: 84,
            seed: 0xffffffff,
            moves: 84,
            discards: 84,
            points: 0x7ffffff,
            size: 1023,
            bucket: 96,
            claimed: true,
            engine: 0xffffff,
            forests: 63,
        };
        assert_eq!(BoardPacking::unpack(BoardPacking::pack(board)), board);
        let zero: Board = Default::default();
        assert_eq!(BoardPacking::pack(zero), 0);
        let some = Board {
            game_id: 3,
            last: 2,
            gone: 5,
            hand: 13,
            seed: 9,
            moves: 4,
            discards: 1,
            points: 1_234,
            size: 11,
            bucket: 9,
            claimed: false,
            engine: 419,
            forests: 2,
        };
        assert_eq!(BoardPacking::unpack(BoardPacking::pack(some)), some);
    }

    #[test]
    fn test_wonder_round_trip() {
        let wonder = Wonder { x: 0x7fffffff, y: 0x80000003, complete: true };
        assert_eq!(WonderPacking::unpack(WonderPacking::pack(wonder)), wonder);
        let open = Wonder { x: 1, y: 2, complete: false };
        assert_eq!(WonderPacking::unpack(WonderPacking::pack(open)), open);
    }
}
