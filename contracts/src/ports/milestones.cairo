//! The `Milestones` port (#1191, B7): what a period's quests done tell `MilestoneComponent`. The
//! report that completes a quest counts it (`MissionsComponent`), one call of this port per period
//! that gained one; local in `Missions`, where both components live.

pub trait MilestonesPort<TContractState> {
    /// Adds `count` quests done to `player_id`'s day (`kind` 1) or week (2) `period`.
    fn add_done(ref self: TContractState, player_id: felt252, kind: u8, period: u64, count: u8);
}
