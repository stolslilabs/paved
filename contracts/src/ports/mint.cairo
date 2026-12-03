//! The `Mint` port (#1211, A7): a game is a token (economy.md section 9), minted by the host's
//! `Collection`, implemented remotely in `Challenge` (`MintRemote`). `Collection` accepts it from
//! its minter only, a plain mint with no receiver callback.

use starknet::ContractAddress;

pub trait MintPort<TContractState> {
    /// Mints token `token_id` of `collection` to `to`.
    fn mint(
        ref self: TContractState, collection: ContractAddress, to: ContractAddress, token_id: u256,
    );
}
