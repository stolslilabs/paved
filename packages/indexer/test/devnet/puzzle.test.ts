/**
 * Trial and the Puzzle on a local starknet-devnet 0.10 (#1229 part 1c): `scripts/deploy.sh devnet` deploys the working tree;
 * `Trial` is not in it yet, so this test declares and deploys it from the same release build (`contracts/target/release`)
 * on the `Engine` class, wired as `tests/trial.cairo` wires it (the devnet's MockVrfProvider, the `Account` of the prizes,
 * which takes `Trial` as a reporter), and names it in the deployment file the Rust indexer reads. On one day Alice, Bob and
 * Carol play the day's Puzzle (Alice twice), Carol's last game ends after the day (late, not recorded); the day's first
 * claims its prize, a loser's claim is refused, the claim's block is replaced and the claim sent again. After each step the
 * indexer's `/v1/trial/games/{id}`, `/v1/puzzle/standing`, `/v1/puzzle/games/{id}`, `/v1/players/{id}/puzzle/prizes` and
 * `/v1/players/{id}/trial/prizes` must equal what `Trial.game`, `deck_seed`, `best` and `leader` and the receipts'
 * `PuzzleRecorded` and `PuzzlePrizeClaimed` give. Then a second indexer that keeps one block of history rebuilds from the
 * chain: the ended day keeps its final ranking (the same standing and prizes), its other games are gone.
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { hash, RpcProvider } from "starknet";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type {
  HeadAnswer,
  PlayerPuzzlePrizesAnswer,
  PlayerTrialPrizesAnswer,
  PuzzleEntry,
  PuzzleResultAnswer,
  PuzzleStandingAnswer,
  TrialGameAnswer,
} from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, Game, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_PUZZLE_PORT || 5085);
const API = [8812, 8813] as const;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const DAY = 86_400;
const PUZZLE = 1;
const RECORDED = BigInt(hash.getSelectorFromName("PuzzleRecorded"));
const CLAIMED = BigInt(hash.getSelectorFromName("PuzzlePrizeClaimed"));

/** A `PuzzleRecorded` of a receipt. */
interface Record {
  day: number;
  player: string;
  game: number;
  score: number;
  time: number;
  order: number;
  best: boolean;
  leader: boolean;
}

describe.skipIf(!enabled)("devnet trial and puzzle", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let owner: Player;
  let people: Player[];
  let trial: string;
  let day: number;
  const indexers: ChildProcess[] = [];
  const records: Record[] = [];
  const claims: { player: string; day: number; cobbles: number; block: number; time: number }[] = [];
  /** Every game started, in order: its id, its player, the times of its start's and its end's blocks. */
  const games: { id: number; player: Player; started: number; ended?: number }[] = [];
  /** The largest gap seen between a start's block time and the time it read (`Trial.game`'s `start_time`). */
  let skew = 0;
  const timeOf = async (block: number) =>
    ((await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: block } })) as { timestamp: number }).timestamp;
  /** Sends as `p` to `Trial` and keeps the receipt's records and claims. */
  const send = async (p: Player, entrypoint: string, calldata: (string | number | bigint)[]) => {
    const receipt: Receipt = await p.send({ contractAddress: trial, entrypoint, calldata });
    for (const e of receipt.events.filter((e) => BigInt(e.from_address) === BigInt(trial))) {
      const [selector, key] = e.keys.map(BigInt);
      const d = e.data.map(Number);
      if (selector === RECORDED) {
        const [game, score, time, order, best, leader] = d as [number, number, number, number, number, number];
        records.push({ day: Number(key), player: padded(e.keys[2]!), game, score, time, order, best: best === 1, leader: leader === 1 });
      } else if (selector === CLAIMED) {
        claims.push({ player: padded(e.keys[1]!), day: d[0]!, cobbles: d[1]!, block: receipt.block_number, time: await timeOf(receipt.block_number) });
      }
    }
    return receipt;
  };
  const get = async <T>(port: number, path: string): Promise<T | number> => {
    const response = await fetch(`http://127.0.0.1:${port}${path}`);
    return response.ok ? ((await response.json()) as T) : response.status;
  };
  /** The indexer's head once it serves the node's tip (its number and its hash: a replaced block keeps its number). */
  const caught = async (port: number) => {
    const deadline = Date.now() + 120_000;
    for (;;) {
      const tip = await rpc(node.url, "starknet_blockHashAndNumber");
      const head = await get<HeadAnswer>(port, "/v1/head").catch(() => undefined);
      if (typeof head === "object" && head.status === "ok" && head.head.number === tip.block_number && BigInt(head.head.hash) === BigInt(tip.block_hash)) {
        return head;
      }
      if (Date.now() > deadline) throw new Error(`the indexer on ${port} did not reach block ${tip.block_number}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
  };
  const answer = <T>(value: T | number, what: string) => {
    if (typeof value === "number") throw new Error(`${what}: ${value}`);
    const { version: _, status: __, head: ___, behind: ____, ...rest } = value as T & HeadAnswer;
    return rest;
  };
  /** The day's ranking from the receipts, completion orders up to `bound`: each player's last best, by score, time, order. */
  const ranking = (bound = Number.MAX_SAFE_INTEGER) => {
    const last = new Map<string, Record>();
    for (const r of records) if (r.day === day && r.best && r.order <= bound) last.set(r.player, r);
    return [...last.values()].sort((a, b) => b.score - a.score || a.time - b.time || a.order - b.order);
  };
  const entries = (ranked: Record[]): PuzzleEntry[] => ranked.map((r, i) => ({ place: i + 1, player_id: r.player, name: null, score: r.score }));
  /** `Trial.game(id)`: the felts of `GameView` (id, player, mode, seed, score, over, ..., start_time 13). */
  const view = async (id: number) => {
    const g = await owner.call(trial, "game", [id]);
    return { player: padded(g[1]!), score: Number(g[4]), over: g[5] === 1n, start: Number(g[13]) };
  };
  /** `Trial.deck_seed` of the day's context: 0 (null on the route) until its first start. */
  const seed = async () => {
    const [felt] = await owner.call(trial, "deck_seed", [PUZZLE + day * 256]);
    return felt ? padded(felt) : null;
  };

  /** Every route of the day against the contract and the receipts, at the served block; the answers, without their head. */
  const same = async (port: number = API[0]) => {
    const head = await caught(port);
    const now = head.head.timestamp;
    const out: unknown[] = [];
    const ranked = ranking();
    // The contract's first place and each player's best are the ranking's.
    const [leader, score, time, order, claimed] = await owner.call(trial, "leader", [day]);
    expect(ranked[0] && [ranked[0].player, ranked[0].score, ranked[0].time, ranked[0].order]).toEqual(
      leader ? [padded(leader), Number(score), Number(time), Number(order)] : undefined,
    );
    for (const r of ranked) {
      expect((await owner.call(trial, "best", [day, r.player])).map(Number), `best of ${r.player}`).toEqual([r.score, r.time, r.order]);
    }
    for (const p of people) {
      const standing = answer(await get<PuzzleStandingAnswer>(port, `/v1/puzzle/standing?day=${day}&viewer=${padded(p.address)}`), "standing");
      const me = ranked.findIndex((r) => r.player === padded(p.address));
      expect(standing).toEqual({
        day,
        ends_at: (day + 1) * DAY,
        seed: await seed(),
        entries: entries(ranked),
        players: ranked.length,
        me: me < 0 ? null : { place: me + 1, score: ranked[me]!.score },
        next_offset: null,
      });
      out.push(standing);
      const won = now >= (day + 1) * DAY && ranked[0]?.player === padded(p.address);
      const prizes = answer(await get<PlayerPuzzlePrizesAnswer>(port, `/v1/players/${padded(p.address)}/puzzle/prizes`), "prizes");
      expect(prizes).toEqual({
        player_id: padded(p.address),
        prizes: won ? [{ day, score: ranked[0]!.score, players: ranked.length, top: entries(ranked.slice(0, 10)), claimed: claimed === 1n }] : [],
      });
      const paid = answer(await get<PlayerTrialPrizesAnswer>(port, `/v1/players/${padded(p.address)}/trial/prizes`), "trial prizes");
      const mine = claims.filter((c) => c.player === padded(p.address)).reverse();
      expect(paid.prizes).toEqual(mine.map(({ day, cobbles, block, time }) => ({ kind: PUZZLE, period: day, cobbles, block, time })));
      out.push(prizes, paid);
    }
    for (const { id, player, started, ended } of games) {
      const g = await view(id);
      // The routes give the blocks' times; the node's execution reads an earlier one (its block's, before it is mined).
      // A Trial game's `end_time` stays 0: its end is the receipt's block.
      expect(g.start).toBeLessThanOrEqual(started);
      skew = Math.max(skew, started - g.start);
      const record = records.find((r) => r.game === id);
      const game = answer(await get<TrialGameAnswer>(port, `/v1/trial/games/${id}`), `game ${id}`);
      expect(game).toEqual({
        game_id: id,
        player_id: padded(player.address),
        kind: PUZZLE,
        period: day,
        round: 0,
        deck_seed: await seed(),
        started_at: started,
        end: g.over ? { score: g.score, recorded: record !== undefined, ended_at: ended } : null,
      });
      expect(g.player).toBe(padded(player.address));
      if (record) expect(record.score).toBe(g.score);
      const result = await get<PuzzleResultAnswer>(port, `/v1/puzzle/games/${id}`);
      if (!g.over) {
        expect(result).toBe(404);
        continue;
      }
      // Before and after the game: the ranking up to the order before its record, and up to it (a late one: the day's).
      const place = (bound: number | undefined) => {
        const at = ranking(bound);
        const i = at.findIndex((r) => r.player === padded(player.address));
        return { best: i < 0 ? null : at[i]!.score, place: i < 0 ? null : i + 1, players: at.length };
      };
      const [was, is] = [place(record ? record.order - 1 : undefined), place(record?.order)];
      const effect = answer(result, `result ${id}`);
      expect(effect).toEqual({
        game_id: id,
        player_id: padded(player.address),
        day,
        score: g.score,
        best_before: was.best,
        best_after: is.best,
        place_before: was.place,
        place_after: is.place,
        players: is.players,
        late: record === undefined,
      });
      out.push(game, effect);
    }
    return out;
  };

  /** `p` starts today's Puzzle, builds up to `builds` tiles (the first legal placement each), and surrenders. */
  const play = async (p: Player, builds: number, end = true) => {
    const begun = await send(p, "start", [PUZZLE + day * 256]);
    const id = Number((await owner.call(trial, "open_game", [p.address]))[0]);
    games.push({ id, player: p, started: await timeOf(begun.block_number) });
    const game = new Game(p, trial, id);
    for (let i = 0; i < builds; i++) if (!(await game.build())) break;
    if (end) await surrender(p, id);
    return id;
  };
  const surrender = async (p: Player, id: number) => {
    const done = await send(p, "surrender", [id]);
    games.find((g) => g.id === id)!.ended = await timeOf(done.block_number);
  };

  const startIndexer = (name: string, port: number, extra: string[] = []) => {
    const log = openSync(join(work, `${name}.log`), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(port), "--deployment", join(work, "devnet.json")];
    indexers.push(spawn(BIN, [...flags, "--db", join(work, `${name}.db`), "--poll", "200", "--rate", "0", "--no-names", ...extra], { stdio: ["ignore", log, log] }));
    closeSync(log);
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-puzzle-"));
    committed = readFileSync(COMMITTED, "utf8");
    node = await startNode(NODE_PORT, 42, true); // archive: devnet_abortBlocks
    let written: string | null = null;
    try {
      process.env.PAVED_DEPLOY_UNMERGED ??= "1"; // a pull request's sources
      written = writtenFile(deploy(node.url));
    } finally {
      writeFileSync(join(work, "devnet.json"), readFileSync(written ?? COMMITTED, "utf8"));
      writeFileSync(COMMITTED, committed);
    }
    const deployment = JSON.parse(readFileSync(join(work, "devnet.json"), "utf8"));
    [owner, ...people] = (await players(node.url, 4)) as [Player, ...Player[]];
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const contract = (name: string) => ({ contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class") });
    const wait = (hash: string) => new RpcProvider({ nodeUrl: node.url }).waitForTransaction(hash);
    const engine = await owner.account.declareIfNot(contract("Engine"), { tip: 0n });
    if (engine.transaction_hash) await wait(engine.transaction_hash);
    const made = await owner.account.declareAndDeploy({ ...contract("Trial"), constructorCalldata: [owner.address, engine.class_hash] }, { tip: 0n });
    await wait(made.deploy.transaction_hash);
    trial = made.deploy.contract_address;
    deployment.contracts.Trial = { address: trial, class_hash: String(made.declare.class_hash) };
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    const account = deployment.contracts.Account.address;
    await send(owner, "set_vrf_provider", [deployment.contracts.MockVrfProvider.address]);
    await send(owner, "set_account", [account]);
    await owner.send({ contractAddress: account, entrypoint: "set_reporter", calldata: [trial, 1] });
    // Day `day` from a minute past its midnight: every game below starts and ends in it, but Carol's last.
    await rpc(node.url, "devnet_createBlock");
    const t = await timeOf((await rpc(node.url, "starknet_blockNumber")) as number);
    await rpc(node.url, "devnet_increaseTime", { time: DAY - (t % DAY) + 60 });
    await rpc(node.url, "devnet_createBlock");
    day = Math.floor((await timeOf((await rpc(node.url, "starknet_blockNumber")) as number)) / DAY);
    startIndexer("a", API[0]);
  }, 3_000_000); // the deploy builds and declares every class

  afterAll(() => {
    for (const indexer of indexers) indexer.kill("SIGTERM");
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("a day of games, a late one, a claim refused, a claim replaced: every route equals Trial and the receipts", async () => {
    const [alice, bob, carol] = people as [Player, Player, Player];
    await same(); // no game: an empty standing, no seed
    await play(alice, 1);
    await play(bob, 3);
    await same();
    await play(alice, 4); // her second try: a best or not, the contract's flag says
    const open = await play(carol, 2, false);
    await same(); // Carol's game open: no end, its result a 404
    await surrender(carol, open);
    const late = await play(carol, 1, false);
    expect(records.length).toBe(4);

    // The day ends: Carol's last game is late, no record; the day's first wins it.
    await rpc(node.url, "devnet_increaseTime", { time: DAY });
    await surrender(carol, late);
    expect(records.length).toBe(4);
    const results = await same();
    const winner = people.find((p) => padded(p.address) === ranking()[0]!.player)!;
    const loser = people.find((p) => p !== winner)!;
    await expect(send(loser, "claim", [1, day])).rejects.toThrow();
    const claim = await send(winner, "claim", [1, day]);
    await same();

    // The claim's block is replaced by an empty one, then the claim is sent again.
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: claim.block_number } });
    claims.splice(0, claims.length);
    await rpc(node.url, "devnet_createBlock");
    const unclaimed = await same();
    expect(unclaimed).toEqual(results);
    await send(winner, "claim", [1, day]);
    expect(claims).toHaveLength(1);
    await same();
  });

  test("an indexer keeping one block rebuilds the ended day's final ranking; its other games are gone", async () => {
    const followed = await same();
    const started = Date.now();
    startIndexer("b", API[1], ["--depth", "1"]);
    const head = await caught(API[1]);
    const catchUp = Date.now() - started;
    const kept = new Set([games[0]!.id, ...ranking().map((r) => r.game)]);
    for (const p of people) {
      for (const path of [`/v1/puzzle/standing?day=${day}&viewer=${padded(p.address)}`, `/v1/players/${padded(p.address)}/puzzle/prizes`, `/v1/players/${padded(p.address)}/trial/prizes`]) {
        expect(answer(await get(API[1], path), path)).toEqual(answer(await get(API[0], path), path));
      }
    }
    for (const { id } of games) {
      expect(await get(API[1], `/v1/puzzle/games/${id}`), `result ${id}`).toBe(404);
      const game = await get<TrialGameAnswer>(API[1], `/v1/trial/games/${id}`);
      if (kept.has(id)) expect(answer(game, `game ${id}`)).toEqual(answer(await get(API[0], `/v1/trial/games/${id}`), `game ${id}`));
      else expect(game, `game ${id}`).toBe(404);
    }
    console.log(
      `trial and puzzle on devnet: day ${day}, ${games.length} games, ${records.length} records, scores ` +
        `${JSON.stringify(records.map((r) => [r.order, r.score, r.best, r.leader]))}, winner's prize claimed at block ` +
        `${claims[0]!.block}; ${followed.length} answers equal; a second indexer (depth 1) reached block ${head.head.number} in ` +
        `${catchUp} ms and keeps ${kept.size} of ${games.length} games; start blocks' times up to ${skew} s after Trial.game's start_time`,
    );
  });
});
