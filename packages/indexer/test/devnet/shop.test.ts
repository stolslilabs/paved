/**
 * The daily shop on a local starknet-devnet 0.10 (#1228 part 2b-c): `scripts/deploy.sh devnet` deploys the working tree; two
 * accounts buy 500 Cobbles each (pack 3, paid from the faucet's token: a grant's Cobbles emit no event, so the indexer's
 * balance would not see them before a spend). Both buy offers of
 * the day's shop (`Account.buy_tile`), the same plan in the same slot; a second purchase of a slot is refused; the day ends
 * (`devnet_increaseTime`) and one buys from the next day's offers. The Rust indexer (`paved-services --role indexer`,
 * test/rust/paths.ts) follows live; after each step its `/v1/players/{id}/shop` must give the purse's shop field
 * (`Account.purse`: the bitmap of the day of the last purchase) and each purchase's plan and price as `Account.shop_offers` and
 * `contracts/fixtures/shop.json` give them, its `/cobbles` the purse's Cobbles, and its `/estate` inventory `Account.estate`'s.
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type { HeadAnswer, PlayerCobblesAnswer, PlayerEstateAnswer, PlayerShopAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_SHOP_PORT || 5079);
const API_PORT = 8796;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const DAY = 86_400;
const RULES: { prices: number[]; rarities: number[] } = JSON.parse(readFileSync(resolve(ROOT, "contracts/fixtures/shop.json"), "utf8"));
/** A base plan's price, by its rarity (`shop.json`, the rules the contract and the indexer share). */
const price = (plan: number) => RULES.prices[RULES.rarities[plan - 1]! - 1]!;

describe.skipIf(!enabled)("devnet shop", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<"Account" | "Challenge" | "Faucet", { address: string }> };
  let owner: Player;
  let alice: Player;
  let bob: Player;
  let indexer: ChildProcess | undefined;
  const account = () => deployment.contracts.Account.address;
  const send = (p: Player, entrypoint: string, calldata: (string | number | bigint)[] = [], to = account()) =>
    p.send({ contractAddress: to, entrypoint, calldata });
  const get = async <T>(path: string): Promise<T> => {
    const response = await fetch(`http://127.0.0.1:${API_PORT}${path}`);
    if (!response.ok) throw new Error(`GET ${path}: ${response.status}`);
    return (await response.json()) as T;
  };
  /** A route of `p`'s once the indexer serves the node's tip. */
  const route = async <T>(p: Player, path: string): Promise<T> => {
    const target = (await rpc(node.url, "starknet_blockNumber")) as number;
    const deadline = Date.now() + 60_000;
    for (;;) {
      const head = await get<HeadAnswer>("/v1/head").catch(() => undefined);
      if (head?.status === "ok" && head.head.number >= target) break;
      if (Date.now() > deadline) throw new Error(`the indexer did not reach block ${target}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
    return get<T>(`/v1/players/${padded(p.address)}/${path}`);
  };
  /** The day of the node's next block, moved a few minutes past midnight when the day ends within 10 minutes. */
  const today = async () => {
    const tip = async () => {
      await rpc(node.url, "devnet_createBlock");
      return ((await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: "latest" })) as { timestamp: number }).timestamp;
    };
    const t = await tip();
    if (DAY - (t % DAY) >= 600) return Math.floor(t / DAY);
    await rpc(node.url, "devnet_increaseTime", { time: DAY - (t % DAY) + 60 });
    return Math.floor((await tip()) / DAY);
  };
  /** `Account.shop_offers(day)`: the plans of the day's 3 offers, a byte each, slot 0 low. */
  const offers = async (day: number) => {
    const [packed] = await owner.call(account(), "shop_offers", [day]);
    return [0, 1, 2].map((slot) => Number((packed! >> BigInt(8 * slot)) & 0xffn));
  };
  const buy = (p: Player, day: number, slot: number, plan: number) => send(p, "buy_tile", [day, slot, price(plan)]);
  /** The shop route of `day` (today's when null) against `Account.purse`'s shop field (`shop/rules.cairo`: the day of the
   * last purchase times 8, plus that day's bitmap) when `day` is the purse's, and against `slots` (bought on `day`) and the
   * day's offers; the Cobbles route against the purse's Cobbles. */
  const same = async (p: Player, day: number, slots: number[], query: number | null = null) => {
    const a = await route<PlayerShopAnswer>(p, query === null ? "shop" : `shop?day=${query}`);
    const [cobbles, , , shop] = await owner.call(account(), "purse", [p.address]);
    const bitmap = slots.reduce((bits, slot) => bits | (1 << slot), 0);
    if (Number(shop! / 8n) === day) expect(a.bought).toBe(Number(shop! % 8n));
    const plans = await offers(day);
    expect({ day: a.day, bought: a.bought, purchases: a.purchases.map((b) => ({ slot: b.slot, plan: b.plan, price: b.price })) }).toEqual({
      day,
      bought: bitmap,
      purchases: [...slots].sort((x, y) => x - y).map((slot) => ({ slot, plan: plans[slot]!, price: price(plans[slot]!) })),
    });
    expect((await route<PlayerCobblesAnswer>(p, "cobbles")).cobbles).toBe(Number(cobbles));
    return a;
  };
  /** The estate route's inventory against `Account.estate`'s pages (20 counters of 12 bits each, `estate/inventory.cairo`). */
  const inventory = async (p: Player) => {
    const [, , , pages, ...felts] = await owner.call(account(), "estate", [p.address]);
    const counts: { plan: number; count: number }[] = [];
    felts.slice(0, Number(pages)).forEach((page, i) => {
      for (let field = 0; field < 20; field++) {
        const count = Number((page >> BigInt(12 * (field % 10) + 128 * Math.floor(field / 10))) & 0xfffn);
        if (count) counts.push({ plan: i * 20 + field + 1, count });
      }
    });
    expect((await route<PlayerEstateAnswer>(p, "estate")).inventory).toEqual(counts);
    return counts;
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-shop-"));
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
    [owner, alice, bob] = (await players(node.url, 3)) as [Player, Player, Player];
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

  test("purchases of two players over two days: the route equals Account.purse and Account.shop_offers after each", async () => {
    // 500 Cobbles each: pack 3, no referrer, min_out 1 (a test node's pool, no price to protect).
    const [token] = await owner.call(deployment.contracts.Challenge.address, "entry_price");
    for (const p of [alice, bob]) {
      await send(p, "mint", [p.address, 100_000_000n, 0], deployment.contracts.Faucet.address);
      await send(p, "approve", [account(), 40_000_000n, 0], `0x${token!.toString(16)}`);
      await send(p, "buy_pack", [3, 0, 1, 0]);
    }
    const day = await today();
    const plans = await offers(day);
    expect(await same(alice, day, [])).toMatchObject({ purchases: [] });

    // Alice buys slot 1, then slot 0; buying slot 1 again is refused and changes nothing.
    await buy(alice, day, 1, plans[1]!);
    await same(alice, day, [1]);
    await buy(alice, day, 0, plans[0]!);
    await same(alice, day, [0, 1]);
    await expect(buy(alice, day, 1, plans[1]!)).rejects.toThrow();
    await same(alice, day, [0, 1]);
    await inventory(alice);

    // Bob buys slot 1 the same day: the same plan as alice's.
    await buy(bob, day, 1, plans[1]!);
    expect((await same(bob, day, [1])).purchases[0]!.plan).toBe(plans[1]);
    await same(alice, day, [0, 1]);
    await inventory(bob);

    // The next day: alice buys slot 2 of its offers. The default day moves; the past day stays in the route's history
    // (the purse's field now holds the new day only).
    await rpc(node.url, "devnet_increaseTime", { time: DAY });
    const next = await today();
    expect(next).toBe(day + 1);
    const nextPlans = await offers(next);
    await buy(alice, next, 2, nextPlans[2]!);
    expect(await same(alice, next, [2])).toMatchObject({ day: next, bought: 4 });
    await same(alice, day, [0, 1], day);
    await same(bob, next, []);
    await same(bob, day, [1], day);
    expect((await inventory(alice)).reduce((sum, row) => sum + row.count, 0)).toBe(3);
  });
});
