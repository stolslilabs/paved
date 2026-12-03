//! The payload check of every indexed event (#1225), before anything of it is stored: its keys and data must be exactly
//! the members `Indexed::members` declares (as the contracts' ABIs do, `paved-chain`'s tests check that), each a felt
//! within its type's bounds, as `@paved/indexer`'s `events.ts` reads them: an unsigned integer no wider than its type, a
//! bool 0 or 1, a u64 below 2^53 (served as a JSON number), a day id at most `MAX_TOURNAMENT_ID`, a `u256` two u128, a
//! `ByteArray` its full 31-byte words then a pending word no wider than its length (at most 30), a `Span` its length then
//! that many items. Anything else is a `Malformed` event, and the indexer halts on it.
//!
//! `Transfer` is Collection's mint only, and decides what enters the block log: from 0, a token id below `TOKEN_LIMIT`,
//! not 0; a past Tutorial game's token (at or above `TUTORIAL_OFFSET`) is skipped. The other rules of one field beyond
//! its type (a task id other than 0, a quest's number of tasks, a player name's text) come with the decoder of its
//! family of tables.

use std::fmt;

use paved_chain::events::{Indexed, STRUCTS, felt};

/// The first token id of a past Tutorial game (D-21): its mint is skipped.
pub const TUTORIAL_OFFSET: u64 = 1 << 32;
/// The first token id that belongs to no game contract, past or present.
pub const TOKEN_LIMIT: u64 = 1 << 33;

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
    Ok(true)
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
