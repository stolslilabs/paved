//! The errors of the daily tile shop (#1188, B4), each named after the client's refusal
//! (`buyTile`: `shop-closed`, `not-a-slot`, `price-changed`, `bought`). A short balance is the
//! purse's own `'Setup: not enough cobbles'` (`paved::purse::errors`), as every spend.

pub const CLOSED: felt252 = 'Shop: closed';
pub const NOT_A_SLOT: felt252 = 'Shop: not a slot';
pub const PRICE_CHANGED: felt252 = 'Shop: price changed';
pub const BOUGHT: felt252 = 'Shop: bought';
