//! The assembly of the Contracts v2 set (#1200, D1): a fresh deployment of every contract, wired
//! from `contracts/deployments/set/wiring.json` (`deploy`), and the player's loop played on it with
//! the calls of each transaction counted against the plan's budget (`player_loop`).

pub mod deploy;
pub mod player_loop;
pub mod wiring;
