//! The `Ledger` port (#1181, A3): the account slot of the Cobbles ledger, read and written whole.
//!
//! One slot holds a player's cobbles and XP (`paved::systems::account::Purse`, #1182), so a
//! purchase or a credit reads it once and writes it once (gas rule 1). `PurseComponent` owns it;
//! `LevelComponent` and `PackComponent` reach it through this port, implemented locally in
//! `Account` (`LedgerLocal`). A feature of another contract reaches the ledger through the `Purse`
//! port instead (`paved::ports::purse`).

use paved::systems::account::Purse;

pub trait LedgerPort<TContractState> {
    /// The account of `player_id`.
    fn account(self: @TContractState, player_id: felt252) -> Purse;
    /// Writes the account of `player_id`.
    fn set_account(ref self: TContractState, player_id: felt252, account: Purse);
    /// Spends `cobbles` (not 0) of `account`, read through `account`, for `reason`, in memory: the
    /// caller writes the slot once with the rest of its change (#1186). Reverts if the balance is
    /// short; emits `CobblesSpent`, its spender the ledger's contract.
    fn debit(
        ref self: TContractState,
        player_id: felt252,
        ref account: Purse,
        cobbles: u32,
        reason: felt252,
    );
}
