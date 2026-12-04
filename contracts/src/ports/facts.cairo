//! The `Facts` port (#1191, B7; `docs/architecture/quests.md`, "The tutorial on chain"): what the
//! tutorial's claim reads from the contracts where a step's fact lives, so that the actions
//! themselves (a layout saved, a chest opened, a tile bought, a level reached) tell nobody. Read
//! once per fact in a player's life, at the first claim that needs it; `Missions` keeps it then.
//!
//! - `Village` holds a layout saved, `Account` a chest opened, a shop purchase and the level; each
//!   by a view (`IFacts::facts`). #1191, proposal 3: "the claim of such a step reads the fact where
//!   it lives (one view call at the claim, paid once in a player's life) rather than being told at
//!   each action"; a step's claim makes at most two calls, so it reads one of the two views, then
//!   pays through the purse.

/// The facts, a word: bits, and the level above them.
pub const FACT_LAYOUT_SAVED: u32 = 0x1;
pub const FACT_CHEST_OPENED: u32 = 0x2;
pub const FACT_SHOP_BOUGHT: u32 = 0x4;
/// The player's level, from bit 8.
pub const FACT_LEVEL_UNIT: u32 = 0x100;

/// What the tutorial needs from the contracts that hold its facts.
pub trait FactsPort<TContractState> {
    /// `Village`'s facts of `player_id`.
    fn village_facts(self: @TContractState, player_id: felt252) -> u32;
    /// `Account`'s facts of `player_id`.
    fn account_facts(self: @TContractState, player_id: felt252) -> u32;
}

/// The remote side of a holder of facts (`Village`, `Account`): a view.
#[starknet::interface]
pub trait IFacts<TContractState> {
    /// The facts this contract holds of `player_id` (`FACT_*`).
    fn facts(self: @TContractState, player_id: felt252) -> u32;
}
