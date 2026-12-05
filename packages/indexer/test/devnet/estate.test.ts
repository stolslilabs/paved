/**
 * The estate on a local starknet-devnet 0.10 (#1228 part 1): `scripts/deploy.sh devnet` deploys the working tree, one account
 * founds its village, gets level 2 (an attack's XP, granted by the owner as a reporter) and Cobbles (a pack), raises its Town
 * Hall and buys layout slot 2. The Rust indexer (`paved-services --role indexer`, test/rust/paths.ts) follows live; after
 * each step its `/v1/players/{id}/estate` must equal `Account.estate` (level, slots, bought, every counter of the inventory).
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type { HeadAnswer, PlayerEstateAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_ESTATE_PORT || 5077);
const API_PORT = 8794;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");

describe.skipIf(!enabled)("devnet estate", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<"Account" | "Challenge" | "Faucet", { address: string }> };
  let owner: Player;
  let alice: Player;
  let indexer: ChildProcess | undefined;
  const account = () => deployment.contracts.Account.address;
  const send = (p: Player, entrypoint: string, calldata: (string | number | bigint)[] = [], to = account()) =>
    p.send({ contractAddress: to, entrypoint, calldata });
  const get = async <T>(path: string): Promise<T> => {
    const response = await fetch(`http://127.0.0.1:${API_PORT}${path}`);
    if (!response.ok) throw new Error(`GET ${path}: ${response.status}`);
    return (await response.json()) as T;
  };
  /** The route once the indexer serves the node's tip. */
  const estate = async (): Promise<PlayerEstateAnswer> => {
    const target = (await rpc(node.url, "starknet_blockNumber")) as number;
    const deadline = Date.now() + 60_000;
    for (;;) {
      const head = await get<HeadAnswer>("/v1/head").catch(() => undefined);
      if (head?.status === "ok" && head.head.number >= target) break;
      if (Date.now() > deadline) throw new Error(`the indexer did not reach block ${target}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
    return get<PlayerEstateAnswer>(`/v1/players/${padded(alice.address)}/estate`);
  };
  /** `Account.estate`: level, slots, bought, then the inventory's pages, 20 counters of 12 bits each (`estate/inventory.cairo`). */
  const view = async () => {
    const [level, slots, bought, pages, ...felts] = await owner.call(account(), "estate", [alice.address]);
    const inventory: { plan: number; count: number }[] = [];
    felts.slice(0, Number(pages)).forEach((page, p) => {
      for (let field = 0; field < 20; field++) {
        const bit = BigInt(12 * (field % 10) + 128 * Math.floor(field / 10));
        const count = Number((page >> bit) & 0xfffn);
        if (count) inventory.push({ plan: p * 20 + field + 1, count });
      }
    });
    return { level: Number(level), slots: Number(slots), bought: Number(bought), inventory };
  };
  const same = async () => {
    const answer = await estate();
    expect({ level: answer.level, slots: answer.slots, bought: answer.bought, inventory: answer.inventory }).toEqual(await view());
    return answer;
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-estate-"));
    committed = readFileSync(COMMITTED, "utf8");
    node = await startNode(NODE_PORT, 42);
    let written: string | null = null;
    try {
      process.env.PAVED_DEPLOY_UNMERGED ??= "1"; // a pull request's sources
      written = writtenFile(deploy(node.url));
    } finally {
      writeFileSync(join(work, "devnet.json"), readFileSync(written ?? COMMITTED, "utf8"));
      writeFileSync(COMMITTED, committed);
    }
    deployment = JSON.parse(readFileSync(join(work, "devnet.json"), "utf8"));
    [owner, alice] = (await players(node.url, 2)) as [Player, Player];
    await send(alice, "mint", [alice.address, 100_000_000n, 0], deployment.contracts.Faucet.address);
    const log = openSync(join(work, "indexer.log"), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(API_PORT), "--deployment", join(work, "devnet.json")];
    indexer = spawn(BIN, [...flags, "--db", join(work, "a.db"), "--poll", "200", "--rate", "0", "--no-names"], {
      stdio: ["ignore", log, log],
    });
    closeSync(log);
  }, 3_000_000); // the deploy builds and declares every class

  afterAll(() => {
    indexer?.kill("SIGTERM");
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("a founding, an upgrade and a slot: the route equals Account.estate after each", async () => {
    expect(await same()).toMatchObject({ founded: null, level: 0, inventory: [] });

    await send(alice, "found");
    const founded = await same();
    expect(founded).toMatchObject({ level: 1, slots: 9, bought: 1 });
    expect(founded.founded?.starter).toBeLessThan(64);
    expect(founded.inventory.reduce((sum, row) => sum + row.count, 0)).toBe(8);

    // Level 2: 100 XP of an attack (source 3), granted by the owner as a reporter. Then 500 Cobbles: pack 3, no referrer.
    await send(owner, "set_reporter", [owner.address, 1]);
    await send(owner, "grant", [alice.address, 100n + (3n << 40n)]);
    const price = 40_000_000n;
    const [token] = await alice.call(deployment.contracts.Challenge.address, "entry_price");
    await send(alice, "approve", [account(), price, 0], `0x${token!.toString(16)}`);
    // min_out 1: a test node's pool, no price to protect.
    await send(alice, "buy_pack", [3, 0, 1, 0]);

    await send(alice, "upgrade_town_hall", [40]);
    expect(await same()).toMatchObject({ level: 2, slots: 11, bought: 1 });
    await send(alice, "buy_layout_slot", [2, 250]);
    const last = await same();
    expect(last).toMatchObject({ level: 2, slots: 11, bought: 5 });
    expect(last.inventory).toEqual(founded.inventory);
  });
});
