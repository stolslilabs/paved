//! The XP of a player and its level curve (#641, `docs/architecture/xp-level.md`; moved from
//! `systems/setup.cairo`, #1181; v2, #1185). The curve is the owner's ruling of 2026-10-21; the cap
//! and the amounts are v2's (owner, 2026-10-24), as game-core's `rules/xp.ts`.

use core::num::traits::Sqrt;

/// The sources of an `XpGained`: a Story star won for the first time and a PvP attack. 1 (the
/// Challenge) and 4 (a defence) were v1's: v2 gives them no XP.
pub const XP_STORY: u8 = 2;
pub const XP_ATTACK: u8 = 3;
/// The XP of a Story star, paid once per star, level and account, as its cobbles.
pub const STAR_XP: u32 = 5;
/// The most XP one grant may give: a faulty caller cannot grant a level in one call.
pub const MAX_GRANT_XP: u32 = 100;
/// The level curve: going from level `n` to `n + 1` costs `LEVEL_STEP x n` XP, so level `L` starts
/// at `LEVEL_STEP x L (L - 1) / 2` XP (`level_floor`).
pub const LEVEL_STEP: u64 = 100;
/// The highest level. It is raised only by an upgrade, never lowered: the XP stored under a higher
/// cap stays, and its level with it (`add_xp`).
pub const LEVEL_CAP: u16 = 20;
/// The most XP a player holds: the cap's floor, `level_floor(LEVEL_CAP)` (19,000).
pub const XP_CAP: u32 = 19000;

/// The XP of an attack by its stars, 0 to 3: 0, 5, 10, 20. A defence gives none.
pub fn attack_xp(stars: u8) -> u32 {
    match stars {
        0 => 0,
        1 => 5,
        2 => 10,
        _ => 20,
    }
}

/// The level of `xp` XP: the highest `L` with `level_floor(L) <= xp`, 1 at 0 XP. `L (L - 1) <= q`,
/// `q = 2 xp / LEVEL_STEP`, is `2 L - 1 <= sqrt(4 q + 1)`: one integer square root, exact. The XP
/// never passes `XP_CAP` once credited, so the level never passes `LEVEL_CAP`; an XP stored under
/// a higher cap keeps its level.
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

/// `xp` added to `held`, stopped at `XP_CAP`: the new total and the XP kept. An XP already at or
/// over the cap (stored under a higher one) is left as it is: a level never goes down.
pub fn add_xp(held: u32, xp: u32) -> (u32, u32) {
    if held >= XP_CAP {
        return (held, 0);
    }
    let room = XP_CAP - held;
    let kept = if xp > room {
        room
    } else {
        xp
    };
    (held + kept, kept)
}
