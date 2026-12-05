/**
 * The guilds on a local starknet-devnet 0.10 (#1230 part 1b): `scripts/deploy.sh devnet` deploys the working tree; `Guild` is
 * not in it yet, so this test declares and deploys it from the same release build (`contracts/target/release`), wires it to
 * `Account` for the levels, and names it in the deployment file the Rust indexer reads. Three players reach level 2 (100 XP
 * granted by the owner as a reporter); Alice creates an open guild, Bob and Carol join, Bob is promoted, demoted, promoted to
 * Officer and made leader, the settings change, Bob kicks Carol, Alice leaves, Bob disbands. After each step the indexer's
 * `/v1/guilds/1` must give `Guild.guild(1)` (its settings, creation time and counts by rank) and each player's
 * `/v1/players/{id}/guild` `Guild.membership` (guild, rank, joining time); the log ends with every step, in order.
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
import type { GuildAnswer, GuildLogAnswer, HeadAnswer, PlayerGuildAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_GUILD_PORT || 5080);
const API_PORT = 8797;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const NAME = "The Mill";
const EMBLEM = 0x04020103;
const felt = (text: string) => BigInt(`0x${Buffer.from(text).toString("hex")}`);

describe.skipIf(!enabled)("devnet guilds", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<string, { address: string; class_hash?: string }> };
  let owner: Player;
  let alice: Player;
  let bob: Player;
  let carol: Player;
  let guild: string;
  let indexer: ChildProcess | undefined;
  /** A write, in a block whose execution time is its header's: devnet 0.10 executes in the time the previous block closed
   * at (`get_block_timestamp`, which the contract stores) and stamps the header when the block is mined (which the indexer
   * reads). An empty block just after a second's tick, then the write, puts both in the same second. */
  const send = async (p: Player, entrypoint: string, calldata: (string | number | bigint)[] = [], to = guild) => {
    await new Promise((r) => setTimeout(r, 1_010 - (Date.now() % 1_000)));
    await rpc(node.url, "devnet_createBlock");
    return p.send({ contractAddress: to, entrypoint, calldata });
  };
  const get = async <T>(path: string): Promise<T | number> => {
    const response = await fetch(`http://127.0.0.1:${API_PORT}${path}`);
    return response.ok ? ((await response.json()) as T) : response.status;
  };
  /** A route once the indexer serves the node's tip. */
  const route = async <T>(path: string): Promise<T | number> => {
    const target = (await rpc(node.url, "starknet_blockNumber")) as number;
    const deadline = Date.now() + 60_000;
    for (;;) {
      const head = await get<HeadAnswer>("/v1/head").catch(() => undefined);
      if (typeof head === "object" && head.status === "ok" && head.head.number >= target) break;
      if (Date.now() > deadline) throw new Error(`the indexer did not reach block ${target}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
    return get<T>(path);
  };
  /** Guild 1's route against `Guild.guild(1)`, and each player's membership route against `Guild.membership`. */
  const same = async () => {
    const [live, ranks, joinType, minLevel, minCrowns, emblem, createdAt] = (await owner.call(guild, "guild", [1])).map(Number);
    const a = await route<GuildAnswer>("/v1/guilds/1");
    if (!live) expect(a).toBe(404);
    else {
      if (typeof a === "number") throw new Error(`/v1/guilds/1: ${a}`);
      expect(a.guild).toMatchObject({ join_type: joinType, min_level: minLevel, min_crowns: minCrowns, emblem, created_at: createdAt });
      // `ranks`: a byte of members for each rank under Leader, Recruit low; the leader is the one of rank 4.
      const counts = [0, 1, 2, 3].map((rank) => a.members.filter((m) => m.rank === rank).length);
      expect(counts).toEqual([0, 1, 2, 3].map((rank) => (ranks! >> (8 * rank)) & 0xff));
      expect(a.members.filter((m) => m.rank === 4).map((m) => m.player_id)).toEqual([a.guild.leader]);
      expect(a.guild.members).toBe(a.members.length);
    }
    for (const p of [alice, bob, carol]) {
      const [id, rank, , joinedAt] = (await owner.call(guild, "membership", [p.address])).map(Number);
      const m = (await route<PlayerGuildAnswer>(`/v1/players/${padded(p.address)}/guild`)) as PlayerGuildAnswer;
      expect(m.membership && { guild_id: m.membership.guild_id, rank: m.membership.rank, joined_at: m.membership.joined_at }).toEqual(
        id ? { guild_id: id, rank, joined_at: joinedAt } : null,
      );
    }
    return a;
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-guild-"));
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
    [owner, alice, bob, carol] = (await players(node.url, 4)) as [Player, Player, Player, Player];
    const read = (suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_Guild.${suffix}.json`), "utf8"));
    const made = await owner.account.declareAndDeploy({
      contract: read("contract_class"),
      casm: read("compiled_contract_class"),
      constructorCalldata: [owner.address],
    }, { tip: 0n });
    await new RpcProvider({ nodeUrl: node.url }).waitForTransaction(made.deploy.transaction_hash);
    guild = made.deploy.contract_address;
    deployment.contracts.Guild = { address: guild, class_hash: String(made.declare.class_hash) };
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    await send(owner, "set_account", [deployment.contracts.Account!.address]);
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

  test("a guild's life: the routes equal Guild.guild and Guild.membership after each step, and the log keeps every step", async () => {
    // Level 2 for each (a guild's creation and its minimum level ask it): 100 XP of an attack, granted by the owner.
    const account = deployment.contracts.Account!.address;
    await send(owner, "set_reporter", [owner.address, 1], account);
    for (const p of [alice, bob, carol]) await send(owner, "grant", [p.address, 100n + (3n << 40n)], account);
    expect(await same()).toBe(404);

    await send(alice, "create", [felt(NAME), EMBLEM, 1, 2, 0]);
    expect((await same()) as GuildAnswer).toMatchObject({ guild: { guild_id: 1, name: NAME, leader: padded(alice.address) } });
    await send(bob, "join", [1]);
    await send(carol, "join", [1]);
    await same();
    for (const step of ["promote", "promote", "demote", "promote", "promote"]) {
      await send(alice, step, [bob.address]);
      await same();
    }
    await send(alice, "update_settings", [EMBLEM, 2, 3, 0]);
    expect(((await same()) as GuildAnswer).guild).toMatchObject({ join_type: 2, min_level: 3 });
    await send(alice, "make_leader", [bob.address]);
    expect(((await same()) as GuildAnswer).guild.leader).toBe(padded(bob.address));
    await send(bob, "kick", [carol.address]);
    await same();
    await send(alice, "leave");
    await same();
    await send(bob, "disband", [felt(NAME)]);
    expect(await same()).toBe(404);

    const log = (await route<GuildLogAnswer>("/v1/guilds/1/log")) as GuildLogAnswer;
    expect(log.log.map((line) => line.kind)).toEqual([
      "created", "joined", "joined", "promoted", "promoted", "demoted", "promoted", "promoted", "settings", "leader", "kicked", "left",
      "disbanded",
    ]);
    expect(log.log.find((line) => line.kind === "kicked")).toMatchObject({ actor: padded(bob.address), target: padded(carol.address) });
  });
});
