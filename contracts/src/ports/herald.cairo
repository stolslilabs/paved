//! The `Herald` port (#1190, B6; `docs/architecture/contracts-v2.md`, section 3): what a game over
//! tells `Missions`, in one packed argument, so a game's end makes one call there. Owned by
//! `Missions` (`IHerald::report_outcome`, an allowlisted reporter only). B6 builds the attack's
//! report (`MODE_ATTACK`, from `Matchmaker.settle`), B7 (#1191) the Challenge's (`MODE_CHALLENGE`,
//! from `Challenge`'s game over, its tally); the other modes come with their issues and are
//! refused until then (`'Herald: invalid mode'`).

use paved::helpers::packing::{MASK_8, TWO_POW_16, TWO_POW_8, halves, word};

/// The modes of a report.
pub const MODE_ATTACK: u8 = 1;
/// A Challenge game over (#1191): the tally of `paved::quests::encode` in `tally`, the rest 0.
pub const MODE_CHALLENGE: u8 = 2;
/// The flags of an outcome.
pub const FLAG_WON: u8 = 1;
pub const FLAG_THREE_STARS: u8 = 2;
pub const FLAG_NEW_STAR: u8 = 4;
pub const FLAG_SURRENDERED: u8 = 8;
pub const FLAG_FREE_GAME: u8 = 16;
/// The game counts for no mission task (an NPC attack while `MISSIONS_COUNT_NPC` is false): only
/// its league groups are reported.
pub const FLAG_UNCOUNTED: u8 = 32;

/// The outcome of one game over. Packed: the tally (`quests::encode`) in the low half; `mode`
/// [0, 8) · `stars` [8, 16) · `flags` [16, 24) · `league` [24, 32) · `rival_league` [32, 40) in
/// the high half. (The plan's layout, `contracts-v2.md` section 3, put the mode first: the tally
/// takes the low half whole here, so no field straddles the halves. #1190 widened it by the two
/// leagues, so a league group reached rides on the report's one call.) `league`: the player's new
/// peak when it entered a league group the season had not reached, 0 none; `rival_league` the same
/// for the rival (an attack's defender).
#[derive(Copy, Drop, Debug, PartialEq, Default)]
pub struct Outcome {
    pub mode: u8,
    pub tally: u128,
    pub stars: u8,
    pub flags: u8,
    pub league: u8,
    pub rival_league: u8,
}

const TWO_POW_24: u128 = 0x1000000;
const TWO_POW_32: u128 = 0x100000000;

#[generate_trait]
pub impl OutcomeImpl of OutcomeTrait {
    fn pack(self: Outcome) -> felt252 {
        let high: u128 = self.mode.into()
            + self.stars.into() * TWO_POW_8
            + self.flags.into() * TWO_POW_16
            + self.league.into() * TWO_POW_24
            + self.rival_league.into() * TWO_POW_32;
        word(self.tally, high)
    }

    /// The outcome of a packed felt; bits above 40 in the high half do not unpack.
    fn unpack(value: felt252) -> Outcome {
        let (low, high) = halves(value);
        let rival_league: u8 = (high / TWO_POW_32).try_into().expect('Herald: invalid');
        Outcome {
            mode: (high & MASK_8).try_into().unwrap(),
            tally: low,
            stars: ((high / TWO_POW_8) & MASK_8).try_into().unwrap(),
            flags: ((high / TWO_POW_16) & MASK_8).try_into().unwrap(),
            league: ((high / TWO_POW_24) & MASK_8).try_into().unwrap(),
            rival_league,
        }
    }

    /// The outcome of an attack settled at `stars` (0 to 3).
    fn attack(stars: u8) -> Outcome {
        let mut flags: u8 = 0;
        if stars != 0 {
            flags += FLAG_WON;
        }
        if stars == 3 {
            flags += FLAG_THREE_STARS;
        }
        Outcome { mode: MODE_ATTACK, tally: 0, stars, flags, league: 0, rival_league: 0 }
    }
}

/// The remote side: the entry point `Missions` exposes. `outcome` is `Outcome` packed.
#[starknet::interface]
pub trait IHerald<TContractState> {
    /// Reports `player_id`'s game over to the missions: an allowlisted reporter only.
    /// `rival_id`: the player `outcome.rival_league` is for (an attack's defender; 0 none).
    fn report_outcome(
        ref self: TContractState, player_id: felt252, outcome: felt252, rival_id: felt252,
    );
}
