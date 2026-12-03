// The scenario recorder (#1225): with `PAVED_RECORD_SCENARIOS=1`, each indexer a test settles over a `FakeNode` writes the
// chain it was given as a scenario of services/crates/indexer/tests/differential/recorded/<test file>.json: the blocks
// mined, the
// reorganisations, the block times, the last L1-accepted block, the node's page limits, the deployment and the options of
// the indexer, and a `settle` where the test settled it. The differential test then replays the scenarios of the
// TypeScript tests through both indexers. What a scenario cannot hold (a call intercepted, a block edited in place, a
// wrapped RPC) is left out: the scenario is then the chain without it, still the same chain for both indexers. A test file's
// scenarios are written in one file, one per line, each once (the tests that gave it listed), the last of each indexer.
import { mkdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect } from "vitest";
import type { FakeEvent } from "./fake-node.ts";
import type { Indexer } from "../indexer.ts";
import { SELECTORS } from "../events.ts";

export const RECORDING = process.env.PAVED_RECORD_SCENARIOS === "1";
const DIR = fileURLToPath(new URL("../../../../services/crates/indexer/tests/differential/recorded/", import.meta.url));
const SETUP = "0x9999";

/** The names of the selectors: the indexed and ignored names, and every name a test made an event of. */
const names = new Map<string, string>(Object.entries(SELECTORS).map(([name, selector]) => [selector, name]));

export function nameSelector(name: string, selector: string) {
  names.set(selector, name);
}

export type Recorded =
  | { mine: FakeEvent[][][] }
  | { reorg: { depth: number; blocks: FakeEvent[][][]; same_hash: boolean } }
  | { time: number }
  | { interval: number }
  | { l1: number | null }
  | { max_chunk: number }
  | { max_span: number | null }
  | { settle: Indexer };

/** What a node did, and the values a replay starts from. */
export class History {
  readonly steps: Recorded[] = [];
  time = 1_000_000;
  interval = 1;
  l1: number | null = null;
  maxChunk = 1024;
  maxSpan: number | null = null;
  /** Mining inside a reorganisation is the reorganisation's. */
  quiet = false;

  readonly start: number;

  constructor(start: number) {
    this.start = start;
  }

  /** Before a block is mined: the node's time and interval, when they are not the replay's. */
  clock(node: { time: number; interval: number }) {
    if (node.interval !== this.interval) this.steps.push({ interval: (this.interval = node.interval) });
    if (node.time !== this.time) this.steps.push({ time: (this.time = node.time) });
  }

  mined(node: { time: number }, transactions: FakeEvent[][]) {
    this.time = node.time;
    if (this.quiet) return;
    const last = this.steps.at(-1);
    if (last && "mine" in last) last.mine.push(transactions);
    else this.steps.push({ mine: [transactions] });
  }

  /** Before an indexer reads: the node's last L1-accepted block and page limits, when they changed. */
  settled(node: { l1Accepted: number | null; maxChunk: number; maxSpan: number | null }, indexer: Indexer) {
    if (node.l1Accepted !== this.l1) this.steps.push({ l1: (this.l1 = node.l1Accepted) });
    if (node.maxChunk !== this.maxChunk) this.steps.push({ max_chunk: (this.maxChunk = node.maxChunk) });
    if (node.maxSpan !== this.maxSpan) this.steps.push({ max_span: (this.maxSpan = node.maxSpan) });
    this.steps.push({ settle: indexer });
    write(this, indexer);
  }
}

const CANONICAL = /^0x[0-9a-f]+$/i;

/** An event as a scenario writes it: its name (or its raw selector), then its keys and data; undefined when not writable. */
function eventOf(event: FakeEvent) {
  const values = [...event.keys, ...event.data];
  if (!values.every((value) => CANONICAL.test(value) && BigInt(value) < 2n ** 252n)) return undefined;
  const canonical = (value: string) => `0x${BigInt(value).toString(16)}`;
  const [selector, ...keys] = event.keys;
  const name = selector === undefined ? undefined : names.get(canonical(selector));
  return {
    source: event.source,
    ...(name !== undefined ? { name } : { selector: selector === undefined ? null : canonical(selector) }),
    keys: keys.map(canonical),
    data: event.data.map(canonical),
  };
}

function blocksOf(blocks: FakeEvent[][][]) {
  const out = blocks.map((block) => block.map((transaction) => transaction.map(eventOf)));
  return out.flat(2).every((event) => event !== undefined) ? out : undefined;
}

/** Writes the scenario of `indexer` on the node of `history`: its settles only, every other step. */
function write(history: History, indexer: Indexer) {
  const state = expect.getState();
  const test = `${(state.testPath ?? "").split("/").pop()?.replace(/\.test\.ts$/, "")}: ${state.currentTestName ?? ""}`;
  // The scenarios' own replays (differential.test.ts, golden.test.ts) are not new scenarios.
  if (/^(differential|golden):/.test(test)) return;
  // The indexer's private configuration, read as a test may: the deployment and the options it was built with.
  const o = indexer as unknown as {
    config: { account: string; collection?: string; arena?: string; vault?: string; avatar?: string; from: number };
    depth: number | "l1";
    range: number;
    concurrency: number;
    batch: number;
    recheck: { depth: number };
  };
  const steps: unknown[] = [];
  for (const step of history.steps) {
    if ("settle" in step) {
      if (step.settle === indexer) steps.push({ settle: true });
    } else if ("mine" in step) {
      const blocks = blocksOf(step.mine);
      if (!blocks) return;
      steps.push({ mine: blocks });
    } else if ("reorg" in step) {
      const blocks = blocksOf(step.reorg.blocks);
      if (!blocks) return;
      steps.push({ reorg: { ...step.reorg, blocks } });
    } else steps.push(step);
  }
  const optional = (["arena", "vault", "avatar"] as const).filter((name) => o.config[name] !== undefined);
  const options = {
    depth: o.depth,
    range: o.range,
    concurrency: o.concurrency,
    batch: o.batch,
    recheck: o.recheck.depth,
    ...(optional.length > 0 ? { contracts: optional } : {}),
    ...(BigInt(o.config.account) === BigInt(SETUP) ? { setup: true } : {}),
    ...(o.config.collection === undefined ? { collection: false } : {}),
    ...(o.config.from !== 1 ? { from: o.config.from } : {}),
    ...(history.start !== 1 ? { start: history.start } : {}),
  };
  const [file, name] = [test.slice(0, test.indexOf(": ")), test.slice(test.indexOf(": ") + 2)];
  latest.set(`${name}\n${indexerNumber(test, indexer)}`, { test: name, options, steps });
  // The file's scenarios, each once, in the order their tests first gave them.
  const unique = new Map<string, { tests: string[]; options: unknown; steps: unknown[] }>();
  for (const { test: by, options: opts, steps: st } of latest.values()) {
    const key = JSON.stringify([opts, st]);
    const found = unique.get(key);
    if (found) {
      if (!found.tests.includes(by)) found.tests.push(by);
    } else unique.set(key, { tests: [by], options: opts, steps: st });
  }
  const lines = [...unique.values()].map((scenario) => JSON.stringify(scenario));
  mkdirSync(DIR, { recursive: true });
  writeFileSync(`${DIR}${file}.json`, `[\n${lines.join(",\n")}\n]\n`);
}

/** The last scenario of each indexer of this test file (one worker runs a file's tests, in order). */
const latest = new Map<string, { test: string; options: unknown; steps: unknown[] }>();

const numbers = new WeakMap<Indexer, number>();
const counts = new Map<string, number>();

/** A number of each indexer, in the order they first settle within its test. */
function indexerNumber(test: string, indexer: Indexer): number {
  if (!numbers.has(indexer)) {
    const next = (counts.get(test) ?? 0) + 1;
    counts.set(test, next);
    numbers.set(indexer, next);
  }
  return numbers.get(indexer)!;
}
