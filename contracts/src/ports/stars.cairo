//! The `Stars` port (#1211, A7): the cobbles of a Story level's stars, paid by `Missions`
//! (`IMissionsStory::credit_story`, to the purse), implemented remotely by `Story` (`StarsRemote`)
//! at the `Missions` of its wiring. `Missions` checks that the host is an allowlisted reporter.

use starknet::ContractAddress;

pub trait StarsPort<TContractState> {
    /// Credits `player_id` the cobbles of the stars `paid + 1` to `stars` of `level_id` in
    /// `campaign_id`, on `missions`. Returns the cobbles credited.
    fn credit_story(
        ref self: TContractState,
        missions: ContractAddress,
        player_id: felt252,
        campaign_id: u8,
        level_id: u8,
        paid: u8,
        stars: u8,
    ) -> u32;
}
