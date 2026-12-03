//! The `Purchase` port (#1211, A7): a paid game sold and recorded by the game's `Economy`,
//! implemented remotely in `Challenge` (`PurchaseRemote`): the price moves from the player straight
//! to `Economy` in the host's entry token, then `Economy.purchase` splits it; a game over's score
//! is recorded there. `Economy` accepts both from its game only (`set_game`).

use starknet::ContractAddress;

pub trait PurchasePort<TContractState> {
    /// `price` from `player` to `economy`, then its split for `game_id` (`day`, `stake`, the
    /// `referrer` that counts or zero, `min_out`).
    fn purchase(
        ref self: TContractState,
        economy: ContractAddress,
        game_id: u32,
        player: ContractAddress,
        day: u64,
        stake: u8,
        price: u256,
        referrer: ContractAddress,
        min_out: u256,
    );
    /// Records `game_id`'s `score` on `economy`, once.
    fn record(ref self: TContractState, economy: ContractAddress, game_id: u32, score: u32);
}
