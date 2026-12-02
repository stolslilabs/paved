#!/usr/bin/env node
// Copied from Grim World, indexer/src/main.ts (https://github.com/bal7hazar/grimworld, commit e405340684e4202440a97a4073fcd2bc43ca49d7),
// Apache-2.0. Adapted for Paved: `run` and `rebuild` are kept; `--from`, `--hub` and `--market` are replaced by
// `--deployment <file>` (the addresses and `deployed_block` come from it), the options of the subscriptions are removed, and
// the chain id of the node is checked against the file's. This copy is maintained by the Paved repository.
//
// The indexer's process. packages/indexer/README.md has the options and their rules.
//
//   INDEXER_RPC_URL=<url> indexer run     --deployment <file> --db <file> [options]
//   INDEXER_RPC_URL=<url> indexer rebuild --deployment <file> --db <file> [options]
//
// `run` follows the node from the database's tip (a new database: from the deployment's `deployed_block`); `rebuild`
// empties the database, then runs from there. A database remembers the deployment it was built for; `run` on another one
// is refused, and `rebuild` is the way to follow a redeployed set of contracts.
// The RPC URL may carry a provider's key: it is never logged, not even when it is refused.
import { parseArgs } from "node:util";
import { Chain, DEFAULT_CONCURRENCY, httpRpc, parseRpcUrl, redact } from "./chain.ts";
import {
  DeploymentError,
  defaultRpcUrl,
  readDeployment,
} from "./deployment.ts";
import { Indexer, RANGE_SPAN, type Depth } from "./indexer.ts";
import { DEFAULT_NAMES_URL, NameResolver, cartridgeLookup, namesEnabled } from "./names.ts";
import { DEFAULT_BURST, DEFAULT_RATE } from "./ratelimit.ts";
import { DEFAULT_PORT, serve } from "./server.ts";
import { SchemaMismatch, Store, deploymentHash } from "./store.ts";
import { Throttle } from "./throttle.ts";

const USAGE =
  `usage: indexer run|rebuild --deployment <file> --db <file> [--port <n> (default ${DEFAULT_PORT}, 0: a free port)] [--host <h>] [--poll <ms>] [--depth <blocks>|l1] [--batch <n>] [--range <blocks> (default ${RANGE_SPAN}, 0: block by block)] [--concurrency <n> (default ${DEFAULT_CONCURRENCY}, 1: one block after the other)] [--recheck <blocks>] [--recheck-every <ms>] [--allow-origin <origin>]... [--rate <requests per second per address> (default ${DEFAULT_RATE}, 0: no limit)] [--burst <n> (default ${DEFAULT_BURST})] [--rpc <url>] [--no-names|--names (default: on for sepolia and mainnet, off otherwise)] [--names-url <url> (default ${DEFAULT_NAMES_URL})]`;

function log(message: string) {
  console.log(`[indexer ${new Date().toISOString()}] ${message}`);
}

function fail(message: string): never {
  console.error(message);
  console.error(USAGE);
  process.exit(2);
}

/** A whole number option, at least `min`. */
function integer(
  value: string | undefined,
  name: string,
  fallback: number | undefined,
  min = 0,
): number {
  if (value === undefined) {
    if (fallback === undefined) fail(`--${name} is required`);
    return fallback;
  }
  if (!/^\d{1,15}$/.test(value) || Number(value) < min) {
    fail(`--${name} must be a whole number of at least ${min}`);
  }
  return Number(value);
}

function parsed() {
  try {
    return parseArgs({
      allowPositionals: true,
      options: {
        deployment: { type: "string" },
        db: { type: "string" },
        port: { type: "string" },
        host: { type: "string" },
        poll: { type: "string" },
        depth: { type: "string" },
        batch: { type: "string" },
        range: { type: "string" },
        concurrency: { type: "string" },
        recheck: { type: "string" },
        "recheck-every": { type: "string" },
        "allow-origin": { type: "string", multiple: true },
        rate: { type: "string" },
        burst: { type: "string" },
        rpc: { type: "string" },
        "no-names": { type: "boolean" },
        names: { type: "boolean" },
        "names-url": { type: "string" },
      },
    });
  } catch (error) {
    return fail((error as Error).message);
  }
}
const { values, positionals } = parsed();

const command = positionals[0];
if (command !== "run" && command !== "rebuild") fail("run or rebuild?");
if (!values.deployment) fail("--deployment is required");
if (!values.db) fail("--db is required");
let deployment;
try {
  deployment = readDeployment(values.deployment);
} catch (error) {
  if (!(error instanceof DeploymentError)) throw error;
  fail(error.message);
}
const rpcUrl =
  values.rpc ?? process.env.INDEXER_RPC_URL ?? defaultRpcUrl(deployment);
if (!rpcUrl) fail("no RPC URL: INDEXER_RPC_URL or --rpc");
if (!parseRpcUrl(rpcUrl)) fail("the RPC URL is not an http(s) URL (not shown)");
const depth: Depth =
  values.depth === undefined || values.depth === "l1"
    ? "l1"
    : integer(values.depth, "depth", undefined, 1);
const config = {
  challenge: deployment.challenge,
  account: deployment.account,
  missions: deployment.missions,
  economy: deployment.economy,
  collection: deployment.collection,
  arena: deployment.arena,
  vault: deployment.vault,
  avatar: deployment.avatar,
  from: deployment.deployedBlock,
  chainId: deployment.chainId,
};
const batch = integer(values.batch, "batch", 100, 1);
const range = integer(values.range, "range", RANGE_SPAN);
const concurrency = integer(values.concurrency, "concurrency", DEFAULT_CONCURRENCY, 1);
const poll = integer(values.poll, "poll", 1000, 1);
const recheck = {
  depth: integer(values.recheck, "recheck", 10),
  everyMs: integer(values["recheck-every"], "recheck-every", 10_000, 1),
};
const rate = integer(values.rate, "rate", DEFAULT_RATE);
const burst = integer(values.burst, "burst", DEFAULT_BURST, 1);
for (const origin of values["allow-origin"] ?? []) {
  if (!URL.canParse(origin) || new URL(origin).origin !== origin)
    fail(`--allow-origin ${origin}: an origin, scheme://host[:port]`);
}

if (command === "rebuild") {
  // Checked before anything is dropped: a refused rebuild keeps the database. The same deployment started from another
  // block is refused; another deployment (a redeploy) is what a rebuild is for.
  const built = Store.peek(values.db);
  if (
    built.deployment === deploymentHash(config) &&
    built.from !== undefined &&
    built.from !== config.from
  ) {
    fail(
      `rebuild: this database was built from block ${built.from}, the contracts' deployment block; a rebuild starts there, not at ${config.from}`,
    );
  }
}
let store: Store;
try {
  // `rebuild` drops every table first, whatever the schema; `run` refuses another schema.
  store = new Store(values.db, { rebuild: command === "rebuild" });
} catch (error) {
  if (!(error instanceof SchemaMismatch)) throw error;
  console.error(error.message);
  process.exit(2);
}
if (command === "rebuild")
  log(`rebuild: the database is empty; following from block ${config.from}`);

const chain = new Chain(httpRpc(rpcUrl), config, new Throttle({ max: concurrency, log }));
let indexer: Indexer;
try {
  indexer = new Indexer({
    chain,
    store,
    config,
    depth,
    batch,
    range,
    concurrency,
    recheck,
    log,
  });
} catch (error) {
  console.error((error as Error).message);
  process.exit(2);
}

// Display names (N1): looked up in the background, cached in the database, off with --no-names. Never in the follow loop.
const namesOn = namesEnabled({ network: deployment.network, noNames: values["no-names"], names: values.names });
const namesUrl = values["names-url"] ?? DEFAULT_NAMES_URL;
if (namesOn && (!URL.canParse(namesUrl) || !/^https?:$/.test(new URL(namesUrl).protocol))) {
  fail("--names-url must be an http(s) URL");
}
const names = !namesOn
  ? undefined
  : new NameResolver({ store, lookup: cartridgeLookup({ url: namesUrl }), log });
names?.start();

const abort = new AbortController();
for (const signal of ["SIGTERM", "SIGINT"] as const) {
  process.on(signal, () => abort.abort());
}

// The node must be the deployment's chain: a file for one chain read from another would index nothing, or the wrong thing.
for (;;) {
  try {
    const found = await chain.chainId();
    if (found !== config.chainId) {
      console.error(
        `the node's chain id ${found} is not the deployment file's ${config.chainId}`,
      );
      process.exit(2);
    }
    break;
  } catch (error) {
    log(`waiting for the node: ${(error as Error).message}`);
    await new Promise((resolve) => setTimeout(resolve, poll));
    if (abort.signal.aborted) process.exit(0);
  }
}

const server = serve(indexer, {
  allowedOrigins: values["allow-origin"] ?? [],
  rateLimit: { rate, burst },
  names,
  info: {
    chainId: config.chainId,
    fromBlock: config.from,
    contracts: {
      challenge: config.challenge,
      account: config.account,
      missions: config.missions,
      economy: config.economy,
      collection: config.collection ?? null,
      // Appended only with an Arena: a client from before #647 reads no null it does not know.
      ...(config.arena === undefined ? {} : { arena: config.arena }),
      // The same with a Vault (D-31).
      ...(config.vault === undefined ? {} : { vault: config.vault }),
      // The same with an Avatar (PLAYER-RENAME).
      ...(config.avatar === undefined ? {} : { avatar: config.avatar }),
    },
  },
});
server.listen(
  integer(values.port, "port", DEFAULT_PORT),
  values.host ?? "127.0.0.1",
  () => {
    const address = server.address();
    const where =
      typeof address === "object" && address
        ? `http://${address.address}:${address.port}`
        : String(address);
    const tip = store.tip();
    log(
      `serving on ${where}, following ${redact(rpcUrl)} from block ${config.from}; stored tip ${tip ? `${tip.number} ${tip.hash}` : "none"}; depth ${depth}; ${depth === "l1" && range > 0 ? `catch-up by ranges of up to ${range} blocks below the L1-accepted block` : "block by block"}; ${concurrency} blocks read at once above it; rate limit ${rate > 0 ? `${rate}/s per address, burst ${burst}` : "off"}; names ${names ? `from ${new URL(namesUrl).origin}` : "off"}`,
    );
  },
);
await indexer.run(poll, abort.signal);
if (!abort.signal.aborted) {
  // Halted: keep answering `halted` until stopped.
  await new Promise<void>((resolve) =>
    abort.signal.addEventListener("abort", () => resolve()),
  );
}
names?.stop();
server.close();
server.closeAllConnections();
store.close();
log("stopped");
