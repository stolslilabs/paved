//! The members of an indexed event, by name, as `@paved/indexer`'s `events.ts` decodes them: read from its keys and data
//! after `decode::check` accepted them, so every member is there with its type's width (a value a node made up never
//! reaches this reader). Each member keeps its own felts; the accessors give them in the forms the tables store.

use paved_chain::events::{Indexed, STRUCTS, felt};
use serde_json::{Value, json};

use crate::decode::number_bytes;

/// The members of one event: each name with the felts it spans (a `u256` two, a `Span` its length then its items).
pub struct Fields {
    members: Vec<(&'static str, Vec<String>)>,
}

/// How many felts a value of `ty` spans at `felts` (a `Span`'s and a `ByteArray`'s length are read from them).
fn width(ty: &str, felts: &[String]) -> usize {
    let at = |i: usize| felts.get(i).map_or(0, |v| to_u64(v) as usize);
    match ty {
        "u256" => 2,
        "ByteArray" => 3 + at(0),
        span if span.starts_with("Span<") && span.ends_with('>') => {
            let item = &span[5..span.len() - 1];
            let mut used = 1;
            for _ in 0..at(0) {
                used += width(item, felts.get(used..).unwrap_or_default());
            }
            used
        }
        name => match STRUCTS.iter().find(|(struct_name, _)| *struct_name == name) {
            Some((_, members)) => members
                .split(", ")
                .map(|member| width(member.split_once(' ').map_or("", |(_, t)| t), &[]))
                .sum(),
            None => 1,
        },
    }
}

/// A felt as a number (saturated at u64::MAX; every member read so is checked far below it).
fn to_u64(value: &str) -> u64 {
    u64::from_str_radix(felt(value).unwrap_or_default().trim_start_matches("0x"), 16).unwrap_or(u64::MAX)
}

fn to_u128(value: &str) -> u128 {
    u128::from_str_radix(felt(value).unwrap_or_default().trim_start_matches("0x"), 16).unwrap_or(u128::MAX)
}

/// `low + high x 2^128` in decimal, as JavaScript's `String` of a bigint writes it.
fn decimal_u256(low: u128, high: u128) -> String {
    if high == 0 {
        return low.to_string();
    }
    // Four 64-bit limbs, most significant first, divided by 10^19 until nothing is left.
    let mut limbs = [(high >> 64) as u64, high as u64, (low >> 64) as u64, low as u64];
    const CHUNK: u64 = 10_000_000_000_000_000_000;
    let mut chunks = Vec::new();
    while limbs.iter().any(|&limb| limb != 0) {
        let mut rest: u128 = 0;
        for limb in &mut limbs {
            let current = (rest << 64) | u128::from(*limb);
            *limb = (current / u128::from(CHUNK)) as u64;
            rest = current % u128::from(CHUNK);
        }
        chunks.push(rest as u64);
    }
    let mut text = chunks.pop().map(|c| c.to_string()).unwrap_or_default();
    while let Some(chunk) = chunks.pop() {
        text.push_str(&format!("{chunk:019}"));
    }
    text
}

/// An `i32` from its felt: the value under 2^31, or the prime less it within 2^31 below the prime; None for another felt.
pub fn signed(value: &str) -> Option<i64> {
    let value = starknet_types_core::felt::Felt::from_hex(&felt(value)?).ok()?;
    let fits = |v: starknet_types_core::felt::Felt| u64::try_from(v).ok().filter(|&n| n < 1 << 31).map(|n| n as i64);
    fits(value).or_else(|| fits(-value - starknet_types_core::felt::Felt::ONE).map(|n| -n - 1))
}

/// A felt as the tables write it: lowercase 0x hex, zero-padded to 66 characters (`events.ts`'s `padded`).
pub fn padded(value: &str) -> String {
    format!("0x{:0>64}", felt(value).unwrap_or_default().trim_start_matches("0x"))
}

impl Fields {
    /// The members of `event` in `keys` (the selector first) and `data`.
    pub fn read(event: Indexed, keys: &[String], data: &[String]) -> Fields {
        let (mut key_at, mut data_at) = (1, 0);
        let mut members = Vec::new();
        for member in event.members().split(", ") {
            let mut parts = member.splitn(3, ' ');
            let (kind, name, ty) = (
                parts.next().unwrap_or_default(),
                parts.next().unwrap_or_default(),
                parts.next().unwrap_or_default(),
            );
            let (felts, at) = if kind == "k" {
                (keys, &mut key_at)
            } else {
                (data, &mut data_at)
            };
            let rest = felts.get(*at..).unwrap_or_default();
            let used = width(ty, rest).min(rest.len());
            members.push((name, rest[..used].to_vec()));
            *at += used;
        }
        Fields { members }
    }

    fn felts(&self, name: &str) -> &[String] {
        self.members
            .iter()
            .find(|(member, _)| *member == name)
            .map_or(&[], |(_, felts)| felts.as_slice())
    }

    fn at(&self, name: &str, index: usize) -> &str {
        self.felts(name).get(index).map_or("0x0", String::as_str)
    }

    /// An unsigned member (u8 to u64, a bool 0 or 1) as a number.
    pub fn u64(&self, name: &str) -> u64 {
        to_u64(self.at(name, 0))
    }

    /// The same as an SQLite INTEGER (every such member is below 2^53).
    pub fn int(&self, name: &str) -> i64 {
        i64::try_from(self.u64(name)).unwrap_or(i64::MAX)
    }

    /// An `i32` member as a number (`decode::check` accepted it).
    pub fn signed(&self, name: &str) -> i64 {
        signed(self.at(name, 0)).unwrap_or_default()
    }

    /// A felt member (an address, a felt252) padded to 66 characters.
    pub fn padded(&self, name: &str) -> String {
        padded(self.at(name, 0))
    }

    /// A u128 or u256 member in decimal.
    pub fn decimal(&self, name: &str) -> String {
        let felts = self.felts(name);
        if felts.len() == 2 {
            return decimal_u256(to_u128(&felts[0]), to_u128(&felts[1]));
        }
        to_u128(self.at(name, 0)).to_string()
    }

    /// A u256 member is 0.
    pub fn is_zero(&self, name: &str) -> bool {
        self.felts(name).iter().all(|v| to_u128(v) == 0)
    }

    /// A member of a struct member (`schedule.start`), as a number: the struct's felts in declared order.
    pub fn inner(&self, name: &str, index: usize) -> i64 {
        i64::try_from(to_u64(self.at(name, index))).unwrap_or(i64::MAX)
    }

    /// A `Span<QuestTask>` or `Span<AchievementTask>`, as `events.ts` writes it (`[{"taskId":..,"total":..}]`).
    pub fn tasks(&self, name: &str) -> Value {
        let felts = self.felts(name);
        let count = felts.first().map_or(0, |v| to_u64(v) as usize);
        let item = |i: usize| felts.get(i).map_or(0, |v| to_u64(v));
        (0..count)
            .map(|i| json!({ "taskId": item(1 + 2 * i), "total": item(2 + 2 * i) }))
            .collect()
    }

    /// A `Span<felt252>`'s items, canonical.
    pub fn words(&self, name: &str) -> Vec<String> {
        self.felts(name).iter().skip(1).filter_map(|v| felt(v)).collect()
    }

    /// A `Span<u32>`.
    pub fn list(&self, name: &str) -> Value {
        let felts = self.felts(name);
        felts.iter().skip(1).map(|v| to_u64(v)).collect()
    }

    /// A `ByteArray` as UTF-8 text (its full words, then its pending word of its length).
    pub fn text(&self, name: &str) -> String {
        let felts = self.felts(name);
        let words = felts.first().map_or(0, |v| to_u64(v) as usize);
        let length = felts.get(2 + words).map_or(0, |v| to_u64(v) as usize).min(32);
        let mut bytes = Vec::new();
        for (at, size) in (1..=words).map(|at| (at, 31)).chain([(1 + words, length)]) {
            let word = number_bytes(felts.get(at).map_or("0x0", String::as_str));
            bytes.extend_from_slice(&word[32 - size..]);
        }
        String::from_utf8_lossy(&bytes).into_owned()
    }

    /// The bytes of a felt member, big-endian.
    pub fn bytes(&self, name: &str) -> [u8; 32] {
        number_bytes(self.at(name, 0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_u256_is_written_in_decimal() {
        assert_eq!(decimal_u256(0, 0), "0");
        assert_eq!(decimal_u256(u128::MAX, 0), u128::MAX.to_string());
        // 2^128 and 2^256 - 1
        assert_eq!(decimal_u256(0, 1), "340282366920938463463374607431768211456");
        assert_eq!(
            decimal_u256(u128::MAX, u128::MAX),
            "115792089237316195423570985008687907853269984665640564039457584007913129639935"
        );
        assert_eq!(decimal_u256(5, 1), "340282366920938463463374607431768211461");
    }

    #[test]
    fn a_felt_is_padded() {
        assert_eq!(padded("0xA1"), format!("0x{:0>64}", "a1"));
    }
}
