//! The tutorial's eight steps (#1191, B7; game-core's `rules/tutorial.ts`, #977). Pure: no
//! storage. Steps are claimed in no fixed order, but step `n` only once steps 1 to `n` are
//! completed (a step opens when the one before is completed, not claimed), and an action done
//! before its step opened counts. A player's tutorial is one slot of `Missions`: the steps claimed
//! and the steps known completed (`Tutorial`), one bit per step (bit `n - 1` for step `n`).
//!
//! Where each step's fact lives: step 2 (a Challenge game finished) in the record's lifetime
//! games, steps 3, 4 (an attack settled, won) and 7 (a milestone of the day claimed) set in the
//! slot by the report or the claim that does it; step 1 (a layout saved) in `Village`, steps 5, 6
//! and 8 (a chest opened, a shop purchase, level 3) in `Account`, read at the claim through the
//! `Facts` port (`paved::ports::facts`) and kept in the slot once seen.

use paved::level::curve::level_of;
use paved::ports::facts::{FACT_CHEST_OPENED, FACT_LAYOUT_SAVED, FACT_LEVEL_UNIT, FACT_SHOP_BOUGHT};

pub const STEPS: u8 = 8;
pub const STEP_LAYOUT: u8 = 0x1;
pub const STEP_CHALLENGE: u8 = 0x2;
pub const STEP_ATTACK: u8 = 0x4;
pub const STEP_WIN: u8 = 0x8;
pub const STEP_CHEST: u8 = 0x10;
pub const STEP_SHOP: u8 = 0x20;
pub const STEP_MILESTONE: u8 = 0x40;
pub const STEP_LEVEL: u8 = 0x80;
/// The steps whose fact is `Village`'s, and `Account`'s.
pub const VILLAGE_STEPS: u8 = STEP_LAYOUT;
pub const ACCOUNT_STEPS: u8 = STEP_CHEST | STEP_SHOP | STEP_LEVEL;
/// The level step 8 asks.
pub const TUTORIAL_LEVEL: u16 = 3;

pub mod errors {
    pub const NO_STEP: felt252 = 'Tutorial: no step';
    pub const CLAIMED: felt252 = 'Tutorial: step claimed';
    pub const LOCKED: felt252 = 'Tutorial: step locked';
    pub const NOT_DONE: felt252 = 'Tutorial: step not done';
}

/// A player's tutorial (one slot, key `player_id`): `claimed` [0, 8) · `reached` [8, 16), a bit
/// per step each.
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct Tutorial {
    pub claimed: u8,
    pub reached: u8,
}

pub impl TutorialPacking of starknet::storage_access::StorePacking<Tutorial, u16> {
    fn pack(value: Tutorial) -> u16 {
        value.claimed.into() + value.reached.into() * 0x100
    }

    fn unpack(value: u16) -> Tutorial {
        Tutorial {
            claimed: (value & 0xff).try_into().unwrap(),
            reached: (value / 0x100).try_into().unwrap(),
        }
    }
}

/// The Cobbles of step `step` (1 to 8): 10, 10, 15, 15, 20, 20, 30, 50 (170 in all). `None`: no
/// such step.
pub fn step_cobbles(step: u8) -> Option<u32> {
    match step {
        0 => Option::None,
        1 => Option::Some(10),
        2 => Option::Some(10),
        3 => Option::Some(15),
        4 => Option::Some(15),
        5 => Option::Some(20),
        6 => Option::Some(20),
        7 => Option::Some(30),
        8 => Option::Some(50),
        _ => Option::None,
    }
}

/// The bit of step `step` (1 to 8).
pub fn step_bit(step: u8) -> u8 {
    let mut bit: u8 = 1;
    let mut i: u8 = 1;
    while i < step {
        bit *= 2;
        i += 1;
    }
    bit
}

/// The steps a claim of `step` (1 to 8) needs completed: 1 to `step`.
pub fn needed(step: u8) -> u8 {
    if step >= STEPS {
        0xff
    } else {
        step_bit(step + 1) - 1
    }
}

/// The steps completed in order: the count of steps before the first not reached.
pub fn completed(reached: u8) -> u8 {
    let mut count: u8 = 0;
    let mut bits = reached;
    while count < STEPS && bits & 1 == 1 {
        bits /= 2;
        count += 1;
    }
    count
}

/// Why `step` cannot be claimed with these bits, in game-core's order (`tutorialStepRefusal`):
/// no such step, claimed, locked (a step before it not completed), not done; 0 when it can.
pub fn refusal(step: u8, reached: u8, claimed: u8) -> felt252 {
    if step == 0 || step > STEPS {
        return errors::NO_STEP;
    }
    if claimed & step_bit(step) != 0 {
        return errors::CLAIMED;
    }
    let done = completed(reached);
    if step - 1 > done {
        return errors::LOCKED;
    }
    if step - 1 == done {
        return errors::NOT_DONE;
    }
    0
}

/// The steps that facts of `Village` (`FACT_LAYOUT_SAVED`) or `Account` (the others, the level
/// above them) complete.
pub fn steps_of(facts: u32) -> u8 {
    let mut steps: u8 = 0;
    if facts & FACT_LAYOUT_SAVED != 0 {
        steps = steps | STEP_LAYOUT;
    }
    if facts & FACT_CHEST_OPENED != 0 {
        steps = steps | STEP_CHEST;
    }
    if facts & FACT_SHOP_BOUGHT != 0 {
        steps = steps | STEP_SHOP;
    }
    if facts / FACT_LEVEL_UNIT >= TUTORIAL_LEVEL.into() {
        steps = steps | STEP_LEVEL;
    }
    steps
}

/// `Account`'s facts from what it holds: the chests opened so far, the shop's word (non-zero once a
/// tile was bought) and the XP.
pub fn account_facts(opened: u32, shop: u32, xp: u32) -> u32 {
    let mut facts: u32 = level_of(xp).into() * FACT_LEVEL_UNIT;
    if opened != 0 {
        facts += FACT_CHEST_OPENED;
    }
    if shop != 0 {
        facts += FACT_SHOP_BOUGHT;
    }
    facts
}

#[cfg(test)]
mod tests {
    use paved::ports::facts::{FACT_CHEST_OPENED, FACT_LAYOUT_SAVED, FACT_LEVEL_UNIT};
    use super::{
        STEP_CHEST, STEP_LAYOUT, STEP_LEVEL, Tutorial, TutorialPacking, account_facts, completed,
        errors, needed, refusal, step_bit, step_cobbles, steps_of,
    };

    #[test]
    fn test_steps() {
        let mut sum: u32 = 0;
        let mut step: u8 = 1;
        while step <= 8 {
            sum += step_cobbles(step).unwrap();
            step += 1;
        }
        assert_eq!(sum, 170);
        assert_eq!(step_cobbles(0), Option::None);
        assert_eq!(step_cobbles(9), Option::None);
        assert_eq!(step_bit(1), 1);
        assert_eq!(step_bit(8), 0x80);
        assert_eq!(needed(1), 1);
        assert_eq!(needed(3), 7);
        assert_eq!(needed(8), 0xff);
    }

    #[test]
    fn test_refusals_in_order() {
        assert_eq!(refusal(0, 0xff, 0), errors::NO_STEP);
        assert_eq!(refusal(9, 0xff, 0), errors::NO_STEP);
        // Claimed before locked
        assert_eq!(refusal(3, 0, 4), errors::CLAIMED);
        // Step 1 open and not done; step 2 locked
        assert_eq!(refusal(1, 0, 0), errors::NOT_DONE);
        assert_eq!(refusal(2, 0, 0), errors::LOCKED);
        // An action done before its step opened counts: step 3 done, its step opens with step 2
        assert_eq!(refusal(3, 0b101, 0), errors::LOCKED);
        assert_eq!(refusal(3, 0b111, 0), 0);
        // The next step opens on completion, not on the claim
        assert_eq!(refusal(2, 0b11, 0), 0);
        assert_eq!(completed(0b1011), 2);
        assert_eq!(completed(0xff), 8);
    }

    #[test]
    fn test_facts() {
        assert_eq!(steps_of(FACT_LAYOUT_SAVED), STEP_LAYOUT);
        assert_eq!(steps_of(account_facts(1, 0, 0)), STEP_CHEST);
        assert_eq!(account_facts(1, 0, 0), FACT_CHEST_OPENED + FACT_LEVEL_UNIT);
        // Level 3 from 300 XP (100 x 1 + 100 x 2)
        assert_eq!(steps_of(account_facts(0, 0, 299)), 0);
        assert_eq!(steps_of(account_facts(0, 0, 300)), STEP_LEVEL);
        assert_eq!(account_facts(0, 0, 300) / FACT_LEVEL_UNIT, 3);
        assert_eq!(steps_of(account_facts(0, 8, 0)), super::STEP_SHOP);
    }

    #[test]
    fn test_packing() {
        let tutorial = Tutorial { claimed: 0x81, reached: 0xff };
        assert_eq!(TutorialPacking::unpack(TutorialPacking::pack(tutorial)), tutorial);
    }
}
