/**
 * The devnet files (test/devnet/*.test.ts, unchanged) against the Rust read API and the Rust binary (#1226), through
 * `vitest.devnet-rust.config.ts`. Tests run on a seeded store; the store fill is I3b: the Rust store does not fill the
 * read tables yet (#1225, reopened for I3b), so the rows the tests assert come from a TypeScript-written database.
 *
 * - The API: each indexer a test starts (`node src/main.ts run|rebuild ... --port P`) runs as it did on port P + 1000
 *   and writes the rows; every request the test sends to P is answered by the Rust API (`mirror`) over that indexer's
 *   database, at the state its `/v1/head` gives.
 * - The production binary: beside it, `paved-services --role indexer` follows the same node into a database of its
 *   own, on P + 2000, with the same command (`--rebuild` for a rebuild), and is held to it: every head it serves must
 *   be the node's block (number and hash), it must never halt, and it must reach the node's tip before the test stops
 *   that indexer. A test file fails otherwise (afterAll below). Each stop also appends the TypeScript and Rust heads to
 *   `$PAVED_RUST_REPORT` (default rust-heads.jsonl in the system's temporary folder), one JSON line.
 */
import childProcess, { type ChildProcess, type SpawnOptions } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, expect } from "vitest";
import { BIN, MIRROR } from "./paths.ts";

const REPORT = process.env.PAVED_RUST_REPORT || join(tmpdir(), "rust-heads.jsonl");
const original = childProcess.spawn;
type Head = { status?: string; reason?: string; head?: { number: number; hash: string } | null; behind?: number };
type Watch = { port: number; command: string; samples: number; caught: boolean; problems: string[] };
const watches: Watch[] = [];

const head = async (port: number): Promise<Head | null> => {
  try {
    return (await (await fetch(`http://127.0.0.1:${port}/v1/head`)).json()) as Head;
  } catch {
    return null; // not listening yet, or stopped
  }
};

const rpc = async (url: string, method: string, params: unknown = []) => {
  const answer = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  return ((await answer.json()) as { result: unknown }).result;
};

/** Checks the binary's head against the node: its block, and whether it is the node's tip. */
async function check(watch: Watch, url: string, port: number) {
  const rust = await head(port);
  if (!rust) return;
  if (rust.status === "halted") watch.problems.push(`halted: ${rust.reason}`);
  if (!rust.head) return;
  const [block, tip] = await Promise.all([
    rpc(url, "starknet_getBlockWithTxHashes", { block_id: { block_number: rust.head.number } }) as Promise<{ block_hash: string }>,
    rpc(url, "starknet_blockNumber") as Promise<number>,
  ]);
  // A block replaced on the node meanwhile is not the binary's fault: it is checked again at the next sample.
  if (BigInt(block.block_hash) !== BigInt(rust.head.hash)) {
    const again = (await head(port))?.head;
    const now = (await rpc(url, "starknet_getBlockWithTxHashes", { block_id: { block_number: rust.head.number } })) as { block_hash: string };
    if (again?.number === rust.head.number && BigInt(now.block_hash) !== BigInt(again.hash)) {
      watch.problems.push(`block ${rust.head.number}: served ${rust.head.hash}, the node's ${now.block_hash}`);
    }
    return;
  }
  watch.samples++;
  if (rust.status === "ok" && rust.head.number === tip && rust.behind === 0) watch.caught = true;
}

function indexer(command: string, args: string[], options: SpawnOptions): ChildProcess {
  const flag = (name: string) => args[args.indexOf(name) + 1]!;
  const port = Number(flag("--port"));
  const url = (JSON.parse(readFileSync(flag("--deployment"), "utf8")) as { rpc_url: string }).rpc_url;
  const inner = args.map((a, i) => (args[i - 1] === "--port" ? String(port + 1000) : a));
  const child = original(command, inner, options);
  const mirror = original(MIRROR, [String(port), "", flag("--rate"), "20", `http://127.0.0.1:${port + 1000}`, flag("--db")], {
    stdio: ["ignore", "ignore", "inherit"],
  });
  const rust = original(
    BIN,
    [
      ...["--role", "indexer", "--host", "127.0.0.1", "--port", String(port + 2000)],
      ...["--deployment", flag("--deployment"), "--db", `${flag("--db")}.rust`, "--poll", flag("--poll")],
      ...(args.includes("--recheck-every") ? ["--recheck-every", flag("--recheck-every")] : []),
      ...["--rate", "0", "--no-names"],
      ...(args[1] === "rebuild" ? ["--rebuild"] : []),
    ],
    { stdio: options.stdio, env: options.env },
  );
  const watch: Watch = { port, command: args[1]!, samples: 0, caught: false, problems: [] };
  watches.push(watch);
  let busy = false;
  let last: { ts: Head | null; rust: Head | null } = { ts: null, rust: null };
  const poll = setInterval(() => {
    if (busy) return;
    busy = true;
    void Promise.all([head(port + 1000), head(port + 2000), check(watch, url, port + 2000)])
      .then(([ts, r]) => (last = { ts, rust: r }))
      .catch((error: unknown) => watch.problems.push(String(error)))
      .finally(() => (busy = false));
  }, 200);
  const stop = () => {
    clearInterval(poll);
    mirror.kill("SIGKILL");
    rust.kill("SIGTERM");
  };
  const kill = child.kill.bind(child);
  child.kill = (signal) => {
    appendFileSync(REPORT, `${JSON.stringify({ at: new Date().toISOString(), port, command: args[1], ...last, binary: watch })}\n`);
    stop();
    return kill(signal);
  };
  child.once("exit", stop);
  return child;
}

childProcess.spawn = ((command: string, args?: readonly string[], options?: SpawnOptions) =>
  Array.isArray(args) && String(args[0]).endsWith("/src/main.ts")
    ? indexer(command, [...args] as string[], options ?? {})
    : original(command, args as string[], options ?? {})) as typeof childProcess.spawn;
syncBuiltinESMExports();

afterAll(() => {
  // The production binary, held to the node beside each indexer the file started.
  for (const watch of watches) {
    expect(watch.problems, `the binary beside the indexer on ${watch.port} (${watch.command})`).toEqual([]);
    expect(watch.caught, `the binary beside the indexer on ${watch.port} (${watch.command}) reached the node's tip`).toBe(true);
  }
});
