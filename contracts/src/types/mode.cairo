// Internal imports

use paved::constants;

// External imports

use paved::helpers::bitmap::Bitmap;
use paved::types::deck::{Deck, DeckImpl, DeckTrait};
use paved::types::orientation::Orientation;
use paved::types::plan::PlanImpl;

// Constants

pub const NONE: felt252 = 0;
pub const CHALLENGE: felt252 = 'CHALLENGE';
pub const TRIAL: felt252 = 'TRIAL';

// The u8 codes of the modes are persisted in `Game.mode`: 1 is Challenge (named Daily before D-23,
// same code), 2 was Weekly and 3 was Tutorial (gone with D-21). Both stay reserved, never given to
// another mode (P-42, P-49 ruling 4): they read as `None`. 4 is Trial (#1193): a seeded game of
// `Trial` (the Puzzle, the Joust's and the Tournament's games), the Challenge's deck and rules,
// free, its deck from its context's seed.

#[derive(Copy, Drop, Serde, PartialEq)]
pub enum Mode {
    None,
    Challenge,
    Trial,
}

#[generate_trait]
pub impl ModeImpl of ModeTrait {
    #[inline]
    fn price(self: Mode) -> felt252 {
        match self {
            Mode::Challenge => constants::CHALLENGE_PRICE.into(),
            _ => 0,
        }
    }

    #[inline]
    fn duration(self: Mode) -> u64 {
        match self {
            Mode::Challenge | Mode::Trial => constants::CHALLENGE_DURATION,
            _ => 0,
        }
    }

    /// Whether a game of the mode has one player (D-19): every tile is seat 0, the game's player,
    /// so its structures score for that player with no count of their tiles' seats. Challenge does.
    /// Every mode is named, with no fallthrough: a multiplayer mode adds its own arm, false, which
    /// turns the majority count on. `None` is no game (`Game::new` refuses it): false.
    #[inline]
    fn solo(self: Mode) -> bool {
        match self {
            Mode::None => false,
            Mode::Challenge => true,
            Mode::Trial => true,
        }
    }

    #[inline]
    fn deck(self: Mode) -> Deck {
        match self {
            Mode::Challenge | Mode::Trial => Deck::Simple,
            _ => Deck::None,
        }
    }

    #[inline]
    fn parameters(self: Mode, tiles: u128) -> (Orientation, u32, u32) {
        let deck: Deck = self.deck();
        let index = Bitmap::most_significant_bit(tiles).unwrap();
        deck.parameters(index.into())
    }
}

pub impl IntoModeFelt252 of Into<Mode, felt252> {
    #[inline]
    fn into(self: Mode) -> felt252 {
        match self {
            Mode::Challenge => CHALLENGE,
            Mode::Trial => TRIAL,
            _ => NONE,
        }
    }
}

pub impl IntoModeU8 of Into<Mode, u8> {
    #[inline]
    fn into(self: Mode) -> u8 {
        match self {
            Mode::Challenge => 1,
            Mode::Trial => 4,
            _ => 0,
        }
    }
}

pub impl IntoU8Mode of Into<u8, Mode> {
    #[inline]
    fn into(self: u8) -> Mode {
        match self {
            0 => Mode::None,
            1 => Mode::Challenge,
            4 => Mode::Trial,
            _ => Mode::None,
        }
    }
}

#[cfg(test)]
pub mod tests {
    // Core imports

    // Local imports

    use super::{CHALLENGE, Mode, NONE, TRIAL};

    // Constants

    pub const UNKNOWN_FELT: felt252 = 'UNKNOWN';
    pub const UNKNOWN_U8: u8 = 42;

    #[test]
    fn test_mode_into_felt() {
        assert(NONE == Mode::None.into(), 'Mode: wrong None');
        assert(CHALLENGE == Mode::Challenge.into(), 'Mode: wrong Challenge');
    }

    #[test]
    fn test_felt_into_mode() {
        assert(NONE == Mode::None.into(), 'Mode: wrong None');
        assert(CHALLENGE == Mode::Challenge.into(), 'Mode: wrong Challenge');
    }

    #[test]
    fn test_mode_into_u8() {
        assert(0_u8 == Mode::None.into(), 'Mode: wrong None');
        assert(1_u8 == Mode::Challenge.into(), 'Mode: wrong Challenge');
    }

    #[test]
    fn test_u8_into_mode() {
        assert(Mode::None == 0_u8.into(), 'Mode: wrong None');
        assert(Mode::Challenge == 1_u8.into(), 'Mode: wrong Challenge');
    }

    /// A Trial game (#1193) is code 4, the codes of the modes that went left alone
    #[test]
    fn test_trial_mode() {
        assert(TRIAL == Mode::Trial.into(), 'Mode: wrong Trial');
        assert(4_u8 == Mode::Trial.into(), 'Mode: wrong Trial code');
        assert(Mode::Trial == 4_u8.into(), 'Mode: wrong code Trial');
    }

    #[test]
    fn test_unknown_u8_into_mode() {
        assert(Mode::None == UNKNOWN_U8.into(), 'Mode: wrong Unknown');
    }

    /// The codes of the modes that went (2 Weekly, 3 Tutorial) are no mode
    #[test]
    fn test_reserved_u8_into_mode() {
        assert(Mode::None == 2_u8.into(), 'Mode: 2 is reserved');
        assert(Mode::None == 3_u8.into(), 'Mode: 3 is reserved');
    }
}
