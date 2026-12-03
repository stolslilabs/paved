//! The errors of a village's layouts (#1189, B5), each named after game-core's refusal
//! (`rules/free-village.ts`, `layoutRefusal`; `rules/layout-slots.ts`) where it has one. A layout
//! whose tiles do not fit (game-core's `cannot-place`) is refused by the engine
//! (`'Tile: cannot place'`).

pub const ZERO_ADDRESS: felt252 = 'Village: address is zero';
pub const NOT_FOUNDED: felt252 = 'Village: not founded';
pub const NOT_A_SLOT: felt252 = 'Village: not a slot';
pub const SLOT_LOCKED: felt252 = 'Village: slot locked';
pub const SLOT_EMPTY: felt252 = 'Village: slot empty';
pub const BAD_PACKING: felt252 = 'Village: bad packing';
pub const TOO_MANY_TILES: felt252 = 'Village: too many tiles';
pub const INVALID_PLAN: felt252 = 'Village: invalid plan';
pub const INVALID_ORIENTATION: felt252 = 'Village: invalid orientation';
pub const TOWN_HALL_CELL: felt252 = 'Village: town hall cell';
pub const DUPLICATE_CELL: felt252 = 'Village: duplicate cell';
pub const NOT_HELD: felt252 = 'Village: not held';
pub const NOT_CONNECTED: felt252 = 'Village: not connected';
pub const OUT_OF_ORDER: felt252 = 'Village: out of order';
