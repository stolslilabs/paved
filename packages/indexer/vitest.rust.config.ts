// @paved/chain's IndexerClient tests (test/indexer-real.test.ts, unchanged) against the Rust read API (#1226): the
// indexer's `serve` is replaced by test/rust/serve.ts. `bun run test:rust` here, after `cargo build --example mirror
// -p paved-indexer` in services/.
import { resolve } from "node:path";
import { defineConfig } from "vitest/config";

export default defineConfig({
  root: resolve(import.meta.dirname, "../chain"),
  resolve: { alias: [{ find: /^.*\/indexer\/src\/server\.ts$/, replacement: resolve(import.meta.dirname, "test/rust/serve.ts") }] },
  test: { include: ["test/indexer-real.test.ts"] },
});
