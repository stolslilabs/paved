//! The errors of the features split out of `Setup` (#1182, A4): the purse, the packs and the XP
//! (`Account`), the quests and achievements (`Missions`) and the skins (`Avatar`). Moved from
//! `Setup::errors` with their messages unchanged, so a client or a test that matches a message
//! matches it whichever contract reverts.

pub const MISALIGNED_QUEST: felt252 = 'Setup: quest not on UTC day';
pub const TASK_TOTAL_ZERO: felt252 = 'Setup: task total is zero';
pub const TASK_REPEATED: felt252 = 'Setup: task id repeated';
pub const ECONOMY_SET: felt252 = 'Setup: economy already set';
pub const ZERO_ECONOMY: felt252 = 'Setup: economy is zero';
pub const INVALID_ID: felt252 = 'Setup: invalid id';
pub const INVALID_COBBLES: felt252 = 'Setup: invalid cobbles';
pub const RETIRED: felt252 = 'Setup: retired';
pub const ONE_TASK: felt252 = 'Setup: not one task';
pub const TASK_NOT_COUNTED: felt252 = 'Setup: task not counted';
pub const INVALID_SCHEDULE: felt252 = 'Setup: invalid schedule';
pub const TOTAL_TOO_HIGH: felt252 = 'Setup: total too high';
pub const WINDOWED: felt252 = 'Setup: achievement windowed';
pub const NO_COBBLES: felt252 = 'Setup: no cobbles';
pub const NOT_LIVE: felt252 = 'Setup: not live';
pub const NOT_COMPLETED: felt252 = 'Setup: not completed';
pub const CLAIMED: felt252 = 'Setup: claimed';
pub const NO_LIVE_QUEST: felt252 = 'Setup: no live quest';
pub const CREDIT_CLAIMED: felt252 = 'Setup: credit claimed';
pub const NO_CREDIT: felt252 = 'Setup: no credit';
pub const CONDITIONED: felt252 = 'Setup: quest has conditions';
pub const INVALID_PACK: felt252 = 'Setup: invalid pack';
pub const NOT_ON_SALE: felt252 = 'Setup: pack not on sale';
pub const NO_ECONOMY: felt252 = 'Setup: economy not set';
pub const PAY_FAILED: felt252 = 'Setup: payment failed';
pub const INVALID_SKIN: felt252 = 'Setup: invalid skin';
pub const SKIN_NOT_FOR_SALE: felt252 = 'Setup: skin not for sale';
pub const SKIN_OWNED: felt252 = 'Setup: skin owned';
pub const NOT_ENOUGH_COBBLES: felt252 = 'Setup: not enough cobbles';
pub const INVALID_STARS: felt252 = 'Setup: invalid stars';
pub const INVALID_MODE: felt252 = 'Herald: invalid mode';
pub const SKIN_NOT_OWNED: felt252 = 'Setup: skin not owned';
pub const INVALID_XP_SOURCE: felt252 = 'Setup: invalid xp source';
pub const INVALID_XP: felt252 = 'Setup: invalid xp';
pub const NOT_SPENDER: felt252 = 'Setup: not spender';
pub const INVALID_KIND: felt252 = 'Setup: invalid kind';
/// `Account`'s credit (`IPurse::credit`, `ISpoils::grant`): the message quiver's reporter
/// check gave when `Setup` held the ledger, kept.
pub const NOT_REPORTER: felt252 = 'Quest: not reporter';
/// `Missions`' wiring: the `Account` it credits, set once.
pub const PURSE_SET: felt252 = 'Missions: purse already set';
pub const ZERO_PURSE: felt252 = 'Missions: purse is zero';
pub const NO_PURSE: felt252 = 'Missions: purse not set';
/// `Missions`' milestones (#1191).
pub const NO_MILESTONE: felt252 = 'Missions: no milestone';
pub const MILESTONE_CLAIMED: felt252 = 'Missions: milestone claimed';
pub const NOT_REACHED: felt252 = 'Missions: not reached';
/// `Missions`' wiring: the `Village` the tutorial reads, set once.
pub const VILLAGE_SET: felt252 = 'Missions: village already set';
pub const ZERO_VILLAGE: felt252 = 'Missions: village is zero';
pub const NO_VILLAGE: felt252 = 'Missions: village not set';
/// `Account`'s wiring: the `Missions` that holds the XP, set once.
/// `Account`'s credit at a level (`IPurseClaim::credit_at_level`, #1197): the player's level is
/// under the one asked.
pub const LEVEL_TOO_LOW: felt252 = 'Purse: level too low';
