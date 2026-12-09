//! The `Economy` port (#1181, A3): the sale of a pack through the game's `Economy`, implemented
//! remotely in `Account` (`EconomyRemote`, #1182): the price moves from the player to `Economy`,
//! whose `sell` runs the game's split.

use starknet::ContractAddress;

pub trait EconomyPort<TContractState> {
    /// The `Economy` the packs are sold through; zero until the owner wires it. Read once per sale
    /// (gas rule 8) and passed back to `sell`.
    fn economy(self: @TContractState) -> ContractAddress;
    /// Sells `price` (USDC base units) for `player` through `economy`: the price from the player
    /// straight to `Economy`, then its split with `referrer` (none when it is `Economy` or the
    /// host) and `min_out`. Returns the referrer that counted (zero when none did).
    fn sell(
        ref self: TContractState,
        economy: ContractAddress,
        player: ContractAddress,
        price: u256,
        referrer: ContractAddress,
        min_out: u256,
    ) -> ContractAddress;
}
