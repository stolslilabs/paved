//! The `Facts` port (#1191, B7; `docs/architecture/quests.md`, "The tutorial on chain"): what the
//! tutorial's claim reads from the contracts where a step's fact lives, so that the actions
//! themselves (a layout saved, a chest opened, a tile bought, a level reached) tell nobody. Read
//! once per fact in a player's life, at the first claim that needs it; `Missions` keeps it then.
//!
//! - `Village` holds a layout saved (`IFacts::facts`, a view).
//! - `Account` holds a chest opened, a shop purchase and the level. As it is also the purse a claim
//!   credits, its facts come back with that credit (`IFactsCredit::credit_facts`): one call to
//!   `Account` per claim (gas rule 7), so a step's claim makes at most two.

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
    /// Credits `player_id` `cobbles` at the purse (`Account`) and returns its balance after it and
    /// `Account`'s facts of the player.
    fn credit_facts(ref self: TContractState, player_id: felt252, cobbles: u32) -> (u64, u32);
}

/// The remote side of a holder of facts (`Village`, `Account`): a view.
#[starknet::interface]
pub trait IFacts<TContractState> {
    /// The facts this contract holds of `player_id` (`FACT_*`).
    fn facts(self: @TContractState, player_id: felt252) -> u32;
}

/// `Account`'s remote side: a credit that returns the facts with the balance.
#[starknet::interface]
pub trait IFactsCredit<TContractState> {
    /// Credits `player_id` `cobbles`, as `IPurse::credit` (an allowed reporter only), and returns
    /// the balance after it (low 64 bits) and the facts (`FACT_*`, from bit 64).
    fn credit_facts(ref self: TContractState, player_id: felt252, cobbles: u32) -> felt252;
}

const TWO_POW_64: u128 = 0x10000000000000000;

/// `credit_facts`'s answer: the balance in the low 64 bits, the facts above.
pub fn pack_credit(balance: u64, facts: u32) -> felt252 {
    let value: u128 = balance.into() + facts.into() * TWO_POW_64;
    value.into()
}

/// The balance and the facts of `credit_facts`'s answer.
pub fn unpack_credit(value: felt252) -> (u64, u32) {
    let value: u128 = value.try_into().expect('Facts: invalid answer');
    let balance: u64 = (value % TWO_POW_64).try_into().unwrap();
    let facts: u32 = (value / TWO_POW_64).try_into().expect('Facts: invalid answer');
    (balance, facts)
}
