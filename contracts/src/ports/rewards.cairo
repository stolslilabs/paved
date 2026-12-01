//! The `Rewards` port (#1181, A3): the v1 village rewards (#642), implemented remotely in `Setup`
//! (`RewardsRemote`) on the `Rewards` the owner sets; with none set, nothing is granted and every
//! tier is 0.

pub trait RewardsPort<TContractState> {
    /// Grants `player_id` a village reward from `source`; at its daily cap `Rewards` does nothing.
    fn grant(ref self: TContractState, player_id: felt252, source: u8);
    /// The tier of `player_id` for `plan`.
    fn tier(self: @TContractState, player_id: felt252, plan: u8) -> u8;
}
