// A scripted chain of services/crates/indexer/tests/differential/ (#1225), replayed through this indexer and its fake node:
// the differential test compares the tables it leaves, the golden answers of the read API (#1226) what the server answers.
// The Rust indexer replays the same files (services/crates/indexer/tests/common/mod.rs).
import { Chain } from "../chain.ts";
import type { Source } from "../events.ts";
import { Indexer, type Depth } from "../indexer.ts";
import { Store } from "../store.ts";
import { ACCOUNT, ARENA, AVATAR, CHALLENGE, COLLECTION, ECONOMY, FakeNode, MISSIONS, SETUP, VAULT, unknownEvent, type FakeTransaction } from "./fake-node.ts";
import { CONFIG, settle } from "./setup.ts";

/** An event: its name, or (an event no name gives, recorded from a test) its raw selector, null for none. */
type Event = { source: Source; name?: string; selector?: string | null; keys: string[]; data: string[] };
type Block = Event[][];
type Step =
  | { mine: Block[] }
  | { empty: number }
  | { interval: number }
  | { l1: number | null }
  | { reorg: { depth: number; blocks: Block[]; same_hash?: boolean } }
  | { time: number }
  | { max_chunk: number }
  | { max_span: number | null }
  | { settle: true };
export type Scenario = {
  about?: string;
  /** A recorded scenario's tests (testing/record.ts). */
  tests?: string[];
  options: {
    depth: number | "l1";
    range?: number;
    concurrency?: number;
    batch?: number;
    recheck?: number;
    /** The optional contracts deployed beside the five (none by default). */
    contracts?: ("arena" | "vault" | "avatar")[];
    /** A deployment from before #1182: one Setup is both Account and Missions. */
    setup?: boolean;
    /** false: a deployment without Collection (before E5b). */
    collection?: boolean;
    /** The first block indexed (default 1). */
    from?: number;
    /** The node's empty blocks before the steps (default 1). */
    start?: number;
  };
  steps: Step[];
};

const transactions = (block: Block): FakeTransaction[] =>
  block.map((transaction) =>
    transaction.map((event) =>
      event.name !== undefined
        ? unknownEvent(event.source, event.name, event.keys.map(BigInt), event.data.map(BigInt))
        : { source: event.source, keys: [...(event.selector ? [event.selector] : []), ...event.keys], data: event.data },
    ),
  );

/** The indexer after the scenario's steps, and its node. */
export async function replay(scenario: Scenario): Promise<{ indexer: Indexer; node: FakeNode }> {
  const node = new FakeNode(scenario.options.start ?? 1);
  const depth: Depth = scenario.options.depth;
  const optional = { arena: ARENA, vault: VAULT, avatar: AVATAR };
  const extra = Object.fromEntries((scenario.options.contracts ?? []).map((name) => [name, optional[name]]));
  const split = scenario.options.setup ? { account: SETUP, missions: SETUP } : { account: ACCOUNT, missions: MISSIONS };
  const collection = scenario.options.collection === false ? undefined : COLLECTION;
  const addresses = { challenge: CHALLENGE, ...split, economy: ECONOMY, collection, ...extra };
  const indexer = new Indexer({
    chain: new Chain(node.rpc, addresses),
    store: new Store(":memory:"),
    config: { ...CONFIG, ...addresses, from: scenario.options.from ?? CONFIG.from },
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
    else if ("time" in step) node.time = step.time;
    else if ("max_chunk" in step) node.maxChunk = step.max_chunk;
    else if ("max_span" in step) node.maxSpan = step.max_span;
    else if ("reorg" in step) node.reorg(step.reorg.depth, step.reorg.blocks.map(transactions), step.reorg.same_hash ?? false);
    else await settle(indexer);
  }
  return { indexer, node };
}
