// The Rust builds the harness runs (debug, `cargo build --example mirror -p paved-indexer` and `cargo build -p
// paved-services` in services/), or the files PAVED_RUST_MIRROR and PAVED_RUST_BIN name.
import { resolve } from "node:path";

const TARGET = resolve(import.meta.dirname, "../../../../services/target/debug");
export const MIRROR = process.env.PAVED_RUST_MIRROR || `${TARGET}/examples/mirror`;
export const BIN = process.env.PAVED_RUST_BIN || `${TARGET}/paved-services`;
