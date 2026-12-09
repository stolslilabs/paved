//! The Town Hall and the layout slots (#1186, B2; `docs/architecture/village-v2.md`), as
//! game-core's `rules/town-hall.ts` and `rules/layout-slots.ts`: the prices and the player levels
//! asked are constants (a `match`, no storage), the refusals checked in game-core's order. The
//! parity is `contracts/fixtures/estate.json`, read by both sides.

/// The highest Town Hall level. Level 0 is a village not founded yet.
pub const TOWN_HALL_LEVELS: u8 = 10;
/// The village's slots at level 1, the Town Hall counted as one, and the slots of each level more.
pub const SLOT_BASE: u8 = 9;
pub const SLOT_STEP: u8 = 2;
/// The layout slots, the first free.
pub const LAYOUT_SLOTS: u8 = 3;

/// `townHallRefusal`'s reasons, in its order (0: none).
pub const HALL_MAX_LEVEL: u8 = 1;
pub const HALL_LEVEL_TOO_LOW: u8 = 2;
pub const HALL_PRICE_CHANGED: u8 = 3;
pub const HALL_NOT_ENOUGH_COBBLES: u8 = 4;

/// `buySlotRefusal`'s reasons, in its order (0: none).
pub const SLOT_NOT_A_SLOT: u8 = 1;
pub const SLOT_OPEN: u8 = 2;
pub const SLOT_PRICE_CHANGED: u8 = 3;
pub const SLOT_NOT_ENOUGH_COBBLES: u8 = 4;

/// The Town Hall's byte of the purse (`paved::systems::account::Purse::estate`): its level in the
/// low 4 bits, the bitmap of the layout slots bought (bit `i` slot `i`) above them.
pub fn hall_level(estate: u8) -> u8 {
    estate % 0x10
}

pub fn hall_bought(estate: u8) -> u8 {
    estate / 0x10
}

pub fn hall_byte(level: u8, bought: u8) -> u8 {
    level + bought * 0x10
}

/// The Cobbles of the upgrade from `level` to the next (`TOWN_HALL_PRICES[level]`), 0 at the last.
pub fn town_hall_price(level: u8) -> u32 {
    match level {
        0 => 0,
        1 => 40,
        2 => 80,
        3 => 150,
        4 => 250,
        5 => 400,
        6 => 600,
        7 => 800,
        8 => 1000,
        9 => 1200,
        _ => 0,
    }
}

/// The player level the upgrade from `level` asks (`TOWN_HALL_PLAYER_LEVELS[level]`), 0 at the
/// last.
pub fn town_hall_player_level(level: u8) -> u16 {
    match level {
        0 => 1,
        1 => 2,
        2 => 4,
        3 => 6,
        4 => 8,
        5 => 10,
        6 => 12,
        7 => 14,
        8 => 17,
        9 => 20,
        _ => 0,
    }
}

/// The slots of a village whose Town Hall is at `level`, the Town Hall counted as one: 9 at level
/// 1, 27 at level 10; 0 for a village not founded.
pub fn town_hall_slots(level: u8) -> u8 {
    if level == 0 {
        return 0;
    }
    SLOT_BASE + SLOT_STEP * (level - 1)
}

/// Why the upgrade from `level` (1 or more) is refused for a player at `player_level` holding
/// `cobbles`, who confirmed `confirmed_price`; 0: none.
pub fn town_hall_refusal(level: u8, player_level: u16, confirmed_price: u32, cobbles: u64) -> u8 {
    if level >= TOWN_HALL_LEVELS {
        return HALL_MAX_LEVEL;
    }
    if player_level < town_hall_player_level(level) {
        return HALL_LEVEL_TOO_LOW;
    }
    if confirmed_price != town_hall_price(level) {
        return HALL_PRICE_CHANGED;
    }
    if cobbles < confirmed_price.into() {
        return HALL_NOT_ENOUGH_COBBLES;
    }
    0
}

/// A layout slot's price (`LAYOUT_SLOT_PRICES`), `None`: not a slot.
pub fn layout_slot_price(slot: u8) -> Option<u32> {
    match slot {
        0 => Some(0),
        1 => Some(100),
        2 => Some(250),
        _ => None,
    }
}

/// The bit of `slot` in a bitmap of bought slots; slot 0 is open from the start.
pub fn slot_bit(slot: u8) -> u8 {
    match slot {
        0 => 1,
        1 => 2,
        _ => 4,
    }
}

/// Why `slot` cannot be bought at `confirmed_price` with `cobbles` by a player whose bought slots
/// are `bought` (bit `i` slot `i`); 0: none.
pub fn layout_slot_refusal(bought: u8, slot: u8, confirmed_price: u32, cobbles: u64) -> u8 {
    let price = match layout_slot_price(slot) {
        Some(price) => price,
        None => { return SLOT_NOT_A_SLOT; },
    };
    if slot == 0 || bought & slot_bit(slot) != 0 {
        return SLOT_OPEN;
    }
    if price != confirmed_price {
        return SLOT_PRICE_CHANGED;
    }
    if cobbles < price.into() {
        return SLOT_NOT_ENOUGH_COBBLES;
    }
    0
}
