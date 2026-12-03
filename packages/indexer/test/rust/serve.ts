/**
 * `serve` of src/server.ts for @paved/chain's IndexerClient tests against the Rust read API (#1226), through
 * `vitest.rust.config.ts`: the tests are unchanged. Tests run on a seeded store; the store fill is I3b: the test's
 * TypeScript indexer writes the rows (the Rust store does not fill the read tables yet, #1225, reopened for I3b); every
 * request is answered by the Rust API (`mirror`, an example of
 * services/crates/indexer) over a copy of its database, taken whenever the indexer's state (served block, status,
 * reason, tip) changed. Build it first: `cargo build --example mirror` in services/.
 */
import { spawn } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { createServer, request as forward, type Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import type { DatabaseSync } from "node:sqlite";
import type { Indexer } from "../../src/indexer.ts";
import type { ServeOptions } from "../../src/server.ts";
import { MIRROR } from "./paths.ts";

const copies = mkdtempSync(join(tmpdir(), "paved-mirror-"));
let copied = 0;

export function serve(indexer: Indexer, options: ServeOptions = {}): Server {
  const origins = (options.allowedOrigins ?? []).join(",");
  const rate = options.rateLimit?.rate ?? 0;
  const burst = options.rateLimit?.burst ?? 20;
  const mirror = spawn(MIRROR, ["0", origins, String(rate), String(burst)], { stdio: ["pipe", "pipe", "inherit"] });
  const lines = createInterface({ input: mirror.stdout });
  const waiting: ((line: string) => void)[] = [];
  lines.on("line", (line) => waiting.shift()?.(line));
  const next = () => new Promise<string>((resolve) => waiting.push(resolve));
  const port = next().then((line) => Number(line.split(":").pop()));
  let synced = "";
  const sync = async () => {
    const key = JSON.stringify([indexer.served, indexer.status, indexer.reason, indexer.chainTip]);
    if (key === synced) return;
    const db = join(copies, `${process.pid}-${copied++}.sqlite`);
    (indexer.store as unknown as { db: DatabaseSync }).db.exec(`VACUUM INTO '${db}'`);
    const served = next();
    const state = { db, status: indexer.status, reason: indexer.reason, served: indexer.served, chain_tip: indexer.chainTip };
    mirror.stdin.write(`${JSON.stringify(state)}\n`);
    await served;
    synced = key;
  };
  // One request at a time: each reads the state it was sent at.
  let queue = Promise.resolve();
  const server = createServer((request, response) => {
    queue = queue.then(async () => {
      await sync();
      const to = await port;
      await new Promise<void>((done) => {
        const out = forward({ host: "127.0.0.1", port: to, method: request.method, path: request.url, headers: request.headers });
        out.on("response", (answer) => {
          response.writeHead(answer.statusCode ?? 502, answer.headers);
          answer.pipe(response);
          answer.on("end", done);
        });
        out.on("error", (error) => {
          response.writeHead(502).end(String(error));
          done();
        });
        request.pipe(out);
      });
    });
  });
  server.on("close", () => mirror.kill());
  return server;
}
