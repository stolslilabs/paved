/**
 * The attack v2 on a local starknet-devnet 0.10 (#1228 part 4c): `scripts/deploy.sh devnet` deploys the working tree;
 * `Village`, `Matchmaker` and `Arena` are not in it yet, so this test declares and deploys them from the same release build
 * (`contracts/target/release`), wired as `tests/arena.cairo` wires them (`Arena` an operator of `Matchmaker`, `Matchmaker` a
 * reporter of `Missions` and `Account`), and names the three in the deployment file the Rust indexer reads.
 * Alice attacks NPC villages: NPC 2, which has no Story level, is skipped; NPC 1, on Story level 1-1 (two tiles), is
 * attacked once to the end (a tile built, a tile discarded) and once surrendered after a discard. After each step the
 * indexer's `/v1/players/{id}/attack` must give `Arena.attack` (its game null while open), and
 * `/v1/players/{id}/attacks/{n}/moves` each move as sent, its plan the tile in hand (`Arena.queue`), its running score
 * `Arena.attack`'s after it, its block and time the transaction's; a skipped attack is a 404.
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
import type { AttackMove, AttackMovesAnswer, HeadAnswer, PlayerArenaAttackAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_ATTACK_PORT || 5082);
const API_PORT = 8799;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const CROWNS = 1000; // Alice's and the NPCs': one bucket of the pool
const OPEN = 1;

describe.skipIf(!enabled)("devnet attack", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<string, { address: string; class_hash?: string }> };
  let owner: Player;
  let alice: Player;
  let arena: string;
  let matchmaker: string;
  let story: string;
  let indexer: ChildProcess | undefined;
  /** The moves sent, by attack. */
  const sent = new Map<number, AttackMove[]>();
  const send = (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[] = []) =>
    p.send({ contractAddress: to, entrypoint, calldata });
  const get = async <T>(path: string): Promise<T | number> => {
    const response = await fetch(`http://127.0.0.1:${API_PORT}${path}`);
    if (response.status === 404) return 404;
    if (!response.ok) throw new Error(`GET ${path}: ${response.status}`);
    return (await response.json()) as T;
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
  /** `Arena.attack(alice)`: id, status, defender, npc, target, game, size, played, started_at, score, stars. */
  const view = async () => {
    const [id, status, defender, npc, target, game, size, played, startedAt, score, stars] = await owner.call(arena, "attack", [
      alice.address,
    ]);
    return {
      id: Number(id),
      status: Number(status),
      defender: padded(`0x${defender!.toString(16)}`),
      npc: npc === 1n,
      target: Number(target),
      game: Number(game),
      size: Number(size),
      played: Number(played),
      started_at: Number(startedAt),
      score: Number(score),
      stars: Number(stars),
    };
  };
  /** The attack route against `Arena.attack`, and the replay of each attack against the moves sent (404 when skipped). */
  const same = async () => {
    const contract = await view();
    const answer = (await route<PlayerArenaAttackAnswer>(`/v1/players/${padded(alice.address)}/attack`)) as PlayerArenaAttackAnswer;
    expect(answer.player_id).toBe(padded(alice.address));
    expect(answer.attack).toEqual(contract.id ? { ...contract, game: contract.status === OPEN ? null : contract.game } : null);
    for (let id = 1; id <= contract.id; id++) {
      const replay = await route<AttackMovesAnswer>(`/v1/players/${padded(alice.address)}/attacks/${id}/moves`);
      if (!sent.has(id)) {
        expect(replay).toBe(404);
        continue;
      }
      if (typeof replay === "number") throw new Error(`attack ${id}: ${replay}`);
      expect(replay.moves).toEqual(sent.get(id));
      expect(replay.defender).toBe(padded("0x1"));
      if (id === contract.id) expect(replay.game).toBe(contract.status === OPEN ? null : contract.game);
      else expect(replay.game).not.toBeNull();
    }
    return contract;
  };
  /** Alice draws NPC `npc` (the only one in the pool) and starts her attack on it. */
  const attack = async (npc: number) => {
    await send(alice, matchmaker, "search");
    const [opponent] = await owner.call(matchmaker, "current_match", [alice.address]);
    expect(opponent).toBe(BigInt(npc));
    await send(alice, arena, "start", [npc]);
    const started = await view();
    if (started.status === OPEN) sent.set(started.id, []);
    return started;
  };
  /** Plays the tile in hand: `moves` are tried in order, the first the engine takes is kept. */
  const play = async (moves: [discard: boolean, orientation: number, x: number, y: number][]) => {
    const { id } = await view();
    const [, plan] = await owner.call(arena, "queue", [alice.address]);
    for (const [discard, orientation, x, y] of moves) {
      let receipt: Receipt;
      try {
        receipt = await send(alice, arena, "play", [discard ? 1 : 0, orientation, x, y]);
      } catch {
        continue; // not a fit: refused at the fee estimate, nothing sent
      }
      const { timestamp } = await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: receipt.block_number } });
      const moves = sent.get(id)!;
      const { score } = await view();
      moves.push({ index: moves.length, plan: Number(plan), discard, orientation, x, y, score, block: receipt.block_number, time: timestamp });
      return;
    }
    throw new Error(`no move of ${JSON.stringify(moves)} was taken`);
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-attack-"));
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
    const { Account: account, Missions: missions, MockVrfProvider: provider, Story } = deployment.contracts;
    story = Story!.address;
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const contract = (name: string) => ({ contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class") });
    const wait = (hash: string) => new RpcProvider({ nodeUrl: node.url }).waitForTransaction(hash);
    const engine = await owner.account.declareIfNot(contract("Engine"), { tip: 0n });
    if (engine.transaction_hash) await wait(engine.transaction_hash);
    const made = async (name: string, constructorCalldata: (string | bigint)[]) => {
      const done = await owner.account.declareAndDeploy({ ...contract(name), constructorCalldata }, { tip: 0n });
      await wait(done.deploy.transaction_hash);
      deployment.contracts[name] = { address: done.deploy.contract_address, class_hash: String(done.declare.class_hash) };
      return done.deploy.contract_address;
    };
    const village = await made("Village", [owner.address, account!.address, engine.class_hash]);
    matchmaker = await made("Matchmaker", [owner.address, missions!.address, account!.address, provider!.address]);
    arena = await made("Arena", [owner.address, matchmaker, village, story, provider!.address, engine.class_hash]);
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    await send(owner, matchmaker, "set_operator", [owner.address, 1]);
    await send(owner, matchmaker, "set_operator", [arena, 1]);
    await send(owner, missions!.address, "set_reporter", [matchmaker, 1]);
    await send(owner, account!.address, "set_reporter", [matchmaker, 1]);
    await send(owner, account!.address, "set_spender", [matchmaker, 1]);
    await send(owner, matchmaker, "join", [alice.address]);
    await send(owner, matchmaker, "set_crowns", [alice.address, CROWNS]);
    await send(owner, arena, "set_npc_level", [1, 1, 1]); // NPC 1 on Story level 1-1; NPC 2 has none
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

  test("a skip, an attack played to its end, a surrender: the routes equal Arena.attack and the moves sent after each", async () => {
    expect(await same()).toMatchObject({ id: 0 });

    await send(owner, matchmaker, "set_npc", [2, CROWNS]);
    expect(await attack(2)).toMatchObject({ id: 1, status: 4, npc: true });
    expect(await same()).toMatchObject({ id: 1, status: 4 });

    await send(owner, matchmaker, "remove_npc", [2]);
    await send(owner, matchmaker, "set_npc", [1, CROWNS]);
    expect(await attack(1)).toMatchObject({ id: 2, status: OPEN, size: 2 });
    expect(await same()).toMatchObject({ played: 0 });
    // A build next to the starter (Story level 1-1's): each side, each orientation, until the engine takes one.
    const level = await owner.call(story, "level", [1, 1]);
    const [x, y] = level.slice(Number(level[0]) + 3, Number(level[0]) + 5).map(Number) as [number, number];
    const builds = [[x, y + 1], [x + 1, y], [x, y - 1], [x - 1, y]].flatMap(([cx, cy]) =>
      [1, 2, 3, 4].map((o): [boolean, number, number, number] => [false, o, cx!, cy!])
    );
    await play(builds);
    expect(await same()).toMatchObject({ status: OPEN, played: 1 });
    await play([[true, 0, 0, 0]]);
    expect(await same()).toMatchObject({ id: 2, status: 2, played: 2 });

    expect(await attack(1)).toMatchObject({ id: 3, status: OPEN });
    await play([[true, 0, 0, 0]]);
    expect(await same()).toMatchObject({ status: OPEN, played: 1 });
    await send(alice, arena, "surrender");
    expect(await same()).toMatchObject({ id: 3, status: 3, played: 1, stars: 0 });
    expect(sent.get(2)![0]).toMatchObject({ discard: false });
  });
});
