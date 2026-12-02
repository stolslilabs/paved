//! The `Rewards` port (#1181, A3): the v1 village rewards (#642) a game's end grants, implemented
//! remotely in `Missions` (`RewardsRemote`) on the `Rewards` the owner sets; with none set, nothing
//! is granted. The skins' tier gate left with #1182 (A4): the plan removes the tiers with
//! `Rewards`.

pub trait RewardsPort<TContractState> {
    /// Grants `player_id` a village reward from `source`; at its daily cap `Rewards` does nothing.
    fn grant(ref self: TContractState, player_id: felt252, source: u8);
}
