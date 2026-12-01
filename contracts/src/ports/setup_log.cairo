//! The `SetupLog` port (#1181, A3): the events of `Setup`'s components.
//!
//! `Setup`'s events keep their names, fields and paths (`paved::systems::setup::Setup::Event`), so
//! the indexer and the client read them unchanged. A component emits one of them through this port,
//! implemented locally in `Setup` (`SetupLogLocal`); its own `Event` enum stays empty. #1182 (A4)
//! moves each event into its component and removes this port.

use paved::systems::setup::Setup::Event;

pub trait SetupLogPort<TContractState> {
    /// Emits `event` from the contract.
    fn log(ref self: TContractState, event: Event);
}
