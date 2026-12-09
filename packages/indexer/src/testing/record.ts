// The scenario recorder (#1225): with `PAVED_RECORD_SCENARIOS=1`, each indexer a test drives over a `FakeNode` (by
// `settle`, or by its own calls of `step`) writes the chain it was given as a scenario of
// services/crates/indexer/tests/differential/recorded/<test file>.json: the blocks mined, the reorganisations, the block
// times, the last L1-accepted block, the node's page limits, the deployment and the options of the indexer, a `settle` or a
// `step` where the test drove it, and each change a test made to the chain while the indexer was reading (`beforeCall`)
// as an `on_call`: the steps applied at the nth call of a method since the read began (or since the last such change).
// The differential test replays the scenarios of the TypeScript tests through both indexers.
//
// What a scenario cannot hold is named in its `lost`: an answer a test rewrote (`tamper`), a test's own RPC around the
// node's, a page refusal of another text. The scenario is then the chain without it, still the same for both indexers.
// A test file's scenarios are written in one file, one per line, each once (the tests that gave it listed), the last of
// each indexer.
import { mkdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect } from "vitest";
import type { FakeEvent, FakeNode } from "./fake-node.ts";
import { Indexer } from "../indexer.ts";
import type { Rpc } from "../chain.ts";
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
  | { on_call: { method: string; nth: number; steps: Recorded[]; by: Indexer | null } }
  | { settle: Indexer }
  | { step: Indexer };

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
  /** The indexer reading now, if any. */
  active: Indexer | null = null;
  /** The calls of each method since the read began, or since the last change made during a call. */
  readonly calls = new Map<string, number>();
  /** Steps below this index are not merged into (a change made during a call starts its own). */
  barrier = 0;
  /** What each indexer's scenario cannot hold. */
  readonly lost = new Map<Indexer, Set<string>>();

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
    const last = this.steps.length > this.barrier ? this.steps.at(-1) : undefined;
    if (last && "mine" in last) last.mine.push(transactions);
    else this.steps.push({ mine: [transactions] });
  }

  /** A call of `method` answered; `before` is the test's `beforeCall`: what it changes is an `on_call`. */
  call(method: string, before: (() => void) | null) {
    const nth = (this.calls.get(method) ?? 0) + 1;
    this.calls.set(method, nth);
    if (!before) return;
    const at = this.steps.length;
    this.barrier = at;
    before();
    this.barrier = this.steps.length;
    if (this.steps.length === at) return;
    this.steps.push({ on_call: { method, nth, steps: this.steps.splice(at), by: this.active } });
    this.barrier = this.steps.length;
    this.calls.clear();
  }

  /** Before an indexer reads: the node's last L1-accepted block and page limits, when they changed. */
  begin(node: FakeNode, indexer: Indexer) {
    if (node.l1Accepted !== this.l1) this.steps.push({ l1: (this.l1 = node.l1Accepted) });
    if (node.maxChunk !== this.maxChunk) this.steps.push({ max_chunk: (this.maxChunk = node.maxChunk) });
    if (node.maxSpan !== this.maxSpan) this.steps.push({ max_span: (this.maxSpan = node.maxSpan) });
    const lost = this.lost.get(indexer) ?? new Set<string>();
    if ((indexer.chain as unknown as { rpc: Rpc }).rpc !== node.rpc) lost.add("the test's RPC around the node's");
    if (node.tamper) lost.add("an answer the test rewrote (tamper)");
    if (node.pageRefusal.code !== 31 || node.pageRefusal.message !== "Requested page size is too big") {
      lost.add("a page refusal of another code or text");
    }
    if (lost.size > 0) this.lost.set(indexer, lost);
    this.calls.clear();
    this.active = indexer;
  }

  /** After an indexer's read: where it was driven. */
  end(kind: "settle" | "step", indexer: Indexer) {
    this.steps.push(kind === "settle" ? { settle: indexer } : { step: indexer });
    this.barrier = this.steps.length;
    this.active = null;
    write(this, indexer);
  }
}

/** The fake node of each indexer, once known: by its RPC, else the node that answered its reads. */
const nodeOf = new WeakMap<Indexer, FakeNode>();
const settling = new WeakSet<Indexer>();
let lastNode: FakeNode | null = null;

/** The node constructed last: the node of an indexer whose RPC is the test's own, until its reads say otherwise. */
export function constructed(node: FakeNode) {
  lastNode = node;
}

function nodeFor(indexer: Indexer, nodes: WeakMap<Rpc, FakeNode>): FakeNode | null {
  const known = nodeOf.get(indexer) ?? nodes.get((indexer.chain as unknown as { rpc: Rpc }).rpc) ?? lastNode;
  if (known) nodeOf.set(indexer, known);
  return known;
}

/** Runs `read` (a settle, or one step) of `indexer`, recorded on its node's history. */
export async function recorded<T>(
  kind: "settle" | "step",
  indexer: Indexer,
  nodes: WeakMap<Rpc, FakeNode>,
  read: () => Promise<T>,
): Promise<T> {
  const node = nodeFor(indexer, nodes);
  if (!node?.history || (kind === "step" && settling.has(indexer))) return read();
  if (kind === "settle") settling.add(indexer);
  node.history.begin(node, indexer);
  try {
    return await read();
  } finally {
    settling.delete(indexer);
    node.history.end(kind, indexer);
  }
}

/** Every call of `step` a test makes itself is recorded too (a `settle`'s own steps are its). */
export function recordSteps(nodes: WeakMap<Rpc, FakeNode>) {
  const step = Indexer.prototype.step;
  Indexer.prototype.step = function (this: Indexer) {
    return recorded("step", this, nodes, () => step.call(this));
  };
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

/**
 * The steps of `indexer`'s scenario: its own reads, and every change of the chain; a change made during another
 * indexer's read (or none) is a plain step there. Undefined when an event is not writable.
 */
function stepsOf(recorded: Recorded[], indexer: Indexer): unknown[] | undefined {
  const steps: unknown[] = [];
  for (const step of recorded) {
    if ("settle" in step) {
      if (step.settle === indexer) steps.push({ settle: true });
    } else if ("step" in step) {
      if (step.step === indexer) steps.push({ step: true });
    } else if ("on_call" in step) {
      const inner = stepsOf(step.on_call.steps, indexer);
      if (!inner) return undefined;
      if (step.on_call.by === indexer) steps.push({ on_call: { method: step.on_call.method, nth: step.on_call.nth, steps: inner } });
      else steps.push(...inner);
    } else if ("mine" in step) {
      const blocks = blocksOf(step.mine);
      if (!blocks) return undefined;
      steps.push({ mine: blocks });
    } else if ("reorg" in step) {
      const blocks = blocksOf(step.reorg.blocks);
      if (!blocks) return undefined;
      steps.push({ reorg: { ...step.reorg, blocks } });
    } else steps.push(step);
  }
  return steps;
}

/** Writes the scenario of `indexer` on the node of `history`. */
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
  const steps = stepsOf(history.steps, indexer);
  if (!steps) return;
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
  const lost = [...(history.lost.get(indexer) ?? [])];
  latest.set(`${name}\n${indexerNumber(test, indexer)}`, { test: name, options, steps, ...(lost.length > 0 ? { lost } : {}) });
  // The file's scenarios, each once, in the order their tests first gave them.
  const unique = new Map<string, { tests: string[]; lost?: string[]; options: unknown; steps: unknown[] }>();
  for (const { test: by, lost: gone, options: opts, steps: st } of latest.values()) {
    const key = JSON.stringify([opts, st, gone ?? []]);
    const found = unique.get(key);
    if (found) {
      if (!found.tests.includes(by)) found.tests.push(by);
    } else unique.set(key, { tests: [by], ...(gone ? { lost: gone } : {}), options: opts, steps: st });
  }
  const lines = [...unique.values()].map((scenario) => JSON.stringify(scenario));
  mkdirSync(DIR, { recursive: true });
  writeFileSync(`${DIR}${file}.json`, `[\n${lines.join(",\n")}\n]\n`);
}

/** The last scenario of each indexer of this test file (one worker runs a file's tests, in order). */
const latest = new Map<string, { test: string; lost?: string[]; options: unknown; steps: unknown[] }>();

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
