/**
 * The village on a local starknet-devnet 0.10 (#1228 part 3c): `scripts/deploy.sh devnet` deploys the working tree; `Village`
 * is not in it yet, so this test declares and deploys it from the same release build (`contracts/target/release`), on the
 * `Account` deployed and the `Engine` class declared, and names it in the deployment file the Rust indexer reads. Alice
 * founds her village and saves her starter layout (`contracts/fixtures/village.json`, the case after the Town Hall's, as
 * `tests/village.cairo` does) into slot 0; she reaches level 2, raises her Town Hall and buys slot 2, saves the starter
 * there under 11 slots, makes slot 2 the active one, empties slot 0, and makes slot 0 active again. After each step the
 * indexer's `/v1/players/{id}/village` must give `Village.layout` of each slot (tiles, slots, score, the tiles packed as sent,
 * an empty slot absent) and the slot of `Village.active_layout`; each layout's block is its save's.
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { RpcProvider } from "starknet";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type { HeadAnswer, PlayerEstateAnswer, PlayerVillageAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_VILLAGE_PORT || 5081);
const API_PORT = 8798;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
/** Per case: `[slots, refusal, score, n, (plan, orientation, x, y) x n, inventory x 19]`, cells biased by 64. */
const CASES: number[][] = JSON.parse(readFileSync(resolve(ROOT, "contracts/fixtures/village.json"), "utf8")).cases;

/** `village/packing.cairo`'s `encode`: 25 bits a tile (plan, orientation at 8, x at 11, y at 18), nine a felt, five in the
 * low half then four in the high one. */
const encode = (tiles: number[][]) => {
  const felts: bigint[] = [];
  tiles.forEach(([plan, orientation, x, y], t) => {
    const at = t % 9;
    const bit = BigInt(at < 5 ? 25 * at : 128 + 25 * (at - 5));
    if (at === 0) felts.push(0n);
    felts[felts.length - 1]! |= BigInt(plan! | (orientation! << 8) | (x! << 11) | (y! << 18)) << bit;
  });
  return felts;
};

describe.skipIf(!enabled)("devnet village", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<string, { address: string; class_hash?: string }> };
  let owner: Player;
  let alice: Player;
  let village: string;
  let indexer: ChildProcess | undefined;
  const account = () => deployment.contracts.Account!.address;
  const send = (p: Player, entrypoint: string, calldata: (string | number | bigint)[] = [], to = village) =>
    p.send({ contractAddress: to, entrypoint, calldata });
  const get = async <T>(path: string): Promise<T> => {
    const response = await fetch(`http://127.0.0.1:${API_PORT}${path}`);
    if (!response.ok) throw new Error(`GET ${path}: ${response.status}`);
    return (await response.json()) as T;
  };
  /** A route once the indexer serves the node's tip. */
  const route = async <T>(path: string): Promise<T> => {
    const target = (await rpc(node.url, "starknet_blockNumber")) as number;
    const deadline = Date.now() + 60_000;
    for (;;) {
      const head = await get<HeadAnswer>("/v1/head").catch(() => undefined);
      if (head?.status === "ok" && head.head.number >= target) break;
      if (Date.now() > deadline) throw new Error(`the indexer did not reach block ${target}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
    return get<T>(path);
  };
  /** `Village.layout` (slot, tiles, slots, score, packed) as the route gives it: absent while `slots` is 0 (none saved). */
  const layout = (felts: bigint[]) => {
    const [slot, tiles, slots, score, length, ...packed] = felts.map(Number);
    return slots ? { slot, tiles, slots, score, packed: felts.slice(5, 5 + length!).map((f) => padded(`0x${f.toString(16)}`)) } : null;
  };
  /** The route against `Village.layout` of the 3 slots and `Village.active_layout`'s slot; `blocks`: each slot's save. */
  const same = async (blocks: Record<number, number>) => {
    const answer = await route<PlayerVillageAnswer>(`/v1/players/${padded(alice.address)}/village`);
    const views = await Promise.all([0, 1, 2].map((slot) => owner.call(village, "layout", [alice.address, slot])));
    const { slot: active } = layout(await owner.call(village, "active_layout", [alice.address])) ?? { slot: 0 };
    expect(answer.active).toBe(active);
    expect(answer.layouts.map(({ slot, tiles, slots, score, packed }) => ({ slot, tiles, slots, score, packed: packed.map(padded) })))
      .toEqual(views.map(layout).filter((l) => l !== null));
    expect(Object.fromEntries(answer.layouts.map((l) => [l.slot, l.block]))).toEqual(blocks);
    return answer;
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-village-"));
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
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const contract = (name: string) => ({ contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class") });
    const engine = await owner.account.declareIfNot(contract("Engine"), { tip: 0n });
    if (engine.transaction_hash) await new RpcProvider({ nodeUrl: node.url }).waitForTransaction(engine.transaction_hash);
    const made = await owner.account.declareAndDeploy({
      ...contract("Village"),
      constructorCalldata: [owner.address, account(), engine.class_hash],
    }, { tip: 0n });
    await new RpcProvider({ nodeUrl: node.url }).waitForTransaction(made.deploy.transaction_hash);
    village = made.deploy.contract_address;
    deployment.contracts.Village = { address: village, class_hash: String(made.declare.class_hash) };
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    await send(alice, "mint", [alice.address, 100_000_000n, 0], deployment.contracts.Faucet!.address);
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

  test("saves, a slot bought, activations: the route equals Village.layout and active_layout after each", async () => {
    expect(await same({})).toMatchObject({ active: 0, layouts: [] });

    await send(alice, "found", [], account());
    const { founded } = await route<PlayerEstateAnswer>(`/v1/players/${padded(alice.address)}/estate`);
    const [, , score, n, ...rest] = CASES[founded!.starter + 1]!;
    const tiles = Array.from({ length: n! }, (_, i) => rest.slice(4 * i, 4 * i + 4));
    const starter = encode(tiles);
    const first = await send(alice, "save_layout", [0, starter.length, ...starter]);
    const saved = await same({ 0: first.block_number });
    expect(saved.layouts).toMatchObject([{ slot: 0, tiles: 8, slots: 9, score }]);

    // Level 2: 100 XP of an attack, granted by the owner as a reporter; 500 Cobbles (pack 3); the Town Hall, then slot 2.
    await send(owner, "set_reporter", [owner.address, 1], account());
    await send(owner, "grant", [alice.address, 100n + (3n << 40n)], account());
    const [token] = await alice.call(deployment.contracts.Challenge!.address, "entry_price");
    await send(alice, "approve", [account(), 40_000_000n, 0], `0x${token!.toString(16)}`);
    await send(alice, "buy_pack", [3, 0, 1, 0], account()); // min_out 1: a test node's pool, no price to protect
    await send(alice, "upgrade_town_hall", [40], account());
    await send(alice, "buy_layout_slot", [2, 250], account());
    const second = await send(alice, "save_layout", [2, starter.length, ...starter]);
    const two = await same({ 0: first.block_number, 2: second.block_number });
    expect(two.layouts[1]).toMatchObject({ slot: 2, tiles: 8, slots: 11 });

    await send(alice, "activate_layout", [2]);
    expect(await same({ 0: first.block_number, 2: second.block_number })).toMatchObject({ active: 2 });
    const emptied = await send(alice, "save_layout", [0, 0]);
    const last = await same({ 0: emptied.block_number, 2: second.block_number });
    expect(last.layouts[0]).toMatchObject({ slot: 0, tiles: 0, slots: 11, score: 0, packed: [] });
    await send(alice, "activate_layout", [0]);
    expect(await same({ 0: emptied.block_number, 2: second.block_number })).toMatchObject({ active: 0 });
  });
});
