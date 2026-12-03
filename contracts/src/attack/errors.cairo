//! The errors of an attack (#1190, B6). A move the engine refuses reverts with the engine's
//! (`'Tile: already exists'`, `'Tile: no neighbors'`, `'Tile: cannot place'`, `'Engine: invalid
//! orientation'`, `'Engine: invalid position'`).

pub const ZERO_ADDRESS: felt252 = 'Arena: address is zero';
pub const ATTACK_OPEN: felt252 = 'Arena: attack open';
pub const NO_ATTACK: felt252 = 'Arena: no attack';
pub const INVALID_NPC: felt252 = 'Arena: invalid npc';
pub const DECK_TOO_LARGE: felt252 = 'Attack: deck too large';
