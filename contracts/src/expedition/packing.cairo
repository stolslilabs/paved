//! The Expedition's board (#1197, C5): one felt per `(kind, period, player)`, read once and
//! written once by an open and by a move (`docs/architecture/contracts-v2.md`, gas rule 1).

use paved::helpers::packing::{TWO_POW_32, halves, word};
use paved::ration::rules::Hand;

/// A board: its engine game (`game_id`, 0: none), its hand (`ration::rules::Hand`), the engine's
/// score after the last move (`board`) and the week's total (`total`: the board's points, the
/// bonuses, less what the discards took), the sites reached (`reached`, bit `s` for site `s`), the
/// objectives done (`done`), the cells laid round the surround objectives (`surround`, 8 bits
/// each), the forests the engine scored (`forests`, read on a map whose objective closes a forest)
/// and whether its tier was claimed.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Board {
    pub game_id: u32,
    pub hand: Hand,
    pub board: u32,
    pub total: u32,
    pub reached: u8,
    pub done: u8,
    pub surround: u16,
    pub forests: u8,
    pub claimed: bool,
}

const TWO_POW_36: u128 = 0x1000000000;
const TWO_POW_42: u128 = 0x40000000000;
const TWO_POW_47: u128 = 0x800000000000;
const TWO_POW_51: u128 = 0x8000000000000;
const TWO_POW_67: u128 = 0x80000000000000000;
const TWO_POW_73: u128 = 0x2000000000000000000;
const TWO_POW_74: u128 = 0x4000000000000000000;
const TWO_POW_78: u128 = 0x40000000000000000000;
const MASK_4: u128 = 0xf;
const MASK_5: u128 = 0x1f;
const MASK_6: u128 = 0x3f;
const MASK_16: u128 = 0xffff;
const MASK_32: u128 = 0xffffffff;
const MASK_42: u128 = 0x3ffffffffff;

/// Layout, low half: `game_id` [0, 32) · `hand.last` [32, 36) · `hand.hand` [36, 78) · `board`
/// [78, 110); high half: `hand.gone` [0, 42) · `reached` [42, 47) · `done` [47, 51) ·
/// `surround` [51, 67) · `forests` [67, 73) · `claimed` [73, 74) · `total` [74, 106).
pub impl BoardPacking of starknet::storage_access::StorePacking<Board, felt252> {
    fn pack(value: Board) -> felt252 {
        let claimed: u128 = if value.claimed {
            1
        } else {
            0
        };
        word(
            value.game_id.into()
                + value.hand.last.into() * TWO_POW_32
                + value.hand.hand.into() * TWO_POW_36
                + value.board.into() * TWO_POW_78,
            value.hand.gone.into()
                + value.reached.into() * TWO_POW_42
                + value.done.into() * TWO_POW_47
                + value.surround.into() * TWO_POW_51
                + value.forests.into() * TWO_POW_67
                + claimed * TWO_POW_73
                + value.total.into() * TWO_POW_74,
        )
    }

    fn unpack(value: felt252) -> Board {
        let (low, high) = halves(value);
        Board {
            game_id: (low & MASK_32).try_into().unwrap(),
            hand: Hand {
                last: ((low / TWO_POW_32) & MASK_4).try_into().unwrap(),
                hand: ((low / TWO_POW_36) & MASK_42).try_into().unwrap(),
                gone: (high & MASK_42).try_into().unwrap(),
            },
            board: ((low / TWO_POW_78) & MASK_32).try_into().unwrap(),
            total: ((high / TWO_POW_74) & MASK_32).try_into().unwrap(),
            reached: ((high / TWO_POW_42) & MASK_5).try_into().unwrap(),
            done: ((high / TWO_POW_47) & MASK_4).try_into().unwrap(),
            surround: ((high / TWO_POW_51) & MASK_16).try_into().unwrap(),
            forests: ((high / TWO_POW_67) & MASK_6).try_into().unwrap(),
            claimed: (high / TWO_POW_73) & 1 != 0,
        }
    }
}
