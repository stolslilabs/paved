//! The Colossus's pure rules (#1199, C7; `docs/architecture/colossus.md`, "On chain"): the site's
//! size, the gauge, the tiers, the top ten's Cobbles, the season's kind and the hands. game-core's
//! `colossus.ts` holds the same figures (`COLOSSUS_*`, `colossusSize`, `colossusRingsFor`,
//! `colossusTopCobbles`, `colossusChainHand`).

use core::poseidon::poseidon_hash_span;
use paved::elements::decks::base::DeckImpl as BaseDeck;
use paved::schedule::clock::variant;

/// The tiles a day brings each builder, and the days of a week.
pub const RATION: u8 = 3;
pub const DAYS: u8 = 7;
/// A district's side, the heart's, and the holes of 64 cells at the start.
pub const DISTRICT: u8 = 8;
pub const HEART: u8 = 16;
pub const HOLES_PER_64: u32 = 36;
/// The holes the site holds for each builder of the last Colossus, and the most rings.
pub const HOLES_PER_BUILDER: u32 = 10;
pub const MAX_RINGS: u8 = 20;
/// The gauge that opens the heart, in percent.
pub const HEART_SHARE: u32 = 50;
/// The builders the plaque pays on top.
pub const TOP: u8 = 10;
/// The tiers of the gauge.
pub const TIERS: u8 = 4;
/// The cards of the base deck a hand is drawn from.
pub const DECK: u32 = 72;

/// The season's kind of area a site favours (game-core's `ColossusMonument.kind`).
pub const KIND_CITY: u8 = 0;
pub const KIND_ROAD: u8 = 1;
pub const KIND_WONDER: u8 = 2;
pub const KIND_FOREST: u8 = 3;

pub mod errors {
    pub const CLOSED: felt252 = 'Colossus: closed';
    pub const WRONG_PERIOD: felt252 = 'Colossus: wrong period';
    pub const OPENED: felt252 = 'Colossus: opened';
    pub const NOT_OPENED: felt252 = 'Colossus: not opened';
    pub const NO_BOARD: felt252 = 'Colossus: no such board';
    pub const RAISED: felt252 = 'Colossus: raised';
    pub const NOT_RAISED: felt252 = 'Colossus: not raised';
    pub const HEART_CLOSED: felt252 = 'Colossus: heart not open';
    pub const COMPLETE: felt252 = 'Colossus: complete';
    pub const NOT_IN_HAND: felt252 = 'Colossus: not in hand';
    pub const NOT_A_HOLE: felt252 = 'Colossus: not a hole';
    pub const NO_NEIGHBORS: felt252 = 'Tile: no neighbors';
    pub const CANNOT_PLACE: felt252 = 'Tile: cannot place';
    pub const DEAD_HOLE: felt252 = 'Colossus: hole no tile fits';
    pub const DEAD_PAIR: felt252 = 'Colossus: pair no tiles fit';
    pub const NOT_OVER: felt252 = 'Colossus: week not over';
    pub const NOTHING: felt252 = 'Colossus: nothing to claim';
    pub const NO_TILING: felt252 = 'Colossus: no tile fits';
}

/// The lots a side of a site of `rings` rings: `2 x rings + 2`, the four middle ones the heart.
#[inline(always)]
pub fn lots(rings: u8) -> u32 {
    2 * rings.into() + 2
}

/// The districts of a site: every lot but the heart's four.
pub fn districts(rings: u8) -> u32 {
    let side = lots(rings);
    side * side - 4
}

/// The cells of a site: 64 a lot.
pub fn cells(rings: u8) -> u32 {
    let side = lots(rings);
    side * side * 64
}

/// The builders a site of `rings` rings holds: 10 holes each.
pub fn capacity(rings: u8) -> u32 {
    let side = lots(rings);
    side * side * HOLES_PER_64 / HOLES_PER_BUILDER
}

/// The rings a site needs for `builders` (those of the last Colossus): the fewest that hold them,
/// 20 at most (game-core's `colossusRingsFor`).
pub fn rings_for(builders: u32) -> u8 {
    let mut rings: u8 = 1;
    while rings < MAX_RINGS {
        if capacity(rings) >= builders {
            break;
        }
        rings += 1;
    }
    rings
}

/// The stones a share (in percent) of `cells` asks, rounded up.
#[inline(always)]
pub fn stones_for(cells: u32, share: u32) -> u32 {
    (cells * share + 99) / 100
}

/// The share (percent) of tier `tier` (0 to 3) and the Cobbles it pays every builder of the week.
pub fn tier(tier: u8) -> (u32, u32) {
    match tier {
        0 => (25, 10),
        1 => (50, 15),
        2 => (75, 20),
        _ => (100, 30),
    }
}

/// The Cobbles of a place among the builders by stones (1 first): 150, 100, 75, then 50 to the
/// 10th; 0 past it.
pub fn top_cobbles(place: u8) -> u32 {
    match place {
        0 => 0,
        1 => 150,
        2 => 100,
        3 => 75,
        _ => if place <= TOP {
            50
        } else {
            0
        },
    }
}

/// The kind of area a week's site favours: the four seasons in turn (game-core's
/// `colossusSeasonOf`: winter cities, spring roads, summer wonders, autumn forests).
#[inline(always)]
pub fn kind_of(period: u32) -> u8 {
    variant(period, 4).try_into().unwrap()
}

/// The plan code of card `card` (`3 d + s`: slot `s` of day `d`) of `player`'s hand in the week of
/// seed `seed`: the base deck's card of index `(word >> 32 s) mod 2^32 mod 72`, the word Poseidon
/// of the week's seed, the day and the player (game-core's `colossusChainHand`).
pub fn hand_plan(seed: felt252, player: felt252, card: u8) -> u8 {
    let day = card / RATION;
    let slot = card % RATION;
    let word: u256 = poseidon_hash_span(array![seed, day.into(), player].span()).into();
    let mut low = word.low;
    let mut s = slot;
    while s > 0 {
        low = low / 0x100000000;
        s -= 1;
    }
    let index: u32 = ((low & 0xffffffff) % DECK.into()).try_into().unwrap();
    BaseDeck::plan(index).into()
}

/// The bit of card `card` in a builder's used cards.
#[inline(always)]
pub fn card_bit(card: u8) -> u32 {
    let mut bit: u32 = 1;
    let mut i = card;
    while i > 0 {
        bit *= 2;
        i -= 1;
    }
    bit
}

/// Whether card `card` is in a hand on `day` (0 Monday): a card of that day or the day before,
/// not used.
pub fn in_hand(card: u8, day: u8, used: u32) -> bool {
    if card >= RATION * DAYS {
        return false;
    }
    let from = card / RATION;
    (from == day || from + 1 == day) && used & card_bit(card) == 0
}

#[cfg(test)]
mod tests {
    use super::{
        KIND_CITY, KIND_FOREST, KIND_ROAD, KIND_WONDER, cells, districts, in_hand, kind_of,
        rings_for, stones_for, tier, top_cobbles,
    };

    #[test]
    fn test_rules_size_from_builders() {
        assert_eq!(rings_for(0), 1);
        // One ring: 16 lots of 36 holes, 576 holes, 57 builders
        assert_eq!(rings_for(57), 1);
        assert_eq!(rings_for(58), 2);
        assert_eq!(rings_for(1_000_000), 20);
        assert_eq!(districts(1), 12);
        assert_eq!(cells(1), 1024);
        assert_eq!(stones_for(1024, 50), 512);
        assert_eq!(stones_for(1025, 25), 257);
    }

    #[test]
    fn test_rules_rewards() {
        assert_eq!(tier(0), (25, 10));
        assert_eq!(tier(3), (100, 30));
        assert_eq!(top_cobbles(1), 150);
        assert_eq!(top_cobbles(3), 75);
        assert_eq!(top_cobbles(10), 50);
        assert_eq!(top_cobbles(11), 0);
        assert_eq!(top_cobbles(0), 0);
    }

    #[test]
    fn test_rules_seasons_and_hands() {
        assert_eq!(kind_of(4), KIND_CITY);
        assert_eq!(kind_of(5), KIND_ROAD);
        assert_eq!(kind_of(6), KIND_WONDER);
        assert_eq!(kind_of(7), KIND_FOREST);
        // Today's and yesterday's cards, not used
        assert!(in_hand(3, 1, 0));
        assert!(in_hand(5, 2, 0));
        assert!(!in_hand(2, 2, 0));
        assert!(!in_hand(3, 1, 0x8));
        assert!(!in_hand(21, 6, 0));
    }
}
