//! The errors of the inventory, the Town Hall and the layout slots (#1186, B2), each named after
//! game-core's refusal (`townHallRefusal`, `buySlotRefusal`). A short balance is the purse's own
//! `'Setup: not enough cobbles'` (`paved::purse::errors`), as every spend.

pub const NOT_FOUNDED: felt252 = 'Estate: not founded';
pub const FOUNDED: felt252 = 'Estate: founded';
pub const INVALID_PLAN: felt252 = 'Estate: invalid plan';
pub const MAX_LEVEL: felt252 = 'Estate: max level';
pub const LEVEL_TOO_LOW: felt252 = 'Estate: level too low';
pub const PRICE_CHANGED: felt252 = 'Estate: price changed';
pub const NOT_A_SLOT: felt252 = 'Estate: not a slot';
pub const SLOT_OPEN: felt252 = 'Estate: slot open';
