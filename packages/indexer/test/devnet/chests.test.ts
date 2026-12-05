/**
 * The chests on a local starknet-devnet 0.10 (#1228 part 2c): `scripts/deploy.sh devnet` deploys the working tree; the owner,
 * as a reporter, grants one account chests through `Account.grant` (the `Spoils` of a game over): three PvP chests, a fourth
 * dropped by the day's cap, Story chests up to a full queue and one dropped by it. The account then opens and claims two of
 * them (the devnet's MockVrfProvider draws). The Rust indexer (`paved-services --role indexer`, test/rust/paths.ts) follows
 * live; after each step its `/v1/players/{id}/chests` must equal `Account.chests` (today, opened, the queue, the open chest),
 * its `/cobbles` the purse's Cobbles (an opening may credit 10), and its `/estate` inventory `Account.estate`'s.
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type { HeadAnswer, PlayerChestsAnswer, PlayerCobblesAnswer, PlayerEstateAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_CHESTS_PORT || 5078);
const API_PORT = 8795;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const ATTACK = 3n; // `XP_ATTACK`: a PvP chest
const STORY = 2n; // `XP_STORY`: a Story chest

describe.skipIf(!enabled)("devnet chests", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<"Account" | "MockVrfProvider", { address: string }> };
  let owner: Player;
  let alice: Player;
  let indexer: ChildProcess | undefined;
  const account = () => deployment.contracts.Account.address;
  const send = (p: Player, entrypoint: string, calldata: (string | number | bigint)[] = []) =>
    p.send({ contractAddress: account(), entrypoint, calldata });
  const get = async <T>(path: string): Promise<T> => {
    const response = await fetch(`http://127.0.0.1:${API_PORT}${path}`);
    if (!response.ok) throw new Error(`GET ${path}: ${response.status}`);
    return (await response.json()) as T;
  };
  /** A route of alice's once the indexer serves the node's tip. */
  const route = async <T>(name: string): Promise<T> => {
    const target = (await rpc(node.url, "starknet_blockNumber")) as number;
    const deadline = Date.now() + 60_000;
    for (;;) {
      const head = await get<HeadAnswer>("/v1/head").catch(() => undefined);
      if (head?.status === "ok" && head.head.number >= target) break;
      if (Date.now() > deadline) throw new Error(`the indexer did not reach block ${target}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
    return get<T>(`/v1/players/${padded(alice.address)}/${name}`);
  };
  /** `Account.grant(alice, spoils)`: no XP, no Cobbles, a chest (`ports/spoils.cairo`: chest [32, 40), source [40, 48),
   * league [48, 56)). */
  const grant = (rank: bigint, source: bigint, league: bigint) =>
    send(owner, "grant", [alice.address, (rank << 32n) + (source << 40n) + (league << 48n)]);
  /** `Account.chests` (`chests/packing.cairo`): the queue (a byte per chest, the oldest low: rank [0, 2), league [2, 7),
   * origin [7]), its count, the day, today, then the open chest's rank, plans (a byte each), Cobbles, and the count opened. */
  const view = async () => {
    const [pending, count, , today, rank, plans, cobbles, opened] = await owner.call(account(), "chests", [alice.address]);
    const queue = Array.from({ length: Number(count) }, (_, i) => Number((pending! >> BigInt(8 * i)) & 0xffn)).map((b) => ({
      rank: b & 3,
      league: (b >> 2) & 0x1f,
      origin: b >> 7,
    }));
    const shown = Array.from({ length: Number(rank) }, (_, i) => Number((plans! >> BigInt(8 * i)) & 0xffn));
    return {
      today: Number(today),
      opened: Number(opened),
      pending: queue,
      open: rank ? { rank: Number(rank), plans: shown, cobbles: Number(cobbles) } : null,
    };
  };
  /** The chests route against `Account.chests`, and the Cobbles route against `Account.purse` (its first member). */
  const same = async (dropped: number) => {
    const a = await route<PlayerChestsAnswer>("chests");
    expect({
      today: a.today,
      opened: a.opened,
      pending: a.pending.map(({ rank, league, origin }) => ({ rank, league, origin })),
      open: a.open && { rank: a.open.rank, plans: a.open.plans, cobbles: a.open.cobbles },
    }).toEqual(await view());
    expect(a.dropped).toBe(dropped);
    const [cobbles] = await owner.call(account(), "purse", [alice.address]);
    expect((await route<PlayerCobblesAnswer>("cobbles")).cobbles).toBe(Number(cobbles));
    return a;
  };
  /** The estate route's inventory against `Account.estate`'s pages (20 counters of 12 bits each, `estate/inventory.cairo`). */
  const inventory = async () => {
    const [, , , pages, ...felts] = await owner.call(account(), "estate", [alice.address]);
    const counts: { plan: number; count: number }[] = [];
    felts.slice(0, Number(pages)).forEach((page, p) => {
      for (let field = 0; field < 20; field++) {
        const count = Number((page >> BigInt(12 * (field % 10) + 128 * Math.floor(field / 10))) & 0xfffn);
        if (count) counts.push({ plan: p * 20 + field + 1, count });
      }
    });
    expect((await route<PlayerEstateAnswer>("estate")).inventory).toEqual(counts);
    return counts;
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-chests-"));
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

  test("grants, drops, openings and claims: the route equals Account.chests after each", async () => {
    expect(await same(0)).toMatchObject({ today: 0, opened: 0, pending: [], open: null, dropped: 0 });
    await send(owner, "set_reporter", [owner.address, 1]);
    await send(owner, "set_vrf_provider", [deployment.contracts.MockVrfProvider.address]);

    // The day's three PvP chests, then a fourth dropped by the cap (reason 1); a Story chest is outside it.
    await grant(1n, ATTACK, 0n);
    await grant(2n, ATTACK, 10n);
    await grant(3n, ATTACK, 22n);
    expect(await same(0)).toMatchObject({ today: 3 });
    await grant(1n, ATTACK, 5n);
    await grant(3n, STORY, 30n); // the league stopped at 22
    expect((await same(1)).pending.at(-1)).toMatchObject({ rank: 3, league: 22, origin: 1 });
    // Story chests up to the queue's 8, then one dropped by the full queue (reason 2).
    for (const rank of [1n, 2n, 3n, 1n]) await grant(rank, STORY, 7n);
    expect((await same(1)).pending).toHaveLength(8);
    await grant(2n, STORY, 7n);
    expect((await same(2)).pending).toHaveLength(8);

    // The oldest opens (rank 1, one plan); its plan claimed. Then the next (rank 2), its second plan claimed.
    await send(alice, "open_chest");
    expect(await same(2)).toMatchObject({ opened: 1, open: { rank: 1, origin: 0 } });
    await send(alice, "claim_chest", [0]);
    expect(await same(2)).toMatchObject({ opened: 1, open: null });
    expect(await inventory()).toHaveLength(1);
    await send(alice, "open_chest");
    const second = await same(2);
    expect(second).toMatchObject({ opened: 2, open: { rank: 2, origin: 0 } });
    expect(second.pending).toHaveLength(6);
    await send(alice, "claim_chest", [1]);
    expect(await same(2)).toMatchObject({ opened: 2, open: null });
    expect((await inventory()).reduce((sum, row) => sum + row.count, 0)).toBe(2);
  });
});
