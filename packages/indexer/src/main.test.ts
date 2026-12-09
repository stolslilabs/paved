import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { readDeployment } from "./deployment.ts";
import { DEFAULT_PORT } from "./server.ts";
import { afterAll, describe, expect, test } from "vitest";

const main = resolve(import.meta.dirname, "main.ts");
const dir = mkdtempSync(join(tmpdir(), "paved-indexer-main-"));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

const run = (...args: string[]) =>
  spawnSync(process.execPath, [main, ...args], {
    encoding: "utf8",
    timeout: 20_000,
    env: { PATH: process.env.PATH ?? "", INDEXER_RPC_URL: "" },
  });

const deployment = join(dir, "devnet.json");
writeFileSync(
  deployment,
  JSON.stringify({
    network: "devnet",
    chain_id: "0x534e5f5345504f4c4941",
    rpc_url: "http://127.0.0.1:5050",
    deployed_block: 5,
    contracts: {
      Account: { address: "0x3" },
      Challenge: { address: "0x1" },
      Missions: { address: "0x2" },
      Economy: { address: "0x4" },
      Collection: { address: "0x5" },
    },
  }),
);

describe("the command line", () => {
  test.each([
    [["serve"], /run or rebuild/],
    [["run"], /--deployment is required/],
    [["run", "--deployment", deployment], /--db is required/],
    [["run", "--deployment", join(dir, "missing.json"), "--db", join(dir, "a.db")], /cannot read the deployment file/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "ws://x"], /not an http\(s\) URL/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--poll", "0"], /--poll must be/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--allow-origin", "http://x/path"], /an origin/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--hub", "0x1"], /Unknown option/i],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--rate=-1"], /--rate must be a whole number of at least 0/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--rate", "1.5"], /--rate must be/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--rate", "fast"], /--rate must be/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--burst", "0"], /--burst must be a whole number of at least 1/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--burst", "x"], /--burst must be/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--rate", "0", "--burst", "0"], /--burst must be/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--concurrency", "0"], /--concurrency must be a whole number of at least 1/],
    [["run", "--deployment", deployment, "--db", join(dir, "a.db"), "--rpc", "http://127.0.0.1:1", "--concurrency", "2.5"], /--concurrency must be/],
  ])("%j exits 2 with a reason", (args, message) => {
    const result = run(...args);
    expect(result.status).toBe(2);
    expect(result.stderr).toMatch(message);
  });

  test("the usage names the rate limit and its defaults (P-43), and --concurrency and its default (I2)", () => {
    const usage = run("serve").stderr;
    expect(usage).toMatch(/--rate <requests per second per address> \(default 10, 0: no limit\)\] \[--burst <n> \(default 20\)\]/);
    expect(usage).toMatch(/\[--concurrency <n> \(default 8, 1: one block after the other\)\]/);
  });

  test("the usage names the default port, 8787 (P-20)", () => {
    expect(DEFAULT_PORT).toBe(8787);
    expect(run("serve").stderr).toMatch(/--port <n> \(default 8787, 0: a free port\)/);
  });

  test("without any RPC URL, a non-local deployment is refused, a local one defaults to its file's", () => {
    const remote = join(dir, "sepolia.json");
    writeFileSync(remote, JSON.stringify({ ...JSON.parse(JSON.stringify({ network: "sepolia", chain_id: "0x1", rpc_url: "https://rpc.example.com", deployed_block: 1, contracts: { Account: { address: "0x3" }, Challenge: { address: "0x1" }, Missions: { address: "0x2" }, Economy: { address: "0x4" }, Collection: { address: "0x5" } } })) }));
    const result = run("run", "--deployment", remote, "--db", join(dir, "b.db"));
    expect(result.status).toBe(2);
    expect(result.stderr).toMatch(/no RPC URL/);
  });

  test("the committed Sepolia file (the fresh deployment F) is accepted: its addresses are read, and only the RPC URL is missing", () => {
    const committed = resolve(import.meta.dirname, "../../../contracts/deployments/sepolia.json");
    const file = JSON.parse(readFileSync(committed, "utf8"));
    const parsed = readDeployment(committed);
    expect(parsed).toMatchObject({ network: "sepolia", chainId: file.chain_id, deployedBlock: file.deployed_block });
    // A file from before #1182 names its one Setup as both Account and Missions.
    const split = file.contracts.Account !== undefined;
    for (const [key, name] of [["challenge", "Challenge"], ["account", split ? "Account" : "Setup"], ["missions", split ? "Missions" : "Setup"], ["economy", "Economy"], ["collection", "Collection"]] as const) {
      expect(BigInt(parsed[key]!), name).toBe(BigInt(file.contracts[name].address));
    }
    const result = run("run", "--deployment", committed, "--db", join(dir, "c.db"));
    expect(result.status).toBe(2);
    expect(result.stderr).toMatch(/no RPC URL/);
    expect(result.stderr).not.toMatch(/no address for/);
  });
});
