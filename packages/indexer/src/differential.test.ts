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
import { ACCOUNT, CHALLENGE, COLLECTION, ECONOMY, FakeNode, MISSIONS, unknownEvent, type FakeTransaction } from "./testing/fake-node.ts";
import { CONFIG, settle } from "./testing/setup.ts";
import type { Source } from "./events.ts";

const DIR = fileURLToPath(new URL("../../../services/crates/indexer/tests/differential/", import.meta.url));
const WRITE = process.env.PAVED_WRITE_DIFFERENTIAL === "1";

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
