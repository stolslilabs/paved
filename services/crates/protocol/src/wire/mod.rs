//! The wire types of the two APIs (#1219, `services.md` section 8): the indexer's answers (`indexer`) and the social
//! service's requests, answers, errors and socket frames (`social`, `players`, `chat`, `guild`), as `serde` types.
//! Their TypeScript declaration is generated from them (the `ts` feature) and committed as `packages/chain/src/wire.ts`;
//! `tests/wire.rs` fails when the two differ, so the client's types cannot drift.
//!
//! Every number is a safe JSON integer (the declaration maps the 64-bit ones to `number`); an amount that can pass 2^53
//! is a decimal string, a felt or an address `0x` hexadecimal. A v1 field is never removed or retyped, only appended.

/// Derives the wire traits on each item, and its TypeScript declaration with the `ts` feature.
macro_rules! wire {
    ($($item:item)*) => {
        $(
            #[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
            #[cfg_attr(feature = "ts", derive(ts_rs::TS))]
            $item
        )*
    };
}

pub mod chat;
pub mod guild;
pub mod indexer;
pub mod players;
pub mod social;
