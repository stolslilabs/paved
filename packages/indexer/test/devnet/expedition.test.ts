/**
 * The weekly Expedition on a local starknet-devnet 0.10 (#1229 part 4c): `scripts/deploy.sh devnet` deploys the working
 * tree; `Voyage` and its `Engine` class are not in it yet, so this test declares and deploys them from the same release
 * build (`contracts/target/release`), wired as `tests/voyage.cairo`'s world (the devnet's MockVrfProvider for the draws,
 * `Account` for the claims, which takes `Voyage` as a reporter), and names `Voyage` in the deployment file the Rust indexer
 * reads.
 *
 * The explorers play with a greedy bot on game-core's rules (`Expedition`, fed the chain's draws: the most points, then the
 * nearest an objective not done), each with its own plan. Week 1: one draws every day and lays everything (its last cards
 * discarded on Sunday, at a cost); one stops laying at 4,000 points (Scout); one keeps its hand from Monday to Thursday, so
 * Thursday's draw loses cards, then stops at 6,000 (Pathfinder); one discards a card and stops; one opens and never moves.
 * On the next Monday the explorers with a tier claim, one first refused at level 2. Week 2: two explorers again (its bag
 * drawn ends week 1), one laying everything, claimed on the Monday after. Refusals along the way: a move with no board, an
 * open of another week, a second open of a day, a card not held, a cell off the map and one off the trail, a move before the
 * day's draw, a claim before the week's end, without a tier, at level 2, twice and without a board, an open of a week over.
 * After each day `/v1/expedition/weeks/{week}?viewer` (each player as viewer), `/v1/expedition/weeks/{week}/players/{p}` (each
 * player, 404 with no board) and `/v1/expedition/weeks/{week}/standing` (whole, a page, each viewer's place) must equal what
 * `Voyage.board` and `Voyage.bag` give with the receipts' `BagDrawn`, `ExpeditionDrawn`, `ExpeditionPlayed` and
 * `ExpeditionClaimed` (the blocks, the moves' order); every total is also game-core's. Then a claim's block is replaced, and
 * a second indexer that keeps one block of history rebuilds both weeks: week 1 is over and compacted (each board's last move
 * only), week 2 is kept whole, and every week and standing answer is the same.
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { hash, RpcProvider, shortString } from "starknet";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type {
  ExpeditionBoardAnswer, ExpeditionClaim, ExpeditionDraw, ExpeditionMove, ExpeditionOwn, ExpeditionStandingAnswer,
  ExpeditionStandingEntry, ExpeditionWeekAnswer, HeadAnswer,
} from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { CENTER, deploy, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_EXPEDITION_PORT || 5089);
const API = [8820, 8821] as const;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const DAY = 86_400;
const WEEK_S = 604_800;
/** `clock::FIRST_MONDAY_S`: week 0's first second. */
const FIRST_MONDAY = 345_600;
/** `rules::tier_of`'s thresholds and Cobbles. */
const TIERS = [[4_000, 20], [6_000, 40], [8_000, 70], [10_000, 100]] as const;
const SEASONS = ["winter", "spring", "summer", "autumn"];
/** XP of an attack (`Spoils`: the XP, the source at bit 40), granted by the owner: 100 a grant, level 3 at 300. */
const GRANT = 100n + (3n << 40n);
const EVENT = new Map(
  ["BagDrawn", "ExpeditionDrawn", "ExpeditionPlayed", "ExpeditionClaimed"].map((name) => [BigInt(hash.getSelectorFromName(name)), name]),
);

/**
 * game-core's rules (`packages/game-core/src/expedition.ts` and its enums), loaded at run time: their imports hold enums,
 * which this package's `erasableSyntaxOnly` refuses to typecheck.
 */
interface Placement { orientation: string; x: number; y: number }
interface Sim {
  readonly hand: readonly { card: number; plan: string }[];
  readonly score: number;
  readonly map: { sites: readonly { id: string; tiles: readonly { x: number; y: number }[] }[] };
  objectives(): { done: boolean; sites: readonly string[] }[];
  draw(day: number): { drawn: number; lost: number };
  legalPlacements(plan: string): Placement[];
  build(card: number, placement: Placement): { points: number };
  discard(card: number): unknown;
  clone(): Sim;
}
interface Rules {
  Expedition: new (week: number, seed: bigint, order: string[]) => Sim;
  expeditionSeasonOf(week: number): string;
}

/** How an explorer plays its week. */
interface Plan {
  /** The days it draws on. */
  days: number[];
  /** It stops laying at this total. */
  stop?: number;
  /** It lays nothing before this day (its hand kept). */
  from?: number;
  /** Discards on Monday (no cost then), and on Sunday what it holds. */
  discardFirst?: number;
  discardLast?: boolean;
}
/** A board as the test follows it: the game-core board, the chain card of each of its cards, the receipts. */
interface Followed {
  sim: Sim;
  order: string[];
  cards: number[];
  held: Set<number>;
  draws: ExpeditionDraw[];
  moves: ExpeditionMove[];
  claim: ExpeditionClaim | null;
  opened: number;
  lost: number;
}

describe.skipIf(!enabled)("devnet expedition", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let owner: Player;
  let people: Player[];
  let voyage: string;
  let account: string;
  let provider: string;
  let rules: Rules;
  let PLANS: string[];
  let ORIENTATIONS: string[];
  const weeks: number[] = [];
  const indexers: ChildProcess[] = [];
  const bags = new Map<number, { bag: bigint; block: number }>();
  const boards = new Map<string, Followed>();
  const seen = { draws: 0, lost: 0, laid: 0, discards: 0, refusals: 0, claims: 0 };

  const tip = async () => (await rpc(node.url, "starknet_blockNumber")) as number;
  const timeOf = async (block: number) =>
    ((await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: block } })) as { timestamp: number }).timestamp;
  /** Moves the node's time to `second` past `day` of `week`, in a new block. */
  const toDay = async (week: number, day: number, second = 600) => {
    const now = await timeOf(await tip());
    const target = FIRST_MONDAY + week * WEEK_S + day * DAY + second;
    expect(target).toBeGreaterThan(now);
    await rpc(node.url, "devnet_increaseTime", { time: target - now });
    await rpc(node.url, "devnet_createBlock");
  };
  const key = (week: number, id: string) => `${week}/${id}`;
  const planOf = (bag: bigint, card: number) => Number((card < 25 ? bag & ((1n << 128n) - 1n) : bag >> 128n) >> BigInt(5 * (card % 25)) & 31n);
  const tierOf = (total: number) => {
    const t = TIERS.filter(([score]) => total >= score).length - 1;
    return t < 0 ? [0, 0] : [t + 1, TIERS[t]![1]];
  };

  /** Sends as `p` and keeps the receipt's Expedition events. */
  const send = async (p: Player, calls: { contractAddress: string; entrypoint: string; calldata: (string | number | bigint)[] }[]) => {
    const receipt: Receipt = await p.send(calls);
    for (const e of receipt.events.filter((e) => BigInt(e.from_address) === BigInt(voyage))) {
      const name = EVENT.get(BigInt(e.keys[0]!));
      if (!name) continue;
      const week = Number(e.keys[2]);
      const d = e.data.map(Number);
      if (name === "BagDrawn") {
        expect(Number(e.keys[1])).toBe(3);
        bags.set(week, { bag: BigInt(e.data[0]!), block: receipt.block_number });
        continue;
      }
      const player = padded(e.keys[1]!);
      const board = boards.get(key(week, player));
      if (name === "ExpeditionDrawn") {
        const [, day, hand, drawn, lost] = d as [number, number, number, number, number];
        let b = board;
        if (!b) {
          const order: string[] = [];
          b = { sim: new rules.Expedition(week, 0n, order), order, cards: [], held: new Set(), draws: [], moves: [], claim: null, opened: receipt.block_number, lost: 0 };
          boards.set(key(week, player), b);
        }
        // The new cards into game-core's board, then as many fillers as the draw lost (a lost card is never seen)
        const fresh = [...Array(42).keys()].filter((c) => (BigInt(hand) >> BigInt(c)) & 1n && !b.held.has(c));
        expect(fresh).toHaveLength(drawn);
        const bag = bags.get(week)!.bag;
        b.order.push(...fresh.map((c) => PLANS[planOf(bag, c)]!), ...Array<string>(lost).fill(PLANS[planOf(bag, 0)]!));
        b.cards.push(...fresh, ...Array<number>(lost).fill(-1));
        for (const c of fresh) b.held.add(c);
        expect(b.sim.draw(day)).toEqual({ drawn, lost });
        b.draws.push({ day, hand, drawn, lost, block: receipt.block_number });
        b.lost += lost;
        seen.draws++;
        seen.lost += lost;
      }
      if (name === "ExpeditionPlayed") {
        const [card, plan, orientation, x, y, total, done] = d as [number, number, number, number, number, number, number];
        board!.held.delete(card);
        board!.moves.push({ n: board!.moves.length + 1, card, plan, orientation, x, y, total, done, block: receipt.block_number });
      }
      if (name === "ExpeditionClaimed") {
        board!.claim = { tier: d[0]!, cobbles: d[1]!, block: receipt.block_number };
        seen.claims++;
      }
    }
    return receipt;
  };
  const call = (entrypoint: string, calldata: (string | number | bigint)[]) => ({ contractAddress: voyage, entrypoint, calldata });
  const refused = async (p: Player, calls: ReturnType<typeof call>[], reason: string) => {
    // The fee estimate reverts with the contract's reason, as text or as its felt.
    const error = await send(p, calls).then(() => undefined, (e: Error) => String(e.message));
    expect(error, `${calls.at(-1)!.entrypoint} refused`).toBeDefined();
    const hex = shortString.encodeShortString(reason).slice(2);
    expect(error!.includes(reason) || error!.toLowerCase().includes(hex), `${reason} in ${error}`).toBe(true);
    seen.refusals++;
  };
  /** `p`'s draw of `day`: the VRF request first, then the open. */
  const open = async (p: Player, week: number, day: number) => {
    const [salt] = await owner.call(voyage, "draw_salt", [p.address, week, day]);
    return [{ contractAddress: provider, entrypoint: "request_random", calldata: [voyage, 1, salt!] }, call("open", [week])];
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

  /** `Voyage.board`: the game, the hand, the engine's score, the total, the sites, the objectives, the surround, the claim. */
  const boardOf = async (p: Player, week: number) => {
    const [game_id, last, hand, gone, , total, , done, , claimed] = (await owner.call(voyage, "board", [p.address, week])).map(Number);
    return { game_id: game_id!, last: last!, hand: hand!, gone: gone!, total: total!, done: done!, claimed: claimed === 1 };
  };

  /** Every route against the contract, at the served block; the answers, without their head. */
  const same = async (port: number = API[0]) => {
    await caught(port);
    const out: Record<string, unknown> = {};
    for (const week of weeks) {
      const felt = (await owner.call(voyage, "bag", [week]))[0]!;
      expect(felt).toBe(bags.get(week)?.bag ?? 0n);
      const rows: (ExpeditionOwn & { at: number })[] = [];
      for (const p of people) {
        const view = await boardOf(p, week);
        const id = padded(p.address);
        const b = boards.get(key(week, id));
        expect(view.game_id !== 0, `board of ${id}`).toBe(b !== undefined);
        if (!b) continue;
        // The receipts against the stored board: the last draw's day and hand less the cards played, the cards gone
        const last = b.moves.at(-1);
        expect(view.last).toBe(b.draws.at(-1)!.day + 1);
        expect(view.hand).toBe([...b.held].reduce((h, c) => h + 2 ** c, 0));
        expect(b.draws.at(-1)!.hand).toBe(view.hand + b.moves.filter((m) => m.block > b.draws.at(-1)!.block).reduce((h, m) => h + 2 ** m.card, 0));
        expect(popcount(view.gone)).toBe(popcount(view.hand) + b.moves.length + b.lost);
        expect(view.total).toBe(last?.total ?? 0);
        expect(view.done).toBe(last?.done ?? 0);
        expect(view.claimed).toBe(b.claim !== null);
        for (const m of b.moves) expect(m.plan).toBe(planOf(felt, m.card));
        const [tier, cobbles] = tierOf(view.total);
        if (b.claim) expect([b.claim.tier, b.claim.cobbles]).toEqual([tier, cobbles]);
        rows.push({
          player_id: id, game_id: view.game_id, moves: b.moves.length, total: view.total, done: view.done, tier: tier!, cobbles: cobbles!,
          claim: b.claim, at: last?.block ?? b.opened,
        });
      }
      rows.sort((a, b) => b.total - a.total || a.at - b.at || (BigInt(a.player_id) < BigInt(b.player_id) ? -1 : 1));
      const own = (id: string): ExpeditionOwn | null => {
        const row = rows.find((r) => r.player_id === id);
        if (!row) return null;
        const { at: _, ...rest } = row;
        return rest;
      };
      const expected: Omit<ExpeditionWeekAnswer, "version" | "status" | "head" | "behind"> = {
        week, season: SEASONS.indexOf(rules.expeditionSeasonOf(week)), bag: felt ? [...Array(42).keys()].map((c) => planOf(felt, c)) : null,
        explorers: rows.length, objectives: [0, 1, 2, 3].map((i) => rows.filter((r) => r.done & (1 << i)).length),
        tiers: [1, 2, 3, 4].map((t) => rows.filter((r) => r.tier >= t).length), claims: rows.filter((r) => r.claim).length, own: null,
      };
      const entries: ExpeditionStandingEntry[] = rows.map((r, i) => ({ place: i + 1, player_id: r.player_id, name: null, total: r.total, done: r.done, tier: r.tier }));
      for (const viewer of [undefined, ...people]) {
        const id = viewer && padded(viewer.address);
        const query = id ? `?viewer=${id}` : "";
        const got = answer(await get<ExpeditionWeekAnswer>(port, `/v1/expedition/weeks/${week}${query}`), `week ${week}`);
        expect(got, `week ${week}${query}`).toEqual({ ...expected, own: id ? own(id) : null });
        out[`${week}${query}`] = got;
        const standing = answer(await get<ExpeditionStandingAnswer>(port, `/v1/expedition/weeks/${week}/standing${query}`), "standing");
        const at = rows.findIndex((r) => r.player_id === id);
        expect(standing, `standing ${week}${query}`).toEqual({ week, explorers: rows.length, entries, own: at < 0 ? null : { place: at + 1, total: rows[at]!.total } });
        out[`${week}/standing${query}`] = standing;
        if (!id) continue;
        const board = await get<ExpeditionBoardAnswer>(port, `/v1/expedition/weeks/${week}/players/${id}`);
        out[`${week}/${id}`] = typeof board === "number" ? board : answer(board, `board ${id}`);
        if (port !== API[0]) continue; // the rebuilt indexer's are compared with these below
        const b = boards.get(key(week, id));
        expect(out[`${week}/${id}`], `board ${week}/${id}`).toEqual(
          b ? { week, player_id: id, game_id: own(id)!.game_id, compacted: false, draws: b.draws, moves: b.moves, claim: b.claim } : 404,
        );
      }
      const page = answer(await get<ExpeditionStandingAnswer>(port, `/v1/expedition/weeks/${week}/standing?limit=2&offset=1`), "page");
      expect(page.entries, `standing page ${week}`).toEqual(entries.slice(1, 3));
      out[`${week}/standing/page`] = page;
    }
    return out;
  };
  const popcount = (n: number) => n.toString(2).split("1").length - 1;

  /** The bot's move: of every card held and legal placement, the most points, then the nearest an objective not done. */
  const best = (sim: Sim) => {
    const open = sim.objectives().filter((o) => !o.done);
    const targets = open.flatMap((o) => sim.map.sites.filter((s) => o.sites.includes(s.id)).flatMap((s) => s.tiles));
    let pick: { card: number; placement: Placement } | null = null;
    let value = -Infinity;
    for (const held of sim.hand) {
      for (const placement of sim.legalPlacements(held.plan)) {
        const move = sim.clone().build(held.card, placement);
        const distance = targets.length ? Math.min(...targets.map((t) => Math.abs(t.x - placement.x) + Math.abs(t.y - placement.y))) : 0;
        if (move.points - 40 * distance > value) [value, pick] = [move.points - 40 * distance, { card: held.card, placement }];
      }
    }
    return pick;
  };
  /** `p` plays `day` of `week` by its plan: the draw, then its moves, each checked against game-core's total. */
  const day = async (p: Player, week: number, day: number, plan: Plan) => {
    if (!plan.days.includes(day)) return;
    await send(p, await open(p, week, day));
    const b = boards.get(key(week, padded(p.address)))!;
    const discard = async (card: number) => {
      await send(p, [call("play", [b.cards[card]!, 0, 0, 0])]);
      b.sim.discard(card);
      expect(b.moves.at(-1)!.total).toBe(b.sim.score);
      seen.discards++;
    };
    if (day === 0) for (let i = 0; i < (plan.discardFirst ?? 0); i++) await discard(b.sim.hand.at(-1)!.card);
    if (day < (plan.from ?? 0)) return;
    while (plan.stop === undefined || b.sim.score < plan.stop) {
      const move = best(b.sim);
      if (!move) break;
      const { orientation, x, y } = move.placement;
      await send(p, [call("play", [b.cards[move.card]!, ORIENTATIONS.indexOf(orientation), CENTER + x, CENTER + y])]);
      b.sim.build(move.card, move.placement);
      expect(b.moves.at(-1)!.total, `the total after a move of ${p.address}`).toBe(b.sim.score);
      seen.laid++;
    }
    if (day === 6 && plan.discardLast) while (b.sim.hand.length) await discard(b.sim.hand[0]!.card);
  };
  /** A held card of `p`'s board and a card it does not hold. */
  const cardsOf = (p: Player, week: number) => {
    const b = boards.get(key(week, padded(p.address)))!;
    return { held: [...b.held][0]!, missing: [...Array(42).keys()].find((c) => !b.held.has(c))! };
  };

  const startIndexer = (name: string, port: number, extra: string[] = []) => {
    const log = openSync(join(work, `${name}.log`), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(port), "--deployment", join(work, "devnet.json")];
    indexers.push(spawn(BIN, [...flags, "--db", join(work, `${name}.db`), "--poll", "200", "--rate", "0", "--no-names", ...extra], { stdio: ["ignore", log, log] }));
    closeSync(log);
  };

  beforeAll(async () => {
    rules = (await import(resolve(ROOT, "packages/game-core/src/expedition.ts"))) as Rules;
    PLANS = Object.values((await import(resolve(ROOT, "packages/game-core/src/types/plan.ts"))).PlanType as Record<string, string>);
    ORIENTATIONS = Object.values((await import(resolve(ROOT, "packages/game-core/src/types/orientation.ts"))).OrientationType as Record<string, string>);
    work = mkdtempSync(join(tmpdir(), "paved-devnet-expedition-"));
    committed = readFileSync(COMMITTED, "utf8");
    const size = 6; // the owner, five explorers
    node = await startNode(NODE_PORT, 42, true, size); // archive: devnet_abortBlocks
    let written: string | null = null;
    try {
      process.env.PAVED_DEPLOY_UNMERGED ??= "1"; // a pull request's sources
      written = writtenFile(deploy(node.url));
    } finally {
      writeFileSync(join(work, "devnet.json"), readFileSync(written ?? COMMITTED, "utf8"));
      writeFileSync(COMMITTED, committed);
    }
    const deployment = JSON.parse(readFileSync(join(work, "devnet.json"), "utf8"));
    [owner, ...people] = (await players(node.url, size)) as [Player, ...Player[]];
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const contract = (name: string) => ({ contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class") });
    const wait = (hash: string) => new RpcProvider({ nodeUrl: node.url }).waitForTransaction(hash);
    account = deployment.contracts.Account.address;
    provider = deployment.contracts.MockVrfProvider.address;
    const engine = await owner.account.declareIfNot(contract("Engine"), { tip: 0n });
    if (engine.transaction_hash) await wait(engine.transaction_hash);
    const made = await owner.account.declareAndDeploy({ ...contract("Voyage"), constructorCalldata: [owner.address, engine.class_hash] }, { tip: 0n });
    await wait(made.deploy.transaction_hash);
    voyage = made.deploy.contract_address;
    deployment.contracts.Voyage = { address: voyage, class_hash: String(made.declare.class_hash) };
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    const wire = (to: string, entrypoint: string, calldata: (string | number | bigint)[]) => ({ contractAddress: to, entrypoint, calldata });
    await owner.send([
      wire(account, "set_reporter", [owner.address, 1]),
      wire(account, "set_reporter", [voyage, 1]),
      wire(voyage, "set_vrf_provider", [provider]),
      wire(voyage, "set_account", [account]),
      // Level 3 (300 XP) for every explorer but the second, at level 2 until its first claim is refused
      ...people.flatMap((p, i) => Array.from({ length: i === 1 ? 2 : 3 }, () => wire(account, "grant", [p.address, GRANT]))),
    ]);
    // The next Monday, ten minutes in
    const now = await timeOf(await tip());
    weeks.push(Math.ceil((now - FIRST_MONDAY) / WEEK_S));
    await toDay(weeks[0]!, 0);
    startIndexer("a", API[0]);
  }, 3_000_000); // the deploy builds and declares every class

  afterAll(() => {
    for (const indexer of indexers) indexer.kill("SIGTERM");
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("two weeks opened, played day by day and claimed: every route equals Voyage's views and the receipts", async () => {
    const [w1] = weeks as [number];
    const [full, scout, keeper, idle, none] = people as [Player, Player, Player, Player, Player];
    const every = [0, 1, 2, 3, 4, 5, 6];
    const plans = new Map<Player, Plan>([
      [full, { days: every, discardLast: true }],
      [scout, { days: every, stop: 4_000 }],
      [keeper, { days: [0, 3, 4, 5, 6], from: 3, stop: 6_000, discardFirst: 1 }],
      [idle, { days: [0], from: 7, discardFirst: 1 }],
      [none, { days: [] }],
    ]);
    // Monday, before any board: a move, an open of the next week
    await refused(none, [call("play", [0, 0, 0, 0])], "Expedition: no board");
    await refused(none, await open(none, w1 + 1, 0), "Expedition: not this week");
    await same();
    for (let d = 0; d < 7; d++) {
      if (d > 0) await toDay(w1, d);
      if (d === 1) await refused(keeper, [call("play", [cardsOf(keeper, w1).held, 0, 0, 0])], "Expedition: draw first");
      for (const [p, plan] of plans) await day(p, w1, d, plan);
      if (d === 0) {
        // A second draw of the day, a card not held, a cell off the map, a cell off the trail
        await refused(full, await open(full, w1, 0), "Expedition: day drawn");
        const { held, missing } = cardsOf(keeper, w1);
        await refused(keeper, [call("play", [missing, 0, 0, 0])], "Ration: not in hand");
        await refused(keeper, [call("play", [held, 1, CENTER + 6, CENTER])], "Expedition: off the map");
        await refused(keeper, [call("play", [held, 1, CENTER - 5, CENTER + 7])], "Expedition: not on the trail");
      }
      if (d === 6) await refused(full, [call("claim", [w1])], "Expedition: week not over");
      await same();
    }
    expect(seen.lost).toBeGreaterThan(0);

    // The next Monday: week 1 claimed (the second explorer refused at level 2 first), week 2 opened by two explorers
    const w2 = w1 + 1;
    await toDay(w2, 0);
    weeks.push(w2);
    const claimers = [full, scout, keeper].filter((p) => tierOf(boards.get(key(w1, padded(p.address)))!.moves.at(-1)!.total)[0]! > 0);
    expect(claimers.length).toBeGreaterThanOrEqual(2);
    await refused(scout, [call("claim", [w1])], "Purse: level too low");
    await owner.send({ contractAddress: account, entrypoint: "grant", calldata: [scout.address, GRANT] });
    for (const p of claimers) await send(p, [call("claim", [w1])]);
    await refused(idle, [call("claim", [w1])], "Expedition: no tier reached");
    await refused(full, [call("claim", [w1])], "Expedition: already claimed");
    await refused(none, [call("claim", [w1])], "Expedition: no board");
    await refused(full, await open(full, w1, 6), "Expedition: not this week");
    await same();
    const plans2 = new Map<Player, Plan>([[full, { days: every, discardLast: true }], [idle, { days: [0, 2], stop: 1_000 }]]);
    for (let d = 0; d < 7; d++) {
      if (d > 0) await toDay(w2, d);
      for (const [p, plan] of plans2) await day(p, w2, d, plan);
      await same();
    }
    // The Monday after: week 2's tier claimed (its next bag is never drawn: week 2 stays not over for the indexer)
    await toDay(w2 + 1, 0);
    await send(full, [call("claim", [w2])]);
    const final = await same();

    // The last claim's block is replaced by an empty one, then the claim is sent again
    const b = boards.get(key(w2, padded(full.address)))!;
    const before = b.claim!;
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: before.block } });
    b.claim = null;
    seen.claims--;
    await rpc(node.url, "devnet_createBlock");
    await same();
    await send(full, [call("claim", [w2])]);
    expect({ ...b.claim!, block: 0 }).toEqual({ ...before, block: 0 });
    expect(Object.keys(await same())).toEqual(Object.keys(final));
  });

  test("an indexer keeping one block rebuilds both weeks: week 1 compacted to each board's last move, every other answer equal", async () => {
    const followed = await same();
    const started = Date.now();
    startIndexer("b", API[1], ["--depth", "1"]);
    const head = await caught(API[1]);
    const catchUp = Date.now() - started;
    const rebuilt = await same(API[1]);
    let compacted = 0;
    for (const [path, value] of Object.entries(followed)) {
      const board = value as ExpeditionBoardAnswer | number;
      // `expedition::prune`: a week whose next bag is drawn keeps each board's last move, its draws gone
      if (typeof board === "object" && "draws" in board && board.week === weeks[0]) {
        expect(rebuilt[path], path).toEqual({ ...board, compacted: true, draws: [], moves: board.moves.slice(-1) });
        compacted += board.moves.length - 1 + board.draws.length;
      } else expect(rebuilt[path], path).toEqual(value);
    }
    expect(compacted).toBeGreaterThan(0);
    const summary = weeks.map((week) =>
      [...boards.entries()].filter(([k]) => k.startsWith(`${week}/`)).map(([, b]) => {
        const last = b.moves.at(-1);
        return [b.draws.length, b.moves.length, last?.total ?? 0, last?.done ?? 0, b.claim?.tier ?? 0];
      }),
    );
    console.log(
      `expedition on devnet: weeks ${weeks.join(", ")} (${weeks.map((w) => rules.expeditionSeasonOf(w)).join(", ")}), boards ` +
        `[draws, moves, total, objectives, tier claimed] ${JSON.stringify(summary)}; ${seen.draws} draws (${seen.lost} cards lost), ` +
        `${seen.laid} tiles laid, ${seen.discards} discards, ${seen.claims} claims (the last sent again after its block was replaced), ${seen.refusals} refusals; every total game-core's; ` +
        `${Object.keys(followed).length} answers equal; a second indexer (depth 1) reached block ${head.head.number} in ${catchUp} ms, ` +
        `week 1 compacted (${compacted} draws and moves dropped), every other answer the same`,
    );
  });
});
