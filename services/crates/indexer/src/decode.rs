//! The payload check of every indexed event (#1225), before anything of it is stored: its keys and data must be exactly
//! the members `Indexed::members` declares (as the contracts' ABIs do, `paved-chain`'s tests check that), each a felt
//! within its type's bounds, as `@paved/indexer`'s `events.ts` reads them: an unsigned integer no wider than its type, a
//! bool 0 or 1, a u64 below 2^53 (served as a JSON number), a day id at most `MAX_TOURNAMENT_ID`, a `u256` two u128, a
//! `ByteArray` its full 31-byte words then a pending word no wider than its length (at most 30), a `Span` its length then
//! that many items. Anything else is a `Malformed` event, and the indexer halts on it.
//!
//! Then each field's own rules, every one `events.ts`'s `decode` has (`rules`): a task id other than 0, 1 to 3 tasks, at
//! most 7 conditions, the kinds, pack ids, skins (theme, plan, price) and XP sources in their ranges, the XP total and level on the curve,
//! a skin word of 19 bytes, a claim of some amount, a rename's count other than 0 and its text a player name. `Transfer`
//! is Collection's mint only, and decides what enters the block log: from 0, a token id below `TOKEN_LIMIT`, not 0; a
//! past Tutorial game's token (at or above `TUTORIAL_OFFSET`) is skipped.
//!
//! The guilds' (#1230, `guild/rules.cairo`): a guild id other than 0, a name in its normal form, settings in their ranges,
//! a join's way, a rank under Leader and a leader change's cause known.

use std::fmt;

use paved_chain::events::{Indexed, STRUCTS, felt};

use crate::player_name::name_key;

/// The first token id of a past Tutorial game (D-21): its mint is skipped.
pub const TUTORIAL_OFFSET: u64 = 1 << 32;
/// The first token id that belongs to no game contract, past or present.
pub const TOKEN_LIMIT: u64 = 1 << 33;

pub const MAX_TASKS: u64 = 3;
pub const MAX_CONDITIONS: u64 = 7;
pub const MAX_PACK_ID: u64 = 8;
pub const SKIN_PRICES: std::ops::RangeInclusive<u64> = 50..=100;
/// The bytes of a `SkinsActivated` word: one theme per plan.
pub const SKIN_PLANS: u32 = 19;
pub const XP_SOURCES: u64 = 4;
/// The XP saturates at 2^27 - 1 (`MAX_XP` of `level/curve.cairo`).
pub const MAX_XP: u64 = 0x7ff_ffff;
/// Level `L` starts at `LEVEL_STEP x L (L - 1) / 2` XP (`level/curve.cairo`).
pub const LEVEL_STEP: u64 = 100;

/// The level of `xp` XP: the highest `L` with `LEVEL_STEP x L (L - 1) / 2 <= xp`; 1 at 0 XP.
pub fn level_of(xp: u64) -> u64 {
    let mut level = 1;
    while LEVEL_STEP * (level + 1) * level / 2 <= xp {
        level += 1;
    }
    level
}

/// The largest day id: the API's bound (`api.ts`'s `MAX_TOURNAMENT_ID`), so that no indexed day exceeds it.
pub const MAX_TOURNAMENT_ID: u64 = (((1u64 << 53) - 1) / 86_400) - 1;

/// An event whose keys or data are not its members'.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Malformed(pub String);

impl fmt::Display for Malformed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Checks `keys` (the selector first) and `data` against the members of `event`: true for an event to index, false for
/// one to skip (a Tutorial token's mint).
pub fn check(event: Indexed, keys: &[String], data: &[String]) -> Result<bool, Malformed> {
    let name = event.name();
    let mut from_keys = Cursor::new(keys.get(1..).unwrap_or_default());
    let mut from_data = Cursor::new(data);
    for member in event.members().split(", ") {
        let mut parts = member.splitn(3, ' ');
        let (Some(kind), Some(field), Some(ty)) = (parts.next(), parts.next(), parts.next()) else {
            return Err(Malformed(format!("{name}: a member {member:?} not understood")));
        };
        let cursor = if kind == "k" { &mut from_keys } else { &mut from_data };
        cursor
            .read(ty, field)
            .map_err(|why| Malformed(format!("{name}: {why}")))?;
    }
    if from_keys.at != from_keys.felts.len() || from_data.at != from_data.felts.len() {
        return Err(Malformed(format!(
            "{name}: {} keys and {} data, more than its members",
            keys.len().saturating_sub(1),
            data.len()
        )));
    }
    if event == Indexed::Transfer {
        return mint(keys);
    }
    rules(event, keys, data).map_err(|why| Malformed(format!("{name}: {why}")))?;
    Ok(true)
}

/// A felt of the event, as a number (saturated at u64::MAX: every rule bounds a field far below it); 0 when absent.
fn number(felts: &[String], at: usize) -> u64 {
    let value = felts.get(at).and_then(|v| felt(v)).unwrap_or_default();
    u64::from_str_radix(value.trim_start_matches("0x"), 16).unwrap_or(u64::MAX)
}

/// The rules of the fields beyond their types, as `events.ts`'s `decode`; the types and the shape are checked already.
fn rules(event: Indexed, keys: &[String], data: &[String]) -> Result<(), String> {
    use Indexed::*;
    let (key, datum) = (|at| number(keys, at), |at| number(data, at));
    let within = |value: u64, range: std::ops::RangeInclusive<u64>, what: &str| {
        if range.contains(&value) {
            Ok(())
        } else {
            Err(format!("{what} {value}, expected {} to {}", range.start(), range.end()))
        }
    };
    let tasks = |at: usize| -> Result<usize, String> {
        let count = datum(at);
        within(count, 1..=MAX_TASKS, "tasks")?;
        for i in 0..count as usize {
            if datum(at + 1 + 2 * i) == 0 {
                return Err("task id 0".into());
            }
        }
        Ok(at + 1 + 2 * count as usize)
    };
    match event {
        GuildCreated | GuildSettingsChanged | GuildDisbanded | MemberJoined | MemberLeft | MemberKicked
        | RankChanged | LeaderChanged | RotationClaimed | RotationCancelled
            if key(1) == 0 =>
        {
            Err("guild id 0".into())
        }
        GuildCreated => {
            let name = data.get(1).map_or("0x0", String::as_str);
            guild_name(name).ok_or_else(|| format!("name {name} is not a guild name"))?;
            guild_settings([datum(2), datum(3), datum(4), datum(5)])
        }
        GuildSettingsChanged => guild_settings([datum(0), datum(1), datum(2), datum(3)]),
        MemberJoined => within(datum(1), 1..=3, "via"),
        RankChanged => within(datum(1), 0..=GUILD_OFFICER, "rank"),
        LeaderChanged => within(datum(2), 1..=2, "cause"),
        QuestProgressed | AchievementProgressed if key(2) == 0 => Err("task id 0".into()),
        QuestDefined => {
            let next = tasks(4)?;
            within(datum(next), 0..=MAX_CONDITIONS, "conditions")
        }
        AchievementDefined => tasks(2).map(drop),
        QuestCobblesSet => within(datum(1), 0..=2, "kind"),
        CobblesClaimed => within(datum(0), 1..=6, "kind"),
        CreditClaimed => within(datum(0), 1..=2, "kind"),
        PackSet => within(key(1), 1..=MAX_PACK_ID, "pack id"),
        PackBought => within(datum(0), 1..=MAX_PACK_ID, "pack id"),
        SkinPriced => {
            skin(key(1), key(2))?;
            if datum(0) == 0 {
                Ok(())
            } else {
                within(datum(0), SKIN_PRICES, "price")
            }
        }
        SkinBought => {
            skin(datum(0), datum(1))?;
            within(datum(2), SKIN_PRICES, "price")
        }
        CobblesSpent if datum(2) == 0 => Err("0 cobbles".into()),
        SkinsActivated if bits(&data.first().and_then(|v| felt(v)).unwrap_or_default()) > 8 * SKIN_PLANS => {
            Err(format!("an active word wider than {SKIN_PLANS} bytes"))
        }
        XpGained => {
            within(datum(0), 1..=XP_SOURCES, "source")?;
            let (xp, total, level) = (datum(1), datum(2), datum(3));
            if total > MAX_XP || xp > total {
                return Err(format!("xp {xp} of a total {total}, above the ceiling or the total"));
            }
            if level != level_of(total) {
                return Err(format!(
                    "level {level}, the curve gives {} for {total} XP",
                    level_of(total)
                ));
            }
            Ok(())
        }
        Claimed if datum(0) == 0 && datum(1) == 0 => Err("amount 0".into()),
        Collected if datum(1) == 0 && datum(2) == 0 => Err("amount 0".into()),
        Renamed => renamed(data),
        Founded | TownHallUpgraded | LayoutSlotBought => crate::estate::decode(event, datum),
        ChestGranted | ChestDropped | ChestOpened | ChestClaimed => crate::chests::decode(event, datum),
        TileBought => crate::shop::decode(datum),
        LayoutSaved | LayoutActivated => crate::village::decode(event, data, datum),
        TrialStarted | TrialOver | PuzzlePrizeClaimed => crate::trial::decode(event, datum),
        PuzzleRecorded => crate::puzzle::decode(datum),
        Scored => crate::records::decode(datum),
        TournamentRegistered | TournamentEntered | TournamentRecorded | TournamentClaimed => {
            crate::tournament::decode(event, datum)
        }
        JoustRegistered | JoustEntered | JoustRecorded | JoustSettled | JoustClaimed => {
            crate::joust::decode(event, key, datum)
        }
        BagDrawn | ExpeditionDrawn | ExpeditionPlayed | ExpeditionClaimed => {
            crate::expedition::decode(event, key, datum, data)
        }
        DayBagDrawn | MasterpieceOpened | MasterpiecePlayed | MasterpieceClaimed => {
            crate::masterpiece::decode(event, key, datum, data)
        }
        ColossusOpened | BoardRaised | TilePlaced | TierReached | ColossusClaimed => {
            crate::colossus::decode(event, datum)
        }
        _ => Ok(()),
    }
}

/// The rank of a guild's officers, the highest under its leader's (`GUILD_LEADER`).
pub const GUILD_OFFICER: u64 = 3;
pub const GUILD_LEADER: u64 = 4;

/// A guild's name from its felt (a short string): 3 to 20 ASCII letters and digits, single spaces between words.
pub fn guild_name(value: &str) -> Option<String> {
    let bytes = number_bytes(value);
    let text: String = bytes.iter().skip_while(|b| **b == 0).map(|b| char::from(*b)).collect();
    let normal = (3..=20).contains(&text.len())
        && text
            .split(' ')
            .all(|word| !word.is_empty() && word.bytes().all(|b| b.is_ascii_alphanumeric()));
    normal.then_some(text)
}

/// A guild's settings (`settings_refusal`): an emblem of 24 icons and 18 colours, Open, Request or Invite, a level
/// required up to 20, crowns up to 10,000.
fn guild_settings([emblem, join_type, min_level, min_crowns]: [u64; 4]) -> Result<(), String> {
    let byte = |n: u32| (emblem >> (8 * n)) & 0xff;
    if byte(0) >= 24 || (1..4).any(|n| byte(n) >= 18) {
        return Err(format!("emblem {emblem:#x} outside the icons and colours"));
    }
    if !(1..=3).contains(&join_type) {
        return Err(format!("join type {join_type}, expected 1 to 3"));
    }
    if min_level > 20 || min_crowns > 10_000 {
        return Err(format!(
            "requirements level {min_level}, crowns {min_crowns}, above 20 and 10000"
        ));
    }
    Ok(())
}

/// A skin: a theme other than 0 (the default, which has no skin) and a plan of 1 to `SKIN_PLANS`.
fn skin(theme: u64, plan: u64) -> Result<(), String> {
    if theme == 0 {
        return Err("theme 0 is the default, it has no skin".into());
    }
    if plan == 0 || plan > u64::from(SKIN_PLANS) {
        return Err(format!("plan {plan}, expected 1 to {SKIN_PLANS}"));
    }
    Ok(())
}

/// `Renamed`'s data: its name (a ByteArray of at most one full word, strict UTF-8, a player name), cobbles, a count
/// other than 0.
fn renamed(data: &[String]) -> Result<(), String> {
    let words = number(data, 0) as usize;
    if words > 1 {
        return Err(format!("a name of {words} full words"));
    }
    let length = number(data, 2 + words) as usize;
    let mut bytes = Vec::new();
    for (at, size) in (1..=words).map(|at| (at, 31)).chain([(1 + words, length)]) {
        let word = number_bytes(data.get(at).map(String::as_str).unwrap_or("0x0"));
        bytes.extend_from_slice(&word[32 - size..]);
    }
    let text = String::from_utf8(bytes).map_err(|_| "a name that is not UTF-8".to_owned())?;
    if name_key(&text).is_none() {
        return Err(format!("{text:?} is not a player name"));
    }
    if number(data, 4 + words) == 0 {
        return Err("count 0".into());
    }
    Ok(())
}

/// A felt's 32 bytes, big-endian.
pub(crate) fn number_bytes(value: &str) -> [u8; 32] {
    let digits = felt(value).unwrap_or_default();
    let digits = format!("{:0>64}", digits.trim_start_matches("0x"));
    let mut out = [0u8; 32];
    for (i, byte) in out.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&digits[2 * i..2 * i + 2], 16).unwrap_or(0);
    }
    out
}

/// Collection's `Transfer` (keys from, to, token id low, high; their widths checked): a mint of a game's token.
fn mint(keys: &[String]) -> Result<bool, Malformed> {
    let value = |at: usize| keys.get(at).and_then(|k| felt(k)).unwrap_or_default();
    if value(1) != "0x0" {
        return Err(Malformed(format!(
            "Transfer: a transfer from {}, the collection only mints",
            value(1)
        )));
    }
    let low = u64::from_str_radix(value(3).trim_start_matches("0x"), 16).unwrap_or(u64::MAX);
    if value(4) != "0x0" || low >= TOKEN_LIMIT {
        return Err(Malformed(
            "Transfer: a token id that belongs to no game contract".into(),
        ));
    }
    if low >= TUTORIAL_OFFSET {
        return Ok(false); // a past Tutorial game's token
    }
    if low == 0 {
        return Err(Malformed("Transfer: token id 0 is the game id 0".into()));
    }
    Ok(true)
}

struct Cursor<'a> {
    felts: &'a [String],
    at: usize,
}

/// The number of significant bits of a canonical felt (`0x0` has none).
fn bits(canonical: &str) -> u32 {
    let digits = canonical.trim_start_matches("0x");
    let lead = digits.chars().next().and_then(|c| c.to_digit(16)).unwrap_or(0);
    if lead == 0 {
        return 0;
    }
    4 * (digits.len() as u32 - 1) + (32 - lead.leading_zeros())
}

impl<'a> Cursor<'a> {
    fn new(felts: &'a [String]) -> Self {
        Cursor { felts, at: 0 }
    }

    /// The next felt, canonical, with its width in bits.
    fn next(&mut self, field: &str) -> Result<(String, u32), String> {
        let raw = self.felts.get(self.at).ok_or_else(|| format!("{field} is missing"))?;
        self.at += 1;
        let value = felt(raw).ok_or_else(|| format!("{field} {raw} is not a felt"))?;
        let width = bits(&value);
        Ok((value, width))
    }

    fn uint(&mut self, field: &str, width: u32) -> Result<u64, String> {
        let (value, found) = self.next(field)?;
        if found > width {
            return Err(format!("{field} {value} is wider than u{width}"));
        }
        Ok(u64::from_str_radix(value.trim_start_matches("0x"), 16).unwrap_or(u64::MAX))
    }

    fn read(&mut self, ty: &str, field: &str) -> Result<(), String> {
        match ty {
            "felt252" | "ContractAddress" => self.next(field).map(drop),
            "bool" => match self.uint(field, 1) {
                Ok(_) => Ok(()),
                Err(_) => Err(format!("{field} is not a bool")),
            },
            // A signed integer is its value mod the prime: under 2^31, or within 2^31 below the prime.
            "i32" => {
                let (value, _) = self.next(field)?;
                if crate::fields::signed(&value).is_none() {
                    return Err(format!("{field} {value} is not an i32"));
                }
                Ok(())
            }
            "u8" => self.uint(field, 8).map(drop),
            "u16" => self.uint(field, 16).map(drop),
            "u32" => self.uint(field, 32).map(drop),
            "u128" => self.uint(field, 128).map(drop),
            "u64" => {
                let value = self.uint(field, 64)?;
                let bound = if field == "day_id" || field == "day" {
                    MAX_TOURNAMENT_ID
                } else {
                    (1 << 53) - 1
                };
                if value > bound {
                    return Err(format!("{field} {value} is above {bound}"));
                }
                Ok(())
            }
            "ByteArray" => {
                let words = self.uint(&format!("{field}'s words"), 32)?;
                for _ in 0..words {
                    self.uint(&format!("{field}'s word"), 248)?;
                }
                let (pending, width) = self.next(&format!("{field}'s pending word"))?;
                let length = self.uint(&format!("{field}'s pending length"), 8)?;
                if length > 30 || u64::from(width) > 8 * length {
                    return Err(format!("{field}'s pending word {pending} is not {length} bytes"));
                }
                Ok(())
            }
            span if span.starts_with("Span<") && span.ends_with('>') => {
                let item = &span[5..span.len() - 1];
                let length = self.uint(&format!("{field}'s length"), 32)?;
                // Never more items than felts left: a length a node made up cannot make the check loop for long.
                if length > (self.felts.len() - self.at) as u64 {
                    return Err(format!("{field}'s length {length} is past its data"));
                }
                for _ in 0..length {
                    self.read(item, field)?;
                }
                Ok(())
            }
            name => {
                let members = STRUCTS
                    .iter()
                    .find(|(struct_name, _)| *struct_name == name)
                    .map(|(_, members)| *members)
                    .ok_or_else(|| format!("{field}: no type {name}"))?;
                for member in members.split(", ") {
                    let (inner, inner_ty) = member.split_once(' ').unwrap_or((member, ""));
                    self.read(inner_ty, &format!("{field}.{inner}"))?;
                }
                Ok(())
            }
        }
    }
}
