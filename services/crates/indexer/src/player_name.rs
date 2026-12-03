//! A player's name (PLAYER-RENAME), ported from `@paved/indexer`'s `player-name.ts`, itself `Avatar`'s rule: 3 to 15
//! characters, letters and digits of one script (Latin, Greek or Cyrillic), single spaces or hyphens between words; its
//! key is its case folded, one player per key on chain.

pub const NAME_MIN: usize = 3;
pub const NAME_MAX: usize = 15;

const LATIN: u8 = 1;
const GREEK: u8 = 2;
const CYRILLIC: u8 = 4;

/// Whether a character other than a separator may be in a name.
fn allowed(code: u32) -> bool {
    if code < 0x80 {
        return (0x30..=0x39).contains(&code) || (0x41..=0x5a).contains(&code) || (0x61..=0x7a).contains(&code);
    }
    !(code <= 0xbf
        || code == 0xd7
        || code == 0xf7
        || (0x300..=0x36f).contains(&code)
        || code == 0x61c
        || code == 0x115f
        || code == 0x1160
        || code == 0x17b4
        || code == 0x17b5
        || (0x180b..=0x180f).contains(&code)
        || code == 0x3164
        || code == 0xffa0
        || (0x2000..=0x2bff).contains(&code)
        || (0x2e00..=0x2e7f).contains(&code)
        || (0x3000..=0x3004).contains(&code)
        || (0x3008..=0x303f).contains(&code)
        || (0xd800..=0xf8ff).contains(&code)
        || (0xfe00..=0xfe6f).contains(&code)
        || (0xfeff..=0xff65).contains(&code)
        || (0xffe0..=0xffff).contains(&code)
        || (0x1f000..=0x1fbff).contains(&code)
        || code >= 0xe0000)
}

fn script(code: u32) -> u8 {
    match code {
        0x41..=0x5a | 0x61..=0x7a | 0xc0..=0x24f | 0x1e00..=0x1eff => LATIN,
        0x370..=0x3ff | 0x1f00..=0x1fff => GREEK,
        0x400..=0x52f => CYRILLIC,
        _ => 0,
    }
}

fn fold(code: u32) -> u32 {
    match code {
        0x41..=0x5a => code + 0x20,
        0xc0..=0xde if code != 0xd7 => code + 0x20,
        0x178 => 0xff,
        0x100..=0x17f => {
            let even = code.is_multiple_of(2);
            if code <= 0x137 || (0x14a..=0x177).contains(&code) {
                if even { code + 1 } else { code }
            } else if (0x139..=0x148).contains(&code) || (0x179..=0x17e).contains(&code) {
                if even { code } else { code + 1 }
            } else {
                code
            }
        }
        0x391..=0x3a9 if code != 0x3a2 => code + 0x20,
        0x410..=0x42f => code + 0x20,
        0x400..=0x40f => code + 0x50,
        _ => code,
    }
}

/// The key of a name (its case folded), or None for a text that is not a name.
pub fn name_key(name: &str) -> Option<String> {
    let count = name.chars().count();
    if !(NAME_MIN..=NAME_MAX).contains(&count) {
        return None;
    }
    let mut after_separator = true;
    let mut scripts = 0;
    for c in name.chars() {
        if c == ' ' || c == '-' {
            if after_separator {
                return None;
            }
            after_separator = true;
        } else {
            if !allowed(c as u32) {
                return None;
            }
            after_separator = false;
            scripts |= script(c as u32);
        }
    }
    if after_separator || ![0, LATIN, GREEK, CYRILLIC].contains(&scripts) {
        return None;
    }
    name.chars().map(|c| char::from_u32(fold(c as u32))).collect()
}
