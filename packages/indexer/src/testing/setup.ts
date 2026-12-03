// Copied from Grim World, indexer/src/testing/setup.ts (https://github.com/bal7hazar/grimworld, commit e405340684e4202440a97a4073fcd2bc43ca49d7),
// Apache-2.0. Adapted for Paved: Paved's contracts and Paved's configuration. This copy is maintained by the Paved
// repository.
//
// The indexer over the fake node, as the unit tests of the store, the queries and the server use it.
import { Chain } from "../chain.ts";
import { Indexer } from "../indexer.ts";
import { Halt, Store } from "../store.ts";
import { ARENA, AVATAR, CHAIN_ID, COLLECTION, CHALLENGE, ECONOMY, FakeNode, MISSIONS, ACCOUNT, SETUP, VAULT, nodes } from "./fake-node.ts";
import { RECORDING } from "./record.ts";
import type { Rpc } from "../chain.ts";

export const CONFIG = {
  challenge: CHALLENGE,
  account: ACCOUNT,
  missions: MISSIONS,
  economy: ECONOMY,
  collection: COLLECTION,
  from: 1,
  chainId: CHAIN_ID,
};

export function indexerOf(
  node: FakeNode,
  depth = 1000,
  recheck?: { depth: number; everyMs: number },
  afterServed?: ConstructorParameters<typeof Indexer>[0]["afterServed"],
  log?: (message: string) => void,
): Indexer {
  return new Indexer({
    recheck,
    afterServed,
    log,
    chain: new Chain(node.rpc, {
      challenge: CHALLENGE,
      account: ACCOUNT,
  missions: MISSIONS,
      economy: ECONOMY,
      collection: COLLECTION,
    }),
    store: new Store(":memory:"),
    config: CONFIG,
    depth,
  });
}

/** The same indexer for a deployment with an Arena (#643): its attacks are read. */
export function indexerWithArena(node: FakeNode): Indexer {
  const config = { ...CONFIG, arena: ARENA };
  return new Indexer({
    chain: new Chain(node.rpc, { challenge: CHALLENGE, account: ACCOUNT, missions: MISSIONS, economy: ECONOMY, collection: COLLECTION, arena: ARENA }),
    store: new Store(":memory:"),
    config,
    depth: 1000,
  });
}

/** The same indexer for a deployment with a Vault (D-31): its USDC claims are read. `range` > 0 catches up by range at depth l1. */
export function indexerWithVault(node: FakeNode, range = 0): Indexer {
  const config = { ...CONFIG, vault: VAULT };
  return new Indexer({
    chain: new Chain(node.rpc, { challenge: CHALLENGE, account: ACCOUNT, missions: MISSIONS, economy: ECONOMY, collection: COLLECTION, vault: VAULT }),
    store: new Store(":memory:"),
    config,
    depth: range > 0 ? "l1" : 1000,
    range,
  });
}

/** The same indexer for a deployment with an Avatar (PLAYER-RENAME): the names set on chain are read. */
export function indexerWithAvatar(node: FakeNode): Indexer {
  const config = { ...CONFIG, avatar: AVATAR };
  return new Indexer({
    chain: new Chain(node.rpc, { challenge: CHALLENGE, account: ACCOUNT, missions: MISSIONS, economy: ECONOMY, collection: COLLECTION, avatar: AVATAR }),
    store: new Store(":memory:"),
    config,
    depth: 1000,
  });
}

/**
 * The same indexer for a deployment from before #1182: its one Setup named as both Account and Missions, read once as
 * `setup`; its Avatar too (the skins were Setup's then).
 */
export function indexerBeforeSplit(node: FakeNode): Indexer {
  const config = { ...CONFIG, account: SETUP, missions: SETUP, avatar: AVATAR };
  return new Indexer({
    chain: new Chain(node.rpc, { challenge: CHALLENGE, account: SETUP, missions: SETUP, economy: ECONOMY, collection: COLLECTION, avatar: AVATAR }),
    store: new Store(":memory:"),
    config,
    depth: 1000,
  });
}

/** The same indexer for a deployment without a Collection (before E5b): its mints are not read. */
export function indexerWithoutCollection(node: FakeNode): Indexer {
  const config = { ...CONFIG, collection: undefined };
  return new Indexer({
    chain: new Chain(node.rpc, { challenge: CHALLENGE, account: ACCOUNT, missions: MISSIONS, economy: ECONOMY }),
    store: new Store(":memory:"),
    config,
    depth: 1000,
  });
}

/** Steps until idle or halted, as the process's loop does. */
export async function settle(subject: Indexer) {
  if (RECORDING) {
    // The scenario recorder: the node of this indexer's RPC, when it is a fake node's own.
    const rpc = (subject.chain as unknown as { rpc: Rpc }).rpc;
    const node = nodes.get(rpc);
    if (node?.history) node.history.settled(node, subject);
  }
  for (let i = 0; i < 1000; i++) {
    try {
      if (!(await subject.step())) return;
    } catch (error) {
      if (!(error instanceof Halt)) throw error;
      subject.halt(error.message);
      return;
    }
  }
  throw new Error("did not settle");
}
