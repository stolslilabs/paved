//! The XP of a player and its level curve (#641, `docs/architecture/xp-level.md`; moved from
//! `systems/setup.cairo`, #1181). The amounts and the curve are the owner's ruling of 2026-10-21,
//! with no backfill.

use core::num::traits::Sqrt;
use quiver_achievement::types::batch::TaskProgress as AchievementProgress;

/// The sources of an `XpGained`: a Challenge game over (`report`), a Story star won for the first
/// time (`credit_story`), a PvP attack and a PvP defence (`ISetupLevel::credit_xp`, #643).
pub const XP_CHALLENGE: u8 = 1;
pub const XP_STORY: u8 = 2;
pub const XP_ATTACK: u8 = 3;
pub const XP_DEFENCE: u8 = 4;
/// The XP of a Challenge game over, paid or free, whatever its stake or score.
pub const GAME_XP: u32 = 20;
/// The XP of a Story star, paid once per star, level and account, as its cobbles.
pub const STAR_XP: u32 = 10;
/// The most XP one `credit_xp` may give.
pub const MAX_CREDIT_XP: u32 = 100;
/// The XP saturates at 2^27 - 1: its 27 bits of the account slot.
pub const MAX_XP: u32 = 0x7ffffff;
/// The level curve: going from level `n` to `n + 1` costs `LEVEL_STEP x n` XP, so level `L` starts
/// at `LEVEL_STEP x L (L - 1) / 2` XP (`level_floor`).
pub const LEVEL_STEP: u64 = 100;

/// The level of `xp` XP: the highest `L` with `level_floor(L) <= xp`, 1 at 0 XP. `L (L - 1) <= q`,
/// `q = 2 xp / LEVEL_STEP`, is `2 L - 1 <= sqrt(4 q + 1)`: one integer square root, exact.
pub fn level_of(xp: u32) -> u16 {
    let q: u64 = 2 * xp.into() / LEVEL_STEP;
    let root: u64 = (4 * q + 1).sqrt().into();
    ((root + 1) / 2).try_into().unwrap()
}

/// The XP at which `level` starts (1 or more): `LEVEL_STEP x level (level - 1) / 2`.
pub fn level_floor(level: u16) -> u64 {
    let level: u64 = level.into();
    LEVEL_STEP * level * (level - 1) / 2
}

/// The XP of a report: `GAME_XP` per game its achievement entries of task 1 count (every game
/// over carries one), at most `MAX_XP`.
pub fn report_xp(entries: Span<AchievementProgress>) -> u32 {
    let mut games: u64 = 0;
    for entry in entries {
        if *entry.task_id == 1 {
            games += (*entry.count).into();
        }
    }
    let xp = games * GAME_XP.into();
    if xp > MAX_XP.into() {
        MAX_XP
    } else {
        xp.try_into().unwrap()
    }
}
