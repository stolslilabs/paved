//! The skins of the tile plans (cobbles v1, 5; moved from `systems/setup.cairo`, #1181): their
//! bounds, the owned word of a theme and the active word of a player.

/// The tile plans that have a skin: the `Plan` codes 1 to 19 (cobbles v1, 5.1).
pub const PLANS: u8 = 19;
/// The price of a skin when set (0 withdraws it from sale), in cobbles (cobbles v1, 5.2).
pub const SKIN_PRICE_MIN: u8 = 50;
pub const SKIN_PRICE_MAX: u8 = 100;

/// The active skins of a player (one `felt252`, key `player_id`): the theme active for plan `p`
/// (1 to 19) in byte `p - 1` (bits [8 (p - 1), 8 p), 152 bits); 0 is the default theme.
pub fn active_word(themes: Span<u8>) -> felt252 {
    let mut word: u256 = 0;
    let mut i = themes.len();
    while i != 0 {
        i -= 1;
        word = word * 256 + (*themes.at(i)).into();
    }
    word.try_into().unwrap()
}

/// The 19 themes of an active word, plan 1 first.
pub fn active_themes(value: felt252) -> Array<u8> {
    let mut word: u256 = value.into();
    let mut themes: Array<u8> = array![];
    for _ in 0..PLANS {
        themes.append((word % 256).try_into().unwrap());
        word /= 256;
    }
    themes
}

/// The bit of the skin of `plan` (1 to 19) in an owned word, `1 << plan`.
pub fn skin_bit(plan: u8) -> u32 {
    match plan {
        1 => 0x2,
        2 => 0x4,
        3 => 0x8,
        4 => 0x10,
        5 => 0x20,
        6 => 0x40,
        7 => 0x80,
        8 => 0x100,
        9 => 0x200,
        10 => 0x400,
        11 => 0x800,
        12 => 0x1000,
        13 => 0x2000,
        14 => 0x4000,
        15 => 0x8000,
        16 => 0x10000,
        17 => 0x20000,
        18 => 0x40000,
        19 => 0x80000,
        _ => 0,
    }
}

/// The unit of the plan's byte in its half of the active word: 256 to the power of
/// `(plan - 1) mod 16`.
pub fn byte_unit(plan: u8) -> u128 {
    match plan {
        1 => 0x1,
        2 => 0x100,
        3 => 0x10000,
        4 => 0x1000000,
        5 => 0x100000000,
        6 => 0x10000000000,
        7 => 0x1000000000000,
        8 => 0x100000000000000,
        9 => 0x10000000000000000,
        10 => 0x1000000000000000000,
        11 => 0x100000000000000000000,
        12 => 0x10000000000000000000000,
        13 => 0x1000000000000000000000000,
        14 => 0x100000000000000000000000000,
        15 => 0x10000000000000000000000000000,
        16 => 0x1000000000000000000000000000000,
        17 => 0x1,
        18 => 0x100,
        19 => 0x10000,
        _ => 1,
    }
}
