// The devnet scenario (unchanged) against the Rust read API and binary (#1226): see test/rust/spawn.ts.
// `bun run test:devnet:rust`, after `cargo build --example mirror -p paved-indexer` and `cargo build -p paved-services`
// in services/.
import { defineConfig, mergeConfig } from "vitest/config";
import devnet from "./vitest.devnet.config.ts";

export default mergeConfig(devnet, defineConfig({ test: { setupFiles: ["test/rust/spawn.ts"] } }));
