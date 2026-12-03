/**
 * The devnet scenario (test/devnet/scenario.test.ts, unchanged) against the Rust read API and binary (#1226), through
 * `vitest.devnet-rust.config.ts`. Each indexer the scenario starts (`node src/main.ts run|rebuild ... --port P`) runs as
 * it did on another port, P + 1000, and writes the rows (the Rust store does not fill the read tables yet, #1225);
 * every request the scenario sends to P is answered by the Rust API (`mirror`) over that indexer's database, at the
 * state its `/v1/head` gives. Beside it the Rust binary (`paved-services --role indexer`) follows the same node into a
 * database of its own on P + 2000; when the scenario stops an indexer, the two heads are written to
 * `$PAVED_RUST_REPORT` (default rust-heads.jsonl in the system's temporary folder), one JSON line.
 */
import childProcess, { type ChildProcess, type SpawnOptions } from "node:child_process";
import { appendFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BIN, MIRROR } from "./paths.ts";

const REPORT = process.env.PAVED_RUST_REPORT || join(tmpdir(), "rust-heads.jsonl");
const original = childProcess.spawn;
type Head = { status?: string; head?: { number: number; hash: string } | null; behind?: number };

const head = async (port: number): Promise<Head | string> => {
  try {
    return (await (await fetch(`http://127.0.0.1:${port}/v1/head`)).json()) as Head;
  } catch (error) {
    return String(error);
  }
};

function indexer(command: string, args: string[], options: SpawnOptions): ChildProcess {
  const flag = (name: string) => args[args.indexOf(name) + 1]!;
  const port = Number(flag("--port"));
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
      ...["--recheck-every", flag("--recheck-every"), "--rate", "0", "--no-names"],
      ...(args[1] === "rebuild" ? ["--rebuild"] : []),
    ],
    { stdio: options.stdio, env: options.env },
  );
  // The heads, polled: kill() is synchronous, so the last pair is the one written.
  let last: { ts: Head | string; rust: Head | string } | null = null;
  const poll = setInterval(() => {
    void Promise.all([head(port + 1000), head(port + 2000)]).then(([ts, r]) => (last = { ts, rust: r }));
  }, 200);
  const stop = () => {
    clearInterval(poll);
    mirror.kill("SIGKILL");
    rust.kill("SIGTERM");
  };
  const kill = child.kill.bind(child);
  child.kill = (signal) => {
    appendFileSync(REPORT, `${JSON.stringify({ at: new Date().toISOString(), port, command: args[1], ...last })}\n`);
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
