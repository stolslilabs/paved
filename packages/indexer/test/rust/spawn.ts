/**
 * The devnet files (test/devnet/*.test.ts, unchanged) against the Rust read API and the Rust binary (#1226), through
 * `vitest.devnet-rust.config.ts`. Tests run on a seeded store; the store fill is I3b: the Rust store does not fill the
 * read tables yet (#1225, reopened for I3b), so the rows the tests assert come from a TypeScript-written database.
 *
 * - The API: each indexer a test starts (`node src/main.ts run|rebuild ... --port P`) runs as it did on port P + 1000
 *   and writes the rows; every request the test sends to P is answered by the Rust API (`mirror`) over that indexer's
 *   database, at the state its `/v1/head` gives.
 * - The production binary: beside it, `paved-services --role indexer` follows the same node into a database of its
 *   own, on P + 2000, with the same command (`--rebuild` for a rebuild), and is held to it (binary.ts): every head it
 *   serves must be the node's block (number and hash; a block the node replaced, for 15 s at most), it must never halt
 *   nor exit, and when the test stops that
 *   indexer it must serve the node's tip of that moment (the stop waits for it, `PAVED_RUST_CATCH_UP_MS`, 60 s). A test
 *   file fails otherwise (afterAll below). The node's stop waits for these checks. Each stop also appends the TypeScript and Rust heads to
 *   `$PAVED_RUST_REPORT` (default rust-heads.jsonl in the system's temporary folder), one JSON line.
 */
import childProcess, { type ChildProcess, type SpawnOptions } from "node:child_process";
import { appendFileSync, closeSync, openSync, readFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, expect } from "vitest";
import { type Head, head, nodeTip, reachesTip, sample, type Tip } from "./binary.ts";
import { BIN, MIRROR } from "./paths.ts";

const REPORT = process.env.PAVED_RUST_REPORT || join(tmpdir(), "rust-heads.jsonl");
/** How long the binary may take to reach the node's tip once a test stops an indexer. */
const CATCH_UP = Number(process.env.PAVED_RUST_CATCH_UP_MS || 60_000);
/** How long the binary may serve a block the node replaced (its rewind is due at its next check). */
const REWIND_GRACE = 15_000;
const original = childProcess.spawn;
type Watch = { port: number; command: string; samples: number; problems: string[]; stopped: boolean };
const watches: Watch[] = [];
const finals: Promise<void>[] = [];

function indexer(command: string, args: string[], options: SpawnOptions): ChildProcess {
  const flag = (name: string) => args[args.indexOf(name) + 1]!;
  const port = Number(flag("--port"));
  const url = (JSON.parse(readFileSync(flag("--deployment"), "utf8")) as { rpc_url: string }).rpc_url;
  const inner = args.map((a, i) => (args[i - 1] === "--port" ? String(port + 1000) : a));
  const child = original(command, inner, options);
  const mirror = original(MIRROR, [String(port), "", flag("--rate"), "20", `http://127.0.0.1:${port + 1000}`, flag("--db")], {
    stdio: ["ignore", "ignore", "inherit"],
  });
  const log = openSync(`${REPORT}.binary-${port}.log`, "a");
  const rust = original(
    BIN,
    [
      ...["--role", "indexer", "--host", "127.0.0.1", "--port", String(port + 2000)],
      ...["--deployment", flag("--deployment"), "--db", `${flag("--db")}.rust`, "--poll", flag("--poll")],
      ...(args.includes("--recheck-every") ? ["--recheck-every", flag("--recheck-every")] : []),
      ...["--rate", "0", "--no-names"],
      ...(args[1] === "rebuild" ? ["--rebuild"] : []),
    ],
    // Its log beside the report (the test's own folder is removed at its end).
    { stdio: ["ignore", log, log], env: options.env },
  );
  closeSync(log);
  const watch: Watch = { port, command: args[1]!, samples: 0, problems: [], stopped: false };
  watches.push(watch);
  let alive = true;
  rust.once("exit", (code, signal) => {
    alive = false;
    if (!watch.stopped) watch.problems.push(`the binary exited while its indexer ran (code ${code}, signal ${signal})`);
  });
  // While the indexer runs: every head the binary serves is the node's block.
  let busy = false;
  let last: { ts: Head | null; rust: Head | null } = { ts: null, rust: null };
  let known: Tip | null = null;
  let mismatched: { since: number; what: string } | null = null;
  const poll = setInterval(() => {
    if (busy) return;
    busy = true;
    void Promise.all([head(port + 1000), head(port + 2000), sample(url, port + 2000), nodeTip(url).catch(() => known)])
      .then(([ts, r, seen, tip]) => {
        last = { ts, rust: r };
        known = tip;
        if (seen.problem) watch.problems.push(seen.problem);
        if (seen.served !== undefined) watch.samples++;
        if (!seen.mismatch) mismatched = null;
        else if (!mismatched) mismatched = { since: Date.now(), what: seen.mismatch };
        else if (Date.now() - mismatched.since > REWIND_GRACE) {
          watch.problems.push(`${mismatched.what} for ${REWIND_GRACE} ms`);
          mismatched = null;
        }
      })
      .catch((error: unknown) => watch.problems.push(String(error)))
      .finally(() => (busy = false));
  }, 200);
  // At the stop: the binary must still be running and reach the node's tip of that moment. The indexer is stopped once
  // that is settled (the test waits for its exit, so the node is still there), then the binary.
  const finish = async (stopIndexer: () => void) => {
    clearInterval(poll);
    const problem = await reachesTip(url, port + 2000, CATCH_UP, () => alive, known).catch((error: unknown) => String(error));
    if (problem) watch.problems.push(`at the stop: ${problem}`);
    watch.stopped = true;
    appendFileSync(REPORT, `${JSON.stringify({ at: new Date().toISOString(), port, command: args[1], ...last, final: await head(port + 2000), binary: watch })}\n`);
    mirror.kill("SIGKILL");
    rust.kill("SIGTERM");
    stopIndexer();
  };
  const kill = child.kill.bind(child);
  let finishing: Promise<void> | null = null;
  child.kill = (signal) => {
    finishing ??= finish(() => kill(signal));
    finals.push(finishing);
    return true;
  };
  // An indexer that ends by itself (a refusal, a crash): no catch-up asked, the binary is stopped with it.
  child.once("exit", () => {
    if (finishing) return;
    clearInterval(poll);
    watch.stopped = true;
    mirror.kill("SIGKILL");
    rust.kill("SIGTERM");
  });
  return child;
}

/**
 * The devnet node: a test's teardown stops it right after its indexer, without waiting; its stop is held until the
 * binary's checks at the indexers' stops are settled, so the node is there to catch up with.
 */
function node(command: string, args: string[], options: SpawnOptions): ChildProcess {
  const child = original(command, args, options);
  const kill = child.kill.bind(child);
  child.kill = (signal) => {
    void Promise.allSettled(finals).then(() => kill(signal));
    return true;
  };
  return child;
}

childProcess.spawn = ((command: string, args?: readonly string[], options?: SpawnOptions) =>
  Array.isArray(args) && String(args[0]).endsWith("/src/main.ts")
    ? indexer(command, [...args] as string[], options ?? {})
    : String(command).endsWith("/starknet-devnet")
      ? node(command, [...(args ?? [])] as string[], options ?? {})
      : original(command, args as string[], options ?? {})) as typeof childProcess.spawn;
syncBuiltinESMExports();

afterAll(async () => {
  await Promise.all(finals);
  // The production binary, held to the node beside each indexer the file started, through to its stop.
  for (const watch of watches) {
    expect(watch.problems, `the binary beside the indexer on ${watch.port} (${watch.command})`).toEqual([]);
    expect(watch.samples, `the binary beside the indexer on ${watch.port} (${watch.command}) served blocks`).toBeGreaterThan(0);
  }
}, 120_000);
