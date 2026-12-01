//! The `Ledger` port (#1181, A3): the account slot of the Cobbles ledger, read and written whole.
//!
//! One slot holds a player's cobbles, credits, lifetime counts, claimed achievements and XP
//! (`paved::systems::setup::Account`), so a report or a claim reads it once and writes it once
//! (gas rule 1). `PurseComponent` owns it; `MissionsComponent`, `LevelComponent`,
//! `PackComponent` and `SkinComponent` reach it through this port, implemented locally in `Setup`
//! (`LedgerLocal`). #1182 (A4) splits the slot between `Account` and `Missions` and replaces this
//! port with the `Purse` port of `docs/architecture/contracts-v2.md` (section 3).

use paved::systems::setup::Account;

pub trait LedgerPort<TContractState> {
    /// The account of `player_id`.
    fn account(self: @TContractState, player_id: felt252) -> Account;
    /// Writes the account of `player_id`.
    fn set_account(ref self: TContractState, player_id: felt252, account: Account);
}
