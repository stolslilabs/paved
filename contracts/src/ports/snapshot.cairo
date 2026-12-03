//! The `Snapshot` port (#1190, B6): the village an attack is played against, read once at its
//! start, implemented remotely by `Arena` (`SnapshotRemote`): a player's active layout at the
//! `Village` of its wiring, an NPC's Story level at its `Story`.

use paved::systems::story::StoryLevel;
use paved::systems::village::Layout;
use starknet::ContractAddress;

pub trait SnapshotPort<TContractState> {
    /// `player_id`'s active layout on `village` (#1189): its tiles, score and slots in one view.
    fn layout(self: @TContractState, village: ContractAddress, player_id: felt252) -> Layout;
    /// Level `level` of `campaign` on `story`.
    fn level(self: @TContractState, story: ContractAddress, campaign: u8, level: u8) -> StoryLevel;
}
