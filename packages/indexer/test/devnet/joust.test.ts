/**
 * The weekly Joust on a local starknet-devnet 0.10 (#1229 part 3c): `scripts/deploy.sh devnet` deploys the working tree;
 * `Guild` (which holds the Joust), `Trial` and its `Engine` are not in it yet, so this test declares and deploys them from
 * the same release build (`contracts/target/release`), wired as `tests/joust.cairo`'s week through `Trial` wires them
 * (`Account` for the levels and the Cobbles, which takes `Guild` as a reporter; the devnet's MockVrfProvider for the
 * pairing; `Guild` the organiser of `Trial`'s Joust games), and names `Guild` and `Trial` in the deployment file the Rust
 * indexer reads.
 *
 * Two weeks, each from its Monday. Week 1: five guilds (twelve members, three, three, two, two) register, one by an
 * Officer; the week is paired on Friday (five guilds in one band: one bye); the members play on Friday, Saturday and
 * Sunday, with tiles built or not, one player's three games, a game left open a day and surrendered the next, a game left
 * open at the week's end and surrendered after it (late: not recorded). On the next Monday every joust is settled and
 * each member who finished a game claims. Week 2: four of the guilds register again at their new ratings (two bands: the
 * odd pool's last carried down), play, settle and claim. Refusals along the way: a Recruit's registration, a second one,
 * a pairing before the joust opens, a registration after it, a game on another day, from a player in no guild, from one
 * who joined after the draw, with a game open, a fourth game, a settlement before the week's end and a second one, a
 * claim before the settlement, without a game finished, twice, and a registration before the last joust is settled.
 * After each step `/v1/joust/weeks/{week}/guilds/{guild}?viewer` (each guild, each player as viewer), `/v1/joust/ranking`
 * (whole, a page, each guild's place) and every game's `/v1/joust/games/{id}` must equal what `Guild.joust_week`,
 * `band_count`, `team`, `top`, `jouster`, `rating` and `opponent_of` give with the receipts' `JoustRegistered`,
 * `JoustEntered`, `JoustRecorded`, `JoustSettled` and `JoustClaimed` (the rating at registration, the order of equal bests,
 * the values before a game, the settlements' and claims' blocks). Then a claim's block is replaced, and a second indexer
 * that keeps one block of history rebuilds both weeks: they are compacted, so every week and ranking answer is the same and
 * a game's answer is the same or, for a game compaction drops (`joust::prune`), 404.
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
  HeadAnswer, JoustClaim, JoustGameAnswer, JoustJouster, JoustMe, JoustRankingAnswer, JoustSettlement, JoustSide,
  JoustWeekAnswer,
} from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, Game, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_JOUST_PORT || 5088);
const API = [8818, 8819] as const;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const DAY = 86_400;
const WEEK_S = 604_800;
/** `clock::FIRST_MONDAY_S`: week 0's first second. */
const FIRST_MONDAY = 345_600;
/** The joust opens on Friday (`clock::default_of`'s phase 1 at day 4). */
const OPENS = 4;
/** `trial::context::KIND_JOUST`. */
const KIND = 2n;
/** The guilds' names, emblems and sizes (ids 1 to 5 in this order). */
const GUILDS = [["Alpha", 12], ["Bravo", 3], ["Charlie", 3], ["Delta", 2], ["Echo", 2]] as const;
const EMBLEM = 0x08000000;
const RECRUIT_TO_OFFICER = 3;
const EVENT = new Map(
  ["JoustRegistered", "JoustEntered", "JoustRecorded", "JoustSettled", "JoustClaimed"].map((name) => [BigInt(hash.getSelectorFromName(name)), name]),
);
const STARTED = BigInt(hash.getSelectorFromName("TrialStarted"));
const felt = (text: string) => BigInt(`0x${Buffer.from(text).toString("hex")}`);

/** A game as the receipts give it. */
interface Played {
  id: number; week: number; player: string; guild: number; game: number;
  recorded: { score: number; best: number; total: number; block: number } | null;
  best_before: number | null; total_before: number;
}

describe.skipIf(!enabled)("devnet joust", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let owner: Player;
  let people: Player[];
  /** Each guild's members (its leader first), and the two players of no guild at the start. */
  let members: Player[][];
  let loner: Player;
  let late: Player;
  let guild: string;
  let trial: string;
  let provider: string;
  const weeks: number[] = [];
  const indexers: ChildProcess[] = [];
  /** The receipts' events: each registration's rating, each game, each settlement, each claim. */
  const registered = new Map<string, number>();
  const games = new Map<number, Played>();
  const settled = new Map<string, JoustSettlement & { opponent: number; week: number; guild: number }>();
  const claims = new Map<string, JoustClaim>();
  const seen = { games: 0, recorded: 0, open: 0, late: 0, refusals: 0, settlements: 0, claims: 0, byes: 0, carried: 0 };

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
  const context = (week: number, day: number) => KIND + BigInt(week) * 256n + BigInt(day) * (1n << 40n);
  const key = (week: number, id: string | number) => `${week}/${id}`;
  const guildOf = (p: Player) => members.findIndex((m) => m.includes(p)) + 1;

  /** Sends as `p` and keeps the receipt's Joust events. */
  const send = async (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[] = []) => {
    const receipt: Receipt = await p.send({ contractAddress: to, entrypoint, calldata });
    for (const e of receipt.events.filter((e) => BigInt(e.from_address) === BigInt(guild))) {
      const name = EVENT.get(BigInt(e.keys[0]!));
      if (!name) continue;
      const week = Number(e.keys[1]);
      const d = e.data.map(Number);
      if (name === "JoustRegistered") registered.set(key(week, Number(e.keys[2])), d[1]!);
      if (name === "JoustEntered") {
        const [g, id, game] = d as [number, number, number];
        const player = padded(e.keys[2]!);
        expect(game).toBe([...games.values()].filter((x) => x.week === week && x.player === player).length + 1);
        games.set(id, { id, week, player, guild: g, game, recorded: null, best_before: null, total_before: 0 });
      }
      if (name === "JoustRecorded") {
        const [g, id, score, best, total] = d as [number, number, number, number, number];
        const game = games.get(id)!;
        const before = [...games.values()].filter((x) => x.week === week && x.player === game.player && x.recorded);
        const guildBefore = [...games.values()].filter((x) => x.week === week && x.guild === g && x.recorded);
        game.best_before = before.length ? Math.max(...before.map((x) => x.recorded!.score)) : null;
        game.total_before = guildBefore.reduce((t, x) => (x.recorded!.block > t.block ? { block: x.recorded!.block, total: x.recorded!.total } : t), { block: -1, total: 0 }).total;
        game.recorded = { score, best, total, block: receipt.block_number };
        seen.recorded++;
      }
      if (name === "JoustSettled") {
        const [opponent, , outcome, before, after] = d as [number, number, number, number, number];
        settled.set(key(week, Number(e.keys[2])), { week, guild: Number(e.keys[2]), opponent, outcome, before, after, block: receipt.block_number });
        seen.settlements++;
      }
      if (name === "JoustClaimed") {
        claims.set(key(week, padded(e.keys[2]!)), { cobbles: d[1]!, block: receipt.block_number });
        seen.claims++;
      }
    }
    return receipt;
  };
  const refused = async (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[], reason: string) => {
    // The fee estimate reverts with the contract's reason, as text or as its felt.
    const error = await send(p, to, entrypoint, calldata).then(() => undefined, (e: Error) => String(e.message));
    expect(error, `${entrypoint} refused`).toBeDefined();
    const hex = shortString.encodeShortString(reason).slice(2);
    expect(error!.includes(reason) || error!.toLowerCase().includes(hex), `${reason} in ${error}`).toBe(true);
    seen.refusals++;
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

  // The contract's views, at the tip
  const call = async (entrypoint: string, calldata: (string | number | bigint)[]) => (await owner.call(guild, entrypoint, calldata)).map(Number);
  const signed = (value: bigint) => Number(value > 1n << 250n ? value - BigInt("0x800000000000011000000000000000000000000000000000000000000000001") : value);
  const team = async (week: number, g: number) => {
    const [registered, band, index, entrants, played, eleventh, outcome, total] = await call("team", [week, g]);
    return { registered: registered === 1, band: band!, index: index!, entrants: entrants!, played: played!, eleventh: eleventh!, outcome: outcome!, total: total! };
  };
  const jouster = async (p: Player, week: number) => {
    const [g, count, open, game_id, best, scored, member, claimed] = await call("jouster", [p.address, week]);
    return { guild: g!, games: count!, open: open === 1, game_id: game_id!, best: best!, scored: scored === 1, member: member!, claimed: claimed === 1 };
  };
  type Jouster = Awaited<ReturnType<typeof jouster>> & { player: string; reached: number };
  const everyone = () => [...members.flat(), loner, late];

  /** A guild's side of `week` from `team`, `top` and the jousters' slots; null when it did not register. */
  const sideOf = (week: number, g: number, t: Awaited<ReturnType<typeof team>>, top: number[], all: Jouster[]): JoustSide | null => {
    if (!t.registered) return null;
    const mine = all.filter((j) => j.guild === g);
    const places: JoustJouster[] = [];
    for (let i = 0; i < top[0]!; i++) {
      const [score, member] = [top[1 + 2 * i]!, top[2 + 2 * i]!];
      const j = mine.find((j) => j.member === member)!;
      expect(j.best).toBe(score);
      places.push({ player_id: j.player, name: null, member, best: score, games: j.games });
    }
    // The contract's top ten is the jousters' order: the higher best, then the earlier reached
    expect(places.map((p) => p.player_id)).toEqual(ranked(mine).slice(0, 10).map((j) => j.player));
    const s = settled.get(key(week, g));
    expect(t.outcome).toBe(s?.outcome ?? 0);
    return {
      guild_id: g, name: GUILDS[g - 1]![0], emblem: EMBLEM, band: t.band, index: t.index, rating: registered.get(key(week, g))!,
      total: t.total, eleventh: t.eleventh, played: t.played, games: mine.reduce((n, j) => n + j.games, 0), top: places,
      settlement: s ? { outcome: s.outcome, before: s.before, after: s.after, block: s.block } : null,
    };
  };
  /** A guild's jousters who finished a game, the higher best then the earlier reached first. */
  const ranked = (mine: Jouster[]) => mine.filter((j) => j.scored).sort((a, b) => b.best - a.best || a.reached - b.reached);

  /** Every route against the contract, at the served block; the answers, without their head. */
  const same = async (port: number = API[0]) => {
    await caught(port);
    const out: Record<string, unknown> = {};
    for (const week of weeks) {
      const [bands, paired] = await call("joust_week", [week]);
      let guilds = 0;
      for (let band = 0; band < 32; band++) if ((bands! >> band) & 1) guilds += (await call("band_count", [week, band]))[0]!;
      const all: Jouster[] = [];
      for (const p of everyone()) {
        const j = await jouster(p, week);
        if (j.games === 0) continue;
        const id = padded(p.address);
        // When the best was reached: the first recorded game of that score
        const first = [...games.values()].filter((x) => x.week === week && x.player === id && j.scored && x.recorded?.score === j.best);
        all.push({ ...j, player: id, reached: Math.min(...first.map((x) => x.recorded!.block)) });
      }
      const sides = new Map<number, JoustSide | null>();
      for (let g = 1; g <= GUILDS.length + 1; g++) {
        const [t, top] = await Promise.all([team(week, g), call("top", [week, g])]);
        sides.set(g, sideOf(week, g, t, top, all));
      }
      const meOf = (p: Player): JoustMe | null => {
        const j = all.find((j) => j.player === padded(p.address));
        if (!j) return null;
        const place = j.scored ? ranked(all.filter((o) => o.guild === j.guild)).findIndex((o) => o.player === j.player) + 1 : null;
        return {
          player_id: j.player, guild_id: j.guild, member: j.member, games: j.games, best: j.scored ? j.best : null, place,
          open_game: j.open ? j.game_id : null, claim: j.claimed ? claims.get(key(week, j.player))! : null,
        };
      };
      for (let g = 1; g <= GUILDS.length + 1; g++) {
        const side = sides.get(g)!;
        const opponent = paired && side ? (await call("opponent_of", [week, g]))[0]! : null;
        const expected: Omit<JoustWeekAnswer, "version" | "status" | "head" | "behind"> = {
          week, paired: paired === 1, guilds, side, opponent: opponent ? sides.get(opponent)! : null, bye: opponent === 0, me: null,
        };
        if (side?.settlement) expect(settled.get(key(week, g))!.opponent).toBe(opponent);
        for (const viewer of [undefined, ...everyone().filter((p) => (guildOf(p) || GUILDS.length + 1) === g)]) {
          const query = viewer ? `?viewer=${padded(viewer.address)}` : "";
          const got = answer(await get<JoustWeekAnswer>(port, `/v1/joust/weeks/${week}/guilds/${g}${query}`), `week ${week} guild ${g}`);
          expect(got, `week ${week}, guild ${g}${query}`).toEqual({ ...expected, me: viewer ? meOf(viewer) : null });
          out[`${week}/${g}${query}`] = got;
        }
      }
    }
    // The ranking: the guilds that settled a joust, by their rating (`Guild.rating`), then the lower id
    const last = new Map<number, JoustSettlement & { week: number }>();
    const peak = new Map<number, number>();
    for (const s of settled.values()) {
      if ((last.get(s.guild)?.week ?? -1) < s.week) last.set(s.guild, s);
      peak.set(s.guild, Math.max(peak.get(s.guild) ?? 1_000, s.after));
    }
    const lastWeek = Math.max(...[...settled.values()].map((s) => s.week));
    const order = await Promise.all([...last.keys()].map(async (g) => ({ g, rating: signed((await owner.call(guild, "rating", [g]))[0]!) })));
    order.sort((a, b) => b.rating - a.rating || a.g - b.g);
    const entries = order.map(({ g, rating }, i) => {
      expect(rating).toBe(last.get(g)!.after);
      const s = last.get(g)!;
      return { place: i + 1, guild_id: g, name: GUILDS[g - 1]![0], emblem: EMBLEM, rating, change: s.week === lastWeek ? s.after - s.before : null };
    });
    const jousts = new Set([...settled.values()].map((s) => s.week)).size;
    for (const [query, page] of [["", entries], ["?limit=2&offset=1", entries.slice(1, 3)]] as const) {
      const got = answer(await get<JoustRankingAnswer>(port, `/v1/joust/ranking${query}`), "ranking");
      expect(got, `ranking${query}`).toEqual({ jousts, guilds: entries.length, entries: page, own: null });
      out[`ranking${query}`] = got;
    }
    for (let g = 1; g <= GUILDS.length + 1; g++) {
      const at = entries.find((e) => e.guild_id === g);
      const got = answer(await get<JoustRankingAnswer>(port, `/v1/joust/ranking?limit=1&guild=${g}`), "ranking");
      expect(got.own, `ranking of ${g}`).toEqual(at ? { place: at.place, rating: at.rating, peak: peak.get(g)! } : null);
      out[`ranking/${g}`] = got;
    }
    // Every game: its result from the receipts, the values before it, against the player's slot
    for (const game of games.values()) {
      const got = await get<JoustGameAnswer>(port, `/v1/joust/games/${game.id}`);
      out[`game/${game.id}`] = typeof got === "number" ? got : answer(got, `game ${game.id}`);
      if (port !== API[0]) continue; // the rebuilt indexer's are compared with these below
      const r = game.recorded;
      expect(out[`game/${game.id}`], `game ${game.id}`).toEqual({
        game_id: game.id, week: game.week, player_id: game.player, guild_id: game.guild, game: game.game, recorded: r !== null,
        score: r?.score ?? null, best_before: r ? game.best_before : null, best_after: r ? r.best : null,
        total_before: r ? game.total_before : null, total_after: r?.total ?? null,
      });
      if (r) expect(r.best).toBe(Math.max(r.score, game.best_before ?? 0));
    }
    expect(await get(port, "/v1/joust/games/999999")).toBe(404);
    return out;
  };

  /** `p` plays a game of `day` of `week`: `builds` tiles, then surrendered unless `open`. Returns its id. */
  const play = async (p: Player, week: number, day: number, builds: number, open = false) => {
    const begun = await send(p, trial, "start", [context(week, day)]);
    const event = begun.events.find((e) => BigInt(e.from_address) === BigInt(trial) && BigInt(e.keys[0]!) === STARTED)!;
    const id = Number(event.keys[1]);
    expect(games.get(id)?.player).toBe(padded(p.address));
    seen.games++;
    const game = new Game(p, trial, id);
    for (let i = 0; i < builds; i++) if (!(await game.build())) break;
    if (open) seen.open++;
    else await send(p, trial, "surrender", [id]);
    return id;
  };
  /** Every registered guild of `week` settled (a pair once), then every member who finished a game claims. */
  const settleAndClaim = async (week: number) => {
    for (let g = 1; g <= GUILDS.length; g++) {
      const t = await team(week, g);
      if (t.registered && t.outcome === 0) await send(people[0]!, guild, "settle", [week, g]);
    }
    for (const p of everyone()) if ((await jouster(p, week)).scored) await send(p, guild, "claim", [week]);
  };

  const startIndexer = (name: string, port: number, extra: string[] = []) => {
    const log = openSync(join(work, `${name}.log`), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(port), "--deployment", join(work, "devnet.json")];
    indexers.push(spawn(BIN, [...flags, "--db", join(work, `${name}.db`), "--poll", "200", "--rate", "0", "--no-names", ...extra], { stdio: ["ignore", log, log] }));
    closeSync(log);
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-joust-"));
    committed = readFileSync(COMMITTED, "utf8");
    const size = GUILDS.reduce((n, [, m]) => n + m, 0) + 3; // the owner, the guilds' members, a loner, a late joiner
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
    expect(people).toHaveLength(size - 1);
    let at = 0;
    members = GUILDS.map(([, n]) => people.slice(at, (at += n)));
    [loner, late] = people.slice(at) as [Player, Player];
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const contract = (name: string) => ({ contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class") });
    const wait = (hash: string) => new RpcProvider({ nodeUrl: node.url }).waitForTransaction(hash);
    const made = async (name: string, constructorCalldata: (string | bigint)[]) => {
      const done = await owner.account.declareAndDeploy({ ...contract(name), constructorCalldata }, { tip: 0n });
      await wait(done.deploy.transaction_hash);
      return { address: done.deploy.contract_address, class_hash: String(done.declare.class_hash) };
    };
    const { Account: account, MockVrfProvider: vrf } = deployment.contracts;
    provider = vrf.address;
    const engine = await owner.account.declareIfNot(contract("Engine"), { tip: 0n });
    if (engine.transaction_hash) await wait(engine.transaction_hash);
    const trialMade = await made("Trial", [owner.address, engine.class_hash]);
    const guildMade = await made("Guild", [owner.address]);
    [trial, guild] = [trialMade.address, guildMade.address];
    deployment.contracts.Trial = trialMade;
    deployment.contracts.Guild = guildMade;
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    const wire = (to: string, entrypoint: string, calldata: (string | number | bigint)[]) => ({ contractAddress: to, entrypoint, calldata });
    await owner.send([
      wire(account.address, "set_reporter", [owner.address, 1]),
      wire(account.address, "set_reporter", [guild, 1]),
      wire(trial, "set_vrf_provider", [provider]),
      wire(trial, "set_organiser", [KIND, guild]),
      wire(guild, "set_account", [account.address]),
      wire(guild, "set_trial", [trial]),
      wire(guild, "set_vrf_provider", [provider]),
      // Level 2 for each leader (a guild's creation asks it): 100 XP of an attack, granted by the owner
      ...members.map((m) => wire(account.address, "grant", [m[0]!.address, 100n + (3n << 40n)])),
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

  test("two weeks registered, paired, played, settled and claimed: every route equals Guild's views and the receipts", async () => {
    const [w1] = weeks as [number];
    // Monday: the guilds, their members, an Officer in Alpha
    for (const [g, [name]] of GUILDS.entries()) {
      await send(members[g]![0]!, guild, "create", [felt(name), EMBLEM, 1, 0, 0]);
      for (const p of members[g]!.slice(1)) await send(p, guild, "join", [g + 1]);
    }
    const officer = members[0]![1]!;
    for (let i = 0; i < RECRUIT_TO_OFFICER; i++) await send(members[0]![0]!, guild, "promote", [officer.address]);
    await same();
    await refused(members[0]![2]!, guild, "register", [1], "Joust: officer or leader");
    await send(officer, guild, "register", [1]);
    for (let g = 2; g <= GUILDS.length; g++) await send(members[g - 1]![0]!, guild, "register", [g]);
    await refused(members[1]![0]!, guild, "register", [2], "Joust: registered");
    await refused(members[0]![0]!, guild, "pair", [w1], "Joust: registration open");
    for (let g = 1; g <= GUILDS.length; g++) expect(registered.get(key(w1, g))).toBe(1_000);
    await same();

    // Friday: registration closed; the pairing, in a transaction of its own after the VRF request
    await toDay(w1, OPENS);
    const pair = async (week: number) => {
      const [salt] = await owner.call(guild, "pair_salt", [week]);
      await owner.send([
        { contractAddress: provider, entrypoint: "request_random", calldata: [guild, 1, salt!] },
        { contractAddress: guild, entrypoint: "pair", calldata: [week] },
      ]);
    };
    await refused(members[0]![0]!, guild, "register", [1], "Joust: registration closed");
    await pair(w1);
    await same();
    // Friday's games: every member of the first four guilds, 0 to 3 tiles
    for (const [g, team] of members.slice(0, 4).entries()) for (const [i, p] of team.entries()) await play(p, w1, OPENS, (i + g) % 4);
    await refused(members[0]![0]!, trial, "start", [context(w1, OPENS + 1)], "Joust: not the day");
    await same();

    // Saturday: a late joiner, a player of no guild, a game left open a day, second games
    await toDay(w1, OPENS + 1);
    await send(late, guild, "join", [2]);
    await refused(late, trial, "start", [context(w1, OPENS + 1)], "Joust: joined after the draw");
    await refused(loner, trial, "start", [context(w1, OPENS + 1)], "Joust: in no guild");
    const left = await play(members[2]![2]!, w1, OPENS + 1, 1, true);
    await refused(members[2]![2]!, trial, "start", [context(w1, OPENS + 1)], "Joust: a game is open");
    for (const [i, p] of members[0]!.slice(0, 6).entries()) await play(p, w1, OPENS + 1, 3 - (i % 3));
    for (const [i, p] of members[4]!.entries()) await play(p, w1, OPENS + 1, 2 - i);
    await play(members[1]![0]!, w1, OPENS + 1, 2);
    await same();

    // Sunday: the open game surrendered, a third game and a fourth refused, a game left open past the week's end
    await toDay(w1, OPENS + 2);
    await send(members[2]![2]!, trial, "surrender", [left]);
    await play(members[0]![0]!, w1, OPENS + 2, 2);
    await refused(members[0]![0]!, trial, "start", [context(w1, OPENS + 2)], "Joust: no game left");
    const unfinished = await play(members[3]![1]!, w1, OPENS + 2, 1, true);
    await refused(people[0]!, guild, "settle", [w1, 1], "Joust: not over");
    await refused(members[0]![0]!, guild, "claim", [w1], "Joust: not settled");
    await same();

    // The next Monday: the open game surrendered late (not recorded); a registration before the settlement refused;
    // every joust settled, the claims; a second settlement, a second claim and a claim without a game refused
    const w2 = w1 + 1;
    weeks.push(w2);
    await toDay(w2, 0);
    await send(members[3]![1]!, trial, "surrender", [unfinished]);
    seen.late++;
    expect(games.get(unfinished)!.recorded).toBeNull();
    await refused(members[0]![0]!, guild, "register", [1], "Joust: last joust not settled");
    await same();
    await settleAndClaim(w1);
    seen.byes += [...settled.values()].filter((s) => s.week === w1 && s.outcome === 4).length;
    expect(seen.byes).toBe(1);
    await refused(people[0]!, guild, "settle", [w1, 1], "Joust: settled");
    await refused(members[0]![0]!, guild, "claim", [w1], "Joust: claimed");
    await refused(members[3]![1]!, guild, "claim", [w1], "Joust: no game played");
    await same();

    // Week 2: four guilds again, at their new ratings; Delta sits out
    for (const g of [1, 2, 3, 5]) await send(members[g - 1]![0]!, guild, "register", [g]);
    for (const g of [1, 2, 3, 5]) expect(registered.get(key(w2, g))).toBe(settled.get(key(w1, g))!.after);
    await same();
    await toDay(w2, OPENS);
    await pair(w2);
    for (let band = 0; band < 32; band++) {
      const [, , , , carried] = await call("band_draw", [w2, band]);
      if (carried) seen.carried++;
    }
    for (const g of [1, 2, 3, 5]) for (const [i, p] of members[g - 1]!.slice(0, 4).entries()) await play(p, w2, OPENS, (i + g) % 3);
    await same();
    await toDay(w2, OPENS + 2);
    await play(members[0]![5]!, w2, OPENS + 2, 3);
    await play(members[4]![1]!, w2, OPENS + 2, 2);
    await same();
    await toDay(w2 + 1, 0);
    await settleAndClaim(w2);
    const final = await same();

    // The last claim's block is replaced by an empty one, then the claim is sent again
    const [lastKey, before] = [...claims.entries()].sort((a, b) => b[1].block - a[1].block)[0]!;
    const claimer = everyone().find((p) => lastKey.endsWith(padded(p.address)))!;
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: before.block } });
    claims.delete(lastKey);
    await rpc(node.url, "devnet_createBlock");
    await same();
    await send(claimer, guild, "claim", [w2]);
    expect({ ...claims.get(lastKey)!, block: 0 }).toEqual({ ...before, block: 0 });
    expect(Object.keys(await same())).toEqual(Object.keys(final));

    // The weeks covered what they should
    expect(seen.open).toBe(2);
    expect(seen.late).toBe(1);
    expect(seen.carried).toBeGreaterThanOrEqual(1);
    expect(new Set([...settled.values()].map((s) => s.outcome)).size).toBeGreaterThanOrEqual(2);
  });

  test("an indexer keeping one block rebuilds both weeks, compacted: every answer equal, a dropped game 404", async () => {
    const followed = await same();
    const started = Date.now();
    startIndexer("b", API[1], ["--depth", "1"]);
    const head = await caught(API[1]);
    const catchUp = Date.now() - started;
    const rebuilt = await same(API[1]);
    // `joust::prune`: of each player's games of a settled week, the first that reached their best and the last when
    // never recorded stay
    const kept = (g: Played) => {
      const own = [...games.values()].filter((x) => x.week === g.week && x.player === g.player);
      if (!g.recorded) return !own.some((x) => x.game > g.game);
      const best = Math.max(...own.filter((x) => x.recorded).map((x) => x.recorded!.score));
      return g.recorded.score === best && !own.some((x) => x.recorded?.score === best && x.recorded.block < g.recorded!.block);
    };
    const dropped = [...games.values()].filter((g) => !kept(g)).map((g) => `game/${g.id}`);
    expect(dropped.length).toBeGreaterThan(0);
    for (const [path, value] of Object.entries(followed)) expect(rebuilt[path], path).toEqual(dropped.includes(path) ? 404 : value);
    const outcomes = [...settled.values()].map((s) => [s.week - weeks[0]!, s.guild, s.outcome, s.before, s.after]);
    const scores = [...games.values()].filter((g) => g.recorded).map((g) => g.recorded!.score);
    console.log(
      `joust on devnet: weeks ${weeks.join(", ")}, ${GUILDS.length} guilds (${GUILDS.map(([, n]) => n).join(", ")} members), ` +
        `${seen.games} games (${seen.recorded} recorded, scores ${Math.min(...scores)} to ${Math.max(...scores)}, ${seen.open} left ` +
        `open, ${seen.late} surrendered late), ${seen.byes} bye, ${seen.carried} carried, ${seen.settlements} settlements ` +
        `${JSON.stringify(outcomes)}, ${seen.claims} claims, ${seen.refusals} refusals; ${Object.keys(followed).length} answers ` +
        `equal; a second indexer (depth 1) reached block ${head.head.number} in ${catchUp} ms, ${dropped.length} games ` +
        `compacted away (404), every other answer the same`,
    );
  });
});
