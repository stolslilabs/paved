//! The `Organiser` port (#1193, C1; `docs/architecture/contracts-v2.md`, sections 3 and 17): what
//! `SeededComponent` needs from the feature that runs a context (`paved::trial::context`), at a
//! game's start and at its end, and nothing on a move.
//!
//! `Trial` implements it by the context's kind: locally for the Puzzle (`PuzzleComponent`, no
//! call), remotely for the others (one call to `IOrganiser` at the kind's address of its wiring:
//! the Tournament's, #1194 (C2), and the Joust's in `Guild`, #1196 (C4)).

use starknet::ContractAddress;

/// The bit of the port in a callee's allow-list (`contracts-v2.md`, section 4).
pub const PORT_ORGANISER: u8 = 32;

pub trait OrganiserPort<TContractState> {
    /// Admits `player` to the game `game_id` of `context`, now, and counts the try; reverts with
    /// the organiser's reason otherwise. Returns the first second the game takes no move (its
    /// context's end).
    fn enter(ref self: TContractState, player: ContractAddress, context: u64, game_id: u32) -> u64;
    /// The game `game_id` of `player` ended before its context's end with `score`, at `time`.
    fn record(
        ref self: TContractState,
        player: ContractAddress,
        context: u64,
        game_id: u32,
        score: u32,
        time: u64,
    );
}

/// The remote side: the entry points an organiser of another contract exposes to `Trial`, which it
/// must allow (`PORT_ORGANISER`). `entry` and `result` are packed (`pack_entry`, `pack_result`).
#[starknet::interface]
pub trait IOrganiser<TContractState> {
    /// `OrganiserPort::enter`: `entry` is the context and the game id; returns the context's end.
    fn enter(ref self: TContractState, player: ContractAddress, entry: felt252) -> u64;
    /// `OrganiserPort::record`: `result` is the context, the game id, the score and the time.
    fn record(ref self: TContractState, player: ContractAddress, result: felt252);
}

const TWO_POW_48: u128 = 0x1000000000000;
const TWO_POW_80: u128 = 0x100000000000000000000;
const TWO_POW_112: felt252 = 0x10000000000000000000000000000;

/// Layout: the context [0, 48) · the game id [48, 80).
pub fn pack_entry(context: u64, game_id: u32) -> felt252 {
    (context.into() + game_id.into() * TWO_POW_48).into()
}

/// The context and the game id of an entry.
pub fn unpack_entry(entry: felt252) -> (u64, u32) {
    let value: u128 = entry.try_into().unwrap();
    ((value % TWO_POW_48).try_into().unwrap(), (value / TWO_POW_48).try_into().unwrap())
}

/// Layout: the context [0, 48) · the game id [48, 80) · the score [80, 112) · the time [112,
/// 176).
pub fn pack_result(context: u64, game_id: u32, score: u32, time: u64) -> felt252 {
    let low: u128 = context.into() + game_id.into() * TWO_POW_48 + score.into() * TWO_POW_80;
    low.into() + time.into() * TWO_POW_112
}

/// The context, the game id, the score and the time of a result.
pub fn unpack_result(result: felt252) -> (u64, u32, u32, u64) {
    let value: u256 = result.into();
    let low = value.low % 0x10000000000000000000000000000;
    let time: u64 = (value / 0x10000000000000000000000000000).try_into().unwrap();
    (
        (low % TWO_POW_48).try_into().unwrap(),
        ((low / TWO_POW_48) % 0x100000000).try_into().unwrap(),
        (low / TWO_POW_80).try_into().unwrap(),
        time,
    )
}

#[cfg(test)]
mod tests {
    use super::{pack_entry, pack_result, unpack_entry, unpack_result};

    #[test]
    fn test_entry_and_result_round_trip() {
        let context: u64 = 0xffffffffffff;
        assert_eq!(unpack_entry(pack_entry(context, 0xffffffff)), (context, 0xffffffff));
        let result = pack_result(context, 0xffffffff, 0xffffffff, 0xffffffffffffffff);
        assert_eq!(unpack_result(result), (context, 0xffffffff, 0xffffffff, 0xffffffffffffffff));
        assert_eq!(unpack_result(pack_result(3, 2, 900, 7)), (3, 2, 900, 7));
    }
}
