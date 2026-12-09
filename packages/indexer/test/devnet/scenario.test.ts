/**
 * The whole path on a local starknet-devnet 0.10 (docs/architecture/indexer.md, "Devnet run and tests"): `scripts/deploy.sh
 * devnet` deploys the contracts on a seeded fresh node (its smoke buys a paid Challenge game and settles the
 * paid game two days later), three accounts buy and play complete Challenge games over two days and a keeper settles the first
 * day from the API's unsettled list, the indexer
 * (the real process, `src/main.ts`) follows live, is stopped and restarted mid-run, sees a replaced block, and a second
 * indexer rebuilt from the chain answers the same. Last, the whole chain is replayed in process block by block and by range
 * (an L1-accepted block simulated: devnet has none), each with 1 and 8 blocks read at once (I2), and the databases are
 * compared table by table. The API is compared with the contracts' own views (D-20: the leaderboard
 * is the indexer's own; no `tournament` view remains to compare it with).
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`): CI has no devnet. Needs `starknet-devnet` 0.10 (DEVNET_BIN, else the
 * asdf install), the toolchain of `scripts/deploy.sh`, and a built `contracts/` (the script builds it). Every process it
 * starts is stopped by its PID, and `contracts/deployments/devnet.json` is written back as it was.
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type {
  GameAnswer,
  HeadAnswer,
  LeaderboardAnswer,
  PlayerAnswer,
  PlayerGamesAnswer,
  TournamentAnswer,
} from "../../src/api.ts";
import { Chain, httpRpc } from "../../src/chain.ts";
import { readDeployment } from "../../src/deployment.ts";
import { padded } from "../../src/events.ts";
import { Indexer } from "../../src/indexer.ts";
import { Halt, Store } from "../../src/store.ts";
import { deploy, Game, type Node, type Player, players, ROOT, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_PORT || 5072);
const API = [8788, 8789];
const MAIN = resolve(import.meta.dirname, "../../src/main.ts");
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const DAY = 86400;

describe.skipIf(!enabled)("devnet scenario", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: {
    contracts: Record<"Challenge" | "Account" | "Missions" | "Economy" | "Faucet" | "PavedToken", { address: string }>;
  };
  let file: string;
  let alice: Player;
  let bo: Player;
  let cy: Player;
  const children = new Map<number, ChildProcess>();
  const api = (port: number) => async <T>(path: string): Promise<T> => {
    const response = await fetch(`http://127.0.0.1:${port}${path}`);
    // A 429 (the rate limit) or any error must fail here, not be recorded as an answer.
    if (!response.ok) throw new Error(`GET ${path} on ${port}: ${response.status}`);
    return (await response.json()) as T;
  };
  const get = api(API[0]!);

  const startIndexer = (command: "run" | "rebuild", port: number, db: string) => {
    const log = openSync(join(work, `indexer-${port}.log`), "a");
    const child = spawn(
      process.execPath,
      [MAIN, command, "--deployment", file, "--db", db, "--port", String(port), "--poll", "200", "--recheck-every", "500", "--rate", "0", "--no-names"],
      { stdio: ["ignore", log, log], env: { PATH: process.env.PATH ?? "" } },
    );
    closeSync(log);
    children.set(port, child);
    return child;
  };
  const stopIndexer = async (port: number) => {
    const child = children.get(port);
    if (!child || child.exitCode !== null) return;
    const exited = new Promise((resolve) => child.once("exit", resolve));
    child.kill("SIGTERM");
    await exited;
    children.delete(port);
  };
  const latest = async () => (await rpc(node.url, "starknet_blockNumber")) as number;
  const caught = async (port: number) => {
    const target = await latest();
    const deadline = Date.now() + 60_000;
    for (;;) {
      try {
        const head = await api(port)<HeadAnswer>("/v1/head");
        if (head.status === "ok" && head.head.number >= target && head.behind === 0) return head;
      } catch {
        // not listening yet
      }
      if (Date.now() > deadline) throw new Error(`indexer on ${port} did not reach block ${target}`);
      await new Promise((resolve) => setTimeout(resolve, 150));
    }
  };

  const send = (p: Player, address: string, entrypoint: string, calldata: (string | number | bigint)[] = []) =>
    p.send({ contractAddress: address, entrypoint, calldata });
  /** USDC from the devnet faucet (`Faucet.mint`): 100 USDC, enough for every stake the scenario buys. */
  const fund = (p: Player) => send(p, deployment.contracts.Faucet.address, "mint", [p.address, 100_000_000n, 0]);
  /** No registry since D-25 (E): a player is the wallet address, seen by the indexer from its first event. */
  const register = (p: Player) => fund(p);
  const u256 = (low: bigint, high: bigint) => low + (high << 128n);
  /** An ERC20 balance (`balance_of`, a u256). */
  const balance = async (p: Player, token: string) => {
    const [low, high] = await p.call(token, "balance_of", [p.address]);
    return u256(low!, high!);
  };
  /** A paid Challenge game (`spawn(stake, referrer, min_out)`): `stake` units approved, `min_out` 99 % of the pool's quote. */
  const spawn_ = async (p: Player, stake = 1, referrer = 0n): Promise<Game> => {
    const challenge = deployment.contracts.Challenge.address;
    const economy = deployment.contracts.Economy.address;
    const [token, low, high] = await p.call(challenge, "entry_price");
    const price = u256(low!, high!) * BigInt(stake);
    await send(p, `0x${token!.toString(16)}`, "approve", [challenge, price, 0]);
    // Quote: price (u256), burn_quote (u256), ...
    const quote = await p.call(economy, "quote", [stake]);
    const swap = await p.call(economy, "quote_swap", [quote[2]!, quote[3]!]);
    const minOut = (u256(swap[0]!, swap[1]!) * 99n) / 100n;
    const receipt = await send(p, challenge, "spawn", [stake, referrer, minOut & (2n ** 128n - 1n), minOut >> 128n]);
    const spawned = receipt.events.find((e) => BigInt(e.from_address) === BigInt(challenge) && e.keys.length === 3)!;
    // Lobby.spawn emits GameSpawned, then calls Economy.purchase, which emits Purchased: in this order in the receipt.
    const purchased = receipt.events.findIndex((e) => BigInt(e.from_address) === BigInt(economy));
    expect(purchased).toBeGreaterThan(receipt.events.indexOf(spawned));
    return new Game(p, challenge, Number(BigInt(spawned.keys[1]!)));
  };
  /** `Economy.terms(game_id)`: player, time, day, stake, reference, sigma, slope, cap, score, recorded, expired, settled, reward. */
  const terms = async (p: Player, id: number) => {
    const t = await p.call(deployment.contracts.Economy.address, "terms", [id]);
    return {
      day: Number(t[2]),
      stake: Number(t[3]),
      reference: t[4]!.toString(),
      score: Number(t[8]),
      recorded: t[9] === 1n,
      expired: t[10] === 1n,
      settled: t[11] === 1n,
      reward: t[12]!.toString(),
    };
  };
  /** `Economy.day(day)`: prior, sum (u128), weight, mean, closed. */
  const economyDay = async (p: Player, day: number) => {
    const d = await p.call(deployment.contracts.Economy.address, "day", [day]);
    return { prior: Number(d[0]), weight: Number(d[2]), mean: Number(d[3]), closed: d[4] === 1n };
  };
  const view = async (p: Player, id: number) => {
    const g = await p.call(deployment.contracts.Challenge.address, "game", [id]);
    return { score: Number(g[4]), over: g[5] === 1n, startTime: Number(g[13]), endTime: Number(g[14]), dayId: Number(g[15]) };
  };
  /**
   * Plays `moves` turns (a placement, or a discard when the tile fits nowhere), then gives up; `Infinity` plays the deck to its end. Since D-18 a structure scores when it
   * closes, with no character on it.
   */
  const play = async (g: Game, moves: number, p: Player) => {
    for (let i = 0; i < moves; i++) {
      // No legal placement for this tile (the deck has tiles that fit nowhere): discard it, as the contract allows.
      if (!(await g.build()) && !(await g.discard())) break;
      if (moves === Infinity && (await view(p, g.id)).over) return;
    }
    if (!(await view(p, g.id)).over) await send(p, deployment.contracts.Challenge.address, "surrender", [g.id]);
  };
  /** The API without what depends on the process (its head moves), for two indexers to compare. */
  const stable = async (port: number, paths: string[]) =>
    Promise.all(
      paths.map(async (path) => {
        const { head, behind: _behind, ...rest } = await api(port)<Record<string, unknown> & { head: unknown; behind: unknown }>(path);
        return { path, head, rest };
      }),
    );

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-"));
    committed = readFileSync(COMMITTED, "utf8");
    node = await startNode(NODE_PORT, 42, true);
    let written: string | null = null;
    try {
      written = writtenFile(deploy(node.url));
    } finally {
      file = join(work, "devnet.json");
      writeFileSync(file, readFileSync(written ?? COMMITTED, "utf8"));
      writeFileSync(COMMITTED, committed); // the repository's file, as it was
    }
    deployment = JSON.parse(readFileSync(file, "utf8"));
    const accounts = await players(node.url, 3);
    alice = accounts[0]!;
    bo = accounts[1]!;
    cy = accounts[2]!;
  });

  afterAll(async () => {
    for (const port of [...children.keys()]) await stopIndexer(port);
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("the indexer follows the deployment: the smoke's paid game, and its settlement are in the API", async () => {
    startIndexer("run", API[0]!, join(work, "a.db"));
    const head = await caught(API[0]!);
    expect(head.from_block).toBeGreaterThan(0);
    expect(head.chain_id).toBe("0x534e5f5345504f4c4941");
    expect(BigInt(head.contracts.challenge)).toBe(BigInt(deployment.contracts.Challenge.address));
    expect(BigInt(head.contracts.economy)).toBe(BigInt(deployment.contracts.Economy.address));
    expect(BigInt(head.contracts.account)).toBe(BigInt(deployment.contracts.Account.address));
    expect(BigInt(head.contracts.missions)).toBe(BigInt(deployment.contracts.Missions.address));
    const me = padded(alice.address);
    const smoke = await get<PlayerGamesAnswer>(`/v1/players/${me}/games?contract=challenge`);
    expect(smoke.games).toHaveLength(1);
    const paid = smoke.games[0]!;
    const chain = await terms(alice, paid.game_id);
    expect(paid).toMatchObject({ contract: "challenge", over: true });
    expect(paid.economy).toMatchObject({
      day: chain.day,
      stake: 1,
      price: "2000000",
      referrer: null,
      reference: chain.reference,
      recorded: true,
      expired: chain.expired,
      settled: true,
      reward: chain.reward,
    });
    expect(chain).toMatchObject({ stake: 1, recorded: true, settled: true });
    const player = await get<PlayerAnswer>(`/v1/players/${me}`);
    expect(player.player?.name).toBeNull(); // N1: the lookup is off (`--no-names`)
    expect(player.stats).toMatchObject({ paid_games: 1, settled_games: 1, rewards: chain.reward });
    expect(player.unsettled).toEqual([]);
    // The settlement closed the smoke's day: the indexer's close is the contract's.
    const day = await get<TournamentAnswer>(`/v1/tournaments/${chain.day}`);
    const view_ = await economyDay(alice, chain.day);
    expect(view_.closed).toBe(true);
    expect(day.economy).toMatchObject({
      games_purchased: 1,
      games_recorded: 1,
      games_settled: 1,
      unsettled: [],
      rewards: chain.reward,
      closed: true,
      mean: view_.mean,
      weight: view_.weight,
      prior: view_.prior,
    });
  });

  let day0 = 0;
  let late: Game;
  const played: { id: number; player: Player }[] = [];

  test("complete games of two players are ranked by the leaderboard rule", async () => {
    await register(bo);
    await register(cy);
    await fund(alice);
    // Bo's first game is bought at stake 10, referred by Cy: Cy gets 5 % of 20 USDC from the margin.
    const games: [Player, number, number, bigint][] = [
      [bo, Infinity, 10, BigInt(cy.address)],
      [bo, 3, 1, 0n],
      [cy, Infinity, 1, 0n],
      [cy, 0, 1, 0n],
    ];
    const cyBefore = await balance(cy, deployment.contracts.Faucet.address);
    for (const [p, moves, stake, referrer] of games) {
      const g = await spawn_(p, stake, referrer);
      await play(g, moves, p);
      played.push({ id: g.id, player: p });
    }
    late = await spawn_(cy); // left running across the end of the day
    // The day of these games: the smoke advanced the node's time past its own day.
    day0 = Math.floor(Number((await view(bo, played[0]!.id)).startTime) / DAY);
    await caught(API[0]!);

    for (const { id, player } of played) {
      const chain = await view(player, id);
      expect(chain.over).toBe(true);
      expect(chain.dayId).toBe(day0);
      const api_ = await get<{ game: { score: number; end_time: number; counted_day_id: number } }>(`/v1/games/challenge/${id}`);
      expect(api_.game).toMatchObject({ score: chain.score, end_time: chain.endTime, counted_day_id: day0 });
    }
    const referred = await get<GameAnswer>(`/v1/games/challenge/${played[0]!.id}`);
    expect(referred.game.economy).toMatchObject({ stake: 10, price: "20000000", referrer: padded(cy.address), referral: "1000000" });
    // Independent of the API and of Economy's views: Cy's USDC, less its three spawns at 2 USDC (two played, the late
    // one), plus the referral.
    expect(cyBefore - (await balance(cy, deployment.contracts.Faucet.address))).toBe(6_000_000n - 1_000_000n);
    const board = await get<LeaderboardAnswer>(`/v1/tournaments/${day0}/leaderboard`);
    // One row per player, best game; ranks are 1..n in score order.
    expect(board.entries.map((e) => e.rank)).toEqual(board.entries.map((_, i) => i + 1));
    expect(board.entries.map((e) => e.best_score)).toEqual([...board.entries.map((e) => e.best_score)].sort((x, y) => y - x));
    const bos = board.entries.find((e) => e.player_id === padded(bo.address))!;
    expect(bos).toMatchObject({ games_played: 2, games_finished: 2 });
    const cys = board.entries.find((e) => e.player_id === padded(cy.address));
    expect(cys).toMatchObject({ games_played: 3, games_finished: 2 }); // the running one counts as an entry only
  });

  test("a restart mid-run resumes from the stored tip; a game over after the day does not count", async () => {
    await stopIndexer(API[0]!);
    // While the indexer is down: the day ends, and the running game ends after it.
    await rpc(node.url, "devnet_increaseTime", { time: DAY });
    const lateOver = (await send(cy, deployment.contracts.Challenge.address, "surrender", [late.id])).events.filter(
      (e) => BigInt(e.from_address) === BigInt(deployment.contracts.Challenge.address) && e.keys.length === 4,
    );
    expect(lateOver).toHaveLength(1);
    expect(BigInt(lateOver[0]!.keys[3]!)).toBe(0n); // day_id 0: it did not count
    const next = await spawn_(alice);
    await play(next, 4, alice);
    played.push({ id: next.id, player: alice });
    await rpc(node.url, "devnet_createBlock"); // a block after the last game, so the head is not the game's block

    startIndexer("run", API[0]!, join(work, "a.db"));
    const head = await caught(API[0]!);
    const lateGame = await get<{ game: { counted_day_id: number; score: number } }>(`/v1/games/challenge/${late.id}`);
    expect(lateGame.game.counted_day_id).toBe(0);
    const board = await get<LeaderboardAnswer>(`/v1/tournaments/${day0}/leaderboard`);
    expect(board.entries.find((e) => e.player_id === padded(cy.address))).toMatchObject({ games_played: 3, games_finished: 2 });
    const day1 = Math.floor(Number((await view(alice, next.id)).startTime) / DAY);
    expect(day1).toBe(day0 + 1);
    expect((await get<LeaderboardAnswer>(`/v1/tournaments/${day1}/leaderboard`)).entries).toMatchObject([
      { player_id: padded(alice.address), games_played: 1, games_finished: 1 },
    ]);
  });

  test("a keeper settles the first day from the API's unsettled list; the rewards are the contract's", async () => {
    // Day 0's games all ended (or expired: the late one, recorded a day after its purchase); it settles from (day0 + 2) x 86400.
    await rpc(node.url, "devnet_increaseTime", { time: DAY });
    await rpc(node.url, "devnet_createBlock");
    await caught(API[0]!);
    const before = await get<TournamentAnswer>(`/v1/tournaments/${day0}`);
    const ids = [...played.filter(({ id }) => id !== played.at(-1)!.id).map(({ id }) => id), late.id].sort((a, b) => a - b);
    expect(before.economy).toMatchObject({ games_purchased: ids.length, games_recorded: ids.length, games_settled: 0, closed: false });
    expect(before.economy.unsettled).toEqual(ids);
    expect((await get<GameAnswer>(`/v1/games/challenge/${late.id}`)).game.economy).toMatchObject({ recorded: true, expired: true });

    const paved = deployment.contracts.PavedToken.address;
    const supply = async () => {
      const [low, high] = await alice.call(paved, "total_supply");
      return u256(low!, high!);
    };
    const supplyBefore = await supply();
    const boBefore = await balance(bo, paved);
    await send(alice, deployment.contracts.Economy.address, "settle", [ids.length, ...ids]);
    await rpc(node.url, "devnet_createBlock"); // an empty tip again, which the replaced-block test aborts
    await caught(API[0]!);
    const after = await get<TournamentAnswer>(`/v1/tournaments/${day0}`);
    const view_ = await economyDay(alice, day0);
    const rewards = await Promise.all(ids.map(async (id) => ({ id, ...(await terms(alice, id)) })));
    expect(after.economy).toMatchObject({
      games_settled: ids.length,
      unsettled: [],
      closed: true,
      mean: view_.mean,
      weight: view_.weight,
      prior: view_.prior,
      rewards: String(rewards.reduce((sum, t) => sum + BigInt(t.reward), 0n)),
    });
    for (const t of rewards) {
      const game = await get<GameAnswer>(`/v1/games/challenge/${t.id}`);
      expect(game.game.economy, `game ${t.id}`).toMatchObject({ settled: true, reward: t.reward, reference: t.reference, expired: t.expired });
    }
    expect(rewards.find((t) => t.id === late.id)!.reward).toBe("0");
    for (const p of [bo, cy]) {
      const mine = rewards.filter((t) => played.some(({ id, player }) => id === t.id && player === p) || (p === cy && t.id === late.id));
      const answer = await get<PlayerAnswer>(`/v1/players/${padded(p.address)}`);
      expect(answer.stats).toMatchObject({ settled_games: mine.length, rewards: String(mine.reduce((sum, t) => sum + BigInt(t.reward), 0n)) });
      expect(answer.unsettled).toEqual([]);
    }
    // Independent of Economy's views: the PAVED the settlement minted, in total and to Bo.
    expect(String((await supply()) - supplyBefore)).toBe(after.economy.rewards);
    const bos = await get<PlayerAnswer>(`/v1/players/${padded(bo.address)}`);
    expect(String((await balance(bo, paved)) - boBefore)).toBe(bos.stats!.rewards);
  });

  test("a replaced block is rewound, and the answers follow the new chain", async () => {
    const before = await caught(API[0]!);
    const tip = await latest();
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: tip } });
    // The aborted block was empty (devnet_createBlock): the replacement holds a game, so the old tip's commitments are gone.
    const g = await spawn_(bo);
    await rpc(node.url, "devnet_createBlock");
    const head = await caught(API[0]!);
    expect(head.head.number).toBeGreaterThanOrEqual(before.head.number);
    const mine = await get<PlayerGamesAnswer>(`/v1/players/${padded(bo.address)}/games?contract=challenge&limit=1`);
    expect(mine.games[0]).toMatchObject({ game_id: g.id, over: false });
  });

  test("an indexer rebuilt from the chain answers what the one that followed it answers", async () => {
    const followed = await caught(API[0]!);
    startIndexer("rebuild", API[1]!, join(work, "b.db"));
    await caught(API[1]!);
    const day1 = day0 + 1;
    const paths = [
      "/v1/tournaments",
      `/v1/tournaments/${day0}`,
      `/v1/tournaments/${day0}/leaderboard`,
      `/v1/tournaments/${day1}/leaderboard`,
      `/v1/tournaments/${day1}`,
      `/v1/games/challenge/${late.id}`,
      ...[alice, bo, cy].flatMap((p) => [`/v1/players/${padded(p.address)}`, `/v1/players/${padded(p.address)}/games`]),
    ];
    const first = await stable(API[0]!, paths);
    const second = await stable(API[1]!, paths);
    expect((await get<HeadAnswer>("/v1/head")).head.hash).toBe(followed.head.hash);
    expect(second).toEqual(first);
    expect(first.find((r) => r.path.endsWith("/leaderboard"))!.rest).toHaveProperty("entries");
    if (process.env.PAVED_TRANSCRIPT) {
      const answers = [...(await stable(API[0]!, ["/v1/head", ...paths])), ...(await stable(API[0]!, [`/v1/tournaments/${day0}/leaderboard?limit=2`]))];
      writeFileSync(process.env.PAVED_TRANSCRIPT, JSON.stringify(answers, null, 2));
    }
    await stopIndexer(API[1]!);
    await stopIndexer(API[0]!);
  });

  test("replayed block by block and by range (an L1 block simulated), 1 and 8 blocks at once, every table is the same", async () => {
    const parsed = readDeployment(file);
    const config = {
      challenge: parsed.challenge,
      account: parsed.account,
      missions: parsed.missions,
      economy: parsed.economy,
      collection: parsed.collection,
      from: parsed.deployedBlock,
      chainId: parsed.chainId,
    };
    const tip = await latest();
    // Devnet accepts nothing on L1: the simulated L1 block leaves a few blocks above it, which both read block by block.
    class SimulatedL1 extends Chain {
      override async l1Accepted() {
        return tip - 3;
      }
    }
    const replay = async (range: number, concurrency: number) => {
      const chain = new SimulatedL1(httpRpc(node.url), config);
      const indexer = new Indexer({
        chain,
        store: new Store(join(work, `replay-${range}-${concurrency}.db`)),
        config,
        depth: "l1",
        range,
        concurrency,
      });
      for (let i = 0; i < 10_000; i++) {
        try {
          if (!(await indexer.step())) break;
        } catch (error) {
          if (!(error instanceof Halt)) throw error;
          indexer.halt(error.message);
          break;
        }
      }
      expect(indexer.reason).toBe("");
      expect(indexer.served?.number).toBe(tip);
      const calls = Object.values(chain.calls).reduce((sum, n) => sum + n, 0);
      return { dump: indexer.store.dump(), calls };
    };
    const blockwise = await replay(0, 1);
    // I2: block by block with 8 blocks read at once, the same tables and the same calls give or take the window's ends.
    const concurrent = await replay(0, 8);
    expect(concurrent.dump, "range 0, concurrency 8").toEqual(blockwise.dump);
    // 10,000: the whole range in one read; 7: many ranges, each day boundary inside one or on an edge.
    for (const range of [10_000, 7]) {
      for (const concurrency of [1, 8]) {
        const ranged = await replay(range, concurrency);
        expect(ranged.dump, `range ${range}, concurrency ${concurrency}`).toEqual(blockwise.dump);
        expect(ranged.calls).toBeLessThan(blockwise.calls);
      }
    }
    expect(blockwise.dump.day_closes.length).toBeGreaterThan(0);
    expect(blockwise.dump.games.length).toBeGreaterThan(0);
  });
});
