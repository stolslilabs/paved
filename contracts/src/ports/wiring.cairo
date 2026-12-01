//! The `Wiring` port (#1181, A3): the addresses of the other contracts `Setup`'s components call,
//! set by the owner in `Setup` (`set_economy`, `set_rewards`) and read once per transaction (gas
//! rule 8), implemented locally in `Setup` (`WiringLocal`).

use starknet::ContractAddress;

pub trait WiringPort<TContractState> {
    /// The `Economy` the packs are sold through; zero until set.
    fn economy(self: @TContractState) -> ContractAddress;
    /// The `Rewards` a game's end grants on and a skin's tier is read from; zero: none.
    fn rewards(self: @TContractState) -> ContractAddress;
}
