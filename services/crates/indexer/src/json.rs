//! The read API's bodies written key by key (#1226): `JSON.stringify` keeps an object's keys in the order they were
//! set, and the golden answers hold those bytes, so an answer is written in the TypeScript query's order, never through
//! a map that sorts its keys.

use std::fmt::Display;

use crate::api::Failure;

/// A JSON object written in the order of its keys (plain ASCII names, never escaped).
pub struct Obj(String);

impl Obj {
    pub fn new() -> Obj {
        Obj(String::from("{"))
    }

    /// `key` and a value already written as JSON (a number, a boolean, an object, a list, null).
    pub fn raw(mut self, key: &str, value: impl Display) -> Obj {
        if self.0.len() > 1 {
            self.0.push(',');
        }
        self.0.push_str(&format!("\"{key}\":{value}"));
        self
    }

    pub fn str(self, key: &str, value: &str) -> Obj {
        self.raw(key, string(value))
    }

    /// A value or null.
    pub fn opt(self, key: &str, value: Option<impl Display>) -> Obj {
        match value {
            Some(value) => self.raw(key, value),
            None => self.raw(key, "null"),
        }
    }

    /// A text or null.
    pub fn opt_str(self, key: &str, value: Option<&str>) -> Obj {
        self.opt(key, value.map(string))
    }

    pub fn end(mut self) -> String {
        self.0.push('}');
        self.0
    }
}

impl Default for Obj {
    fn default() -> Self {
        Obj::new()
    }
}

/// A text as a JSON string (`JSON.stringify`'s escapes: non-ASCII kept as it is).
pub fn string(value: &str) -> String {
    serde_json::Value::from(value).to_string()
}

/// A JSON list of values already written.
pub fn list<T: AsRef<str>>(items: impl IntoIterator<Item = T>) -> String {
    let mut out = String::from("[");
    for (n, item) in items.into_iter().enumerate() {
        if n > 0 {
            out.push(',');
        }
        out.push_str(item.as_ref());
    }
    out.push(']');
    out
}

/// The sum of decimal amounts, as a decimal string (u128 and u256 amounts do not fit an integer: added digit by digit,
/// as `BigInt` adds them). A text that is not a decimal number is a failure, as `BigInt` throws on it.
pub fn decimal_sum<'a>(amounts: impl IntoIterator<Item = &'a str>) -> Result<String, Failure> {
    // Little-endian digits of the running sum.
    let mut sum: Vec<u8> = vec![0];
    for amount in amounts {
        let amount = amount.trim();
        if amount.is_empty() || !amount.bytes().all(|b| b.is_ascii_digit()) {
            return Err(Failure::Internal(format!("{amount:?} is not a decimal amount")));
        }
        let digits: Vec<u8> = amount.bytes().rev().map(|b| b - b'0').collect();
        if digits.len() > sum.len() {
            sum.resize(digits.len(), 0);
        }
        let mut carry = 0;
        for (i, slot) in sum.iter_mut().enumerate() {
            let total = *slot + digits.get(i).copied().unwrap_or(0) + carry;
            *slot = total % 10;
            carry = total / 10;
        }
        if carry > 0 {
            sum.push(carry);
        }
    }
    while sum.len() > 1 && sum.last() == Some(&0) {
        sum.pop();
    }
    Ok(sum.iter().rev().map(|d| char::from(b'0' + d)).collect())
}

/// Whether a felt's hex text is zero (`BigInt(text) === 0n`).
pub fn is_zero_felt(text: &str) -> bool {
    text.strip_prefix("0x").unwrap_or(text).bytes().all(|b| b == b'0')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn amounts_are_added_exactly() {
        let sum = |amounts: &[&str]| decimal_sum(amounts.iter().copied()).unwrap();
        assert_eq!(sum(&[]), "0");
        assert_eq!(sum(&["0", "007"]), "7");
        assert_eq!(sum(&["999", "1"]), "1000");
        // 2^130 + 1,500,000: past u128.
        assert_eq!(
            sum(&["1361129467683753853853498429727072845824", "1500000"]),
            "1361129467683753853853498429727074345824"
        );
        assert!(decimal_sum(["1e3"]).is_err());
    }

    #[test]
    fn an_object_keeps_its_keys_in_order() {
        let body = Obj::new().raw("b", 1).str("a", "é\"").opt("c", None::<u8>).end();
        assert_eq!(body, r#"{"b":1,"a":"é\"","c":null}"#);
        assert_eq!(list(["1", "2"]), "[1,2]");
    }
}
