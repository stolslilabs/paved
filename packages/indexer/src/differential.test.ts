// The differential test of the two indexers (#1225): each scenario of services/crates/indexer/tests/differential/ is a
// scripted chain (blocks mined, reorganised, the last L1-accepted block moved, the indexer settled in between), replayed
// here through this indexer and its fake node; the status, the served block and the dump of every table must equal the
// scenario's `.dump.json`. The Rust indexer replays the same scenarios through its own fake node and compares the same
// file (services/crates/indexer/tests/differential.rs), so both databases are equal table for table.
//
// `PAVED_WRITE_DIFFERENTIAL=1 bun run test --filter @paved/indexer -- differential` writes the dumps instead: a new
// scenario, or a change of this indexer that the Rust one follows in the same pull request.
import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, test } from "vitest";
import { Chain } from "./chain.ts";
import { Indexer, type Depth } from "./indexer.ts";
import { Store } from "./store.ts";
import { ACCOUNT, CHALLENGE, COLLECTION, ECONOMY, FakeNode, MISSIONS, ev, unknownEvent, type FakeEvent, type FakeTransaction } from "./testing/fake-node.ts";
import { CONFIG, settle } from "./testing/setup.ts";
import { DecodeError, decode, type Source } from "./events.ts";

const DIR = fileURLToPath(new URL("../../../services/crates/indexer/tests/differential/", import.meta.url));
const WRITE = process.env.PAVED_WRITE_DIFFERENTIAL === "1";
const VECTORS = `${DIR}vectors/decode.json`;

type Event = { source: Source; name: string; keys: string[]; data: string[] };
type Block = Event[][];
type Step =
  | { mine: Block[] }
  | { empty: number }
  | { interval: number }
  | { l1: number | null }
  | { reorg: { depth: number; blocks: Block[]; same_hash?: boolean } }
  | { settle: true };
type Scenario = {
  about: string;
  options: { depth: number | "l1"; range?: number; concurrency?: number; batch?: number; recheck?: number };
  steps: Step[];
};

const transactions = (block: Block): FakeTransaction[] =>
  block.map((transaction) =>
    transaction.map((event) => unknownEvent(event.source, event.name, event.keys.map(BigInt), event.data.map(BigInt))),
  );

async function replay(scenario: Scenario) {
  const node = new FakeNode();
  const depth: Depth = scenario.options.depth;
  const indexer = new Indexer({
    chain: new Chain(node.rpc, { challenge: CHALLENGE, account: ACCOUNT, missions: MISSIONS, economy: ECONOMY, collection: COLLECTION }),
    store: new Store(":memory:"),
    config: CONFIG,
    depth,
    range: scenario.options.range ?? 0,
    concurrency: scenario.options.concurrency ?? 1,
    batch: scenario.options.batch ?? 100,
    // Every step checks the window again: no clock in the outcome.
    recheck: { depth: scenario.options.recheck ?? 10, everyMs: 0 },
  });
  for (const step of scenario.steps) {
    if ("mine" in step) for (const block of step.mine) node.mine(...transactions(block));
    else if ("empty" in step) for (let i = 0; i < step.empty; i++) node.mine();
    else if ("interval" in step) node.interval = step.interval;
    else if ("l1" in step) node.l1Accepted = step.l1;
    else if ("reorg" in step) node.reorg(step.reorg.depth, step.reorg.blocks.map(transactions), step.reorg.same_hash ?? false);
    else await settle(indexer);
  }
  return { status: indexer.status, served: indexer.served?.number ?? null, tables: indexer.store.dump() };
}

const scenarios = readdirSync(DIR)
  .filter((file) => file.endsWith(".json") && !file.endsWith(".dump.json"))
  .sort();

describe("the differential scenarios (#1225)", () => {
  test("there are scenarios", () => {
    expect(scenarios.length).toBeGreaterThan(0);
  });

  for (const file of scenarios) {
    test(file, async () => {
      const scenario = JSON.parse(readFileSync(`${DIR}${file}`, "utf8")) as Scenario;
      const outcome = await replay(scenario);
      const dumpFile = `${DIR}${file.replace(/\.json$/, ".dump.json")}`;
      if (WRITE) writeFileSync(dumpFile, `${JSON.stringify(outcome, null, 1)}\n`);
      expect(outcome).toEqual(JSON.parse(readFileSync(dumpFile, "utf8")));
    });
  }
});

// The payload check (services/crates/indexer/src/decode.rs, tests/decode.rs): one event of each indexed name as the fake
// node's builders write it (a few names for Renamed's rules), and from each the vectors `mutations` derives: one member
// short or long, and each felt replaced by each of VALUES (small values for the fields' ranges, then a u64's and a u128's
// width). The fixture holds the samples, the values and this decoder's verdict of each vector in order, one letter: i
// indexed, s skipped, r refused. The Rust indexer derives the same vectors and must give the same verdicts.
const A = 0xa1n;
const SAMPLES: FakeEvent[] = [
  ev.spawned("challenge", 1, A),
  ev.over("challenge", 1, A, 50),
  ev.economySet(),
  ev.collectionSet(),
  ev.questDefined(3, { tasks: [[1, 5], [2, 7]], conditions: [4] }),
  ev.questProgressed(A, 1, 2),
  ev.questRetired(3),
  ev.achievementDefined(4, { tasks: [[3, 1]] }),
  ev.achievementProgressed(A, 3, 1),
  ev.achievementRetired(4),
  ev.questCobblesSet(3, 5),
  ev.achievementCobblesSet(4, 2),
  ev.cobblesClaimed(A, 1, 3, 20, 5, 5),
  ev.creditClaimed(A, 1, 20, 1),
  ev.creditSpent(A, 2, 0),
  ev.packSet(1, 100, 5_000_000n),
  ev.packBought(A, 1, 100, 5_000_000n, 0, 105),
  ev.skinPriced(2, 3, 60),
  ev.skinBought(A, 2, 3, 60, 45),
  ev.skinsActivated(A, 0x0302n),
  ev.cobblesSpent(A, 0x8888, 0x534b494en, 9, 87),
  ev.xpGained(A, 1, 10, 30, 1),
  ev.sold(A),
  ev.purchased(5, A),
  ev.recorded(5, 4000, true),
  ev.dayClosed(100),
  ev.settled(5, A),
  ev.minted(A, 7),
  ev.minted(A, 2n ** 32n + 5n),
  ev.attackOpened(A, 0xb2, 1),
  ev.attackFinished(A, 0xb2, 1, { score: 30, stars: 2, gained: 5, lost: 1 }),
  ev.attackSkipped(A, 0xb2, 2),
  ev.vaultClaimed(A, 10n ** 6n),
  ev.vaultCollected(A, 0xb2, 10n ** 6n),
  ev.renamed(A, "ada", 5, 1),
  ev.renamed(A, "Ada Lovelace-II", 5, 2),
  ev.renamed(A, "Δέλτα", 5, 1),
  ev.renamed(A, "Ада", 5, 1),
  ev.renamed(A, "ab", 5, 1),
  ev.renamed(A, "adaΔ", 5, 1),
  ev.renamed(A, "ada  b", 5, 1),
  ev.renamed(A, "ada😀", 5, 1),
  ev.renamed(A, "a".repeat(31), 5, 1),
  ev.built("challenge", 1),
];
const VALUES = [0n, 2n, 3n, 9n, 101n, 1n << 64n, 1n << 128n].map((v) => `0x${v.toString(16)}`);

function verdict(event: FakeEvent): "i" | "s" | "r" {
  try {
    return decode(event.source, event.keys, event.data) === null ? "s" : "i";
  } catch (error) {
    if (error instanceof DecodeError) return "r";
    throw error;
  }
}

/** The vectors of a sample, in order (tests/decode.rs's `mutations` is the same). */
function mutations(event: FakeEvent): FakeEvent[] {
  const out: FakeEvent[] = [event];
  if (event.data.length > 0) out.push({ ...event, data: event.data.slice(0, -1) });
  if (event.keys.length > 1) out.push({ ...event, keys: event.keys.slice(0, -1) });
  out.push({ ...event, data: [...event.data, "0x0"] }, { ...event, keys: [...event.keys, "0x0"] });
  for (const value of VALUES) {
    for (let i = 1; i < event.keys.length; i++) out.push({ ...event, keys: event.keys.map((k, j) => (j === i ? value : k)) });
    for (let i = 0; i < event.data.length; i++) out.push({ ...event, data: event.data.map((d, j) => (j === i ? value : d)) });
  }
  return out;
}

describe("the payload check's vectors (#1225)", () => {
  test("each vector keeps this decoder's verdict", () => {
    const fixture = {
      samples: SAMPLES.map(({ source, keys, data }) => ({ source, keys, data })),
      values: VALUES,
      verdicts: SAMPLES.flatMap(mutations).map(verdict).join(""),
    };
    if (WRITE) writeFileSync(VECTORS, `${JSON.stringify(fixture)}\n`);
    expect(fixture).toEqual(JSON.parse(readFileSync(VECTORS, "utf8")));
  });
});
