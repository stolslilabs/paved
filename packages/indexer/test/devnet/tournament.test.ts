/**
 * The weekly Tournament on a local starknet-devnet 0.10 (#1229 part 2c): `scripts/deploy.sh devnet` deploys the working tree;
 * `Matchmaker`, `Trial` and `Tournament` are not in it yet, so this test declares and deploys them from the same release
 * build (`contracts/target/release`), wired as `tests/tournament.cairo`'s week through `Trial` and `Matchmaker` wires them
 * (the devnet's MockVrfProvider, the `Account` of the Cobbles, which takes `Tournament` as a reporter), and names `Trial`
 * and `Tournament` in the deployment file the Rust indexer reads.
 *
 * One week, from its Monday: twenty players register (two in Wood; sixteen in group 2 and two in group 5, carried down
 * into group 2: a bracket of 18), the week is drawn on Tuesday, and every round is played on its day as the policy below
 * says: a game surrendered at once, a game with tiles built, a player who does not show, a match nobody plays, a game left
 * unfinished at the round's end and surrendered the day after (late: not recorded). Runs that are over are claimed as
 * they end, the champions' on the next Monday. Refusals along the way: a second registration, a draw on Monday, a
 * registration on Tuesday, a start on a bye and after a lost match, a claim before the run's end, without a game, twice.
 * After each step `/v1/tournament/weeks/{week}?viewer` (every player, an unregistered viewer, none) and every bracket's
 * `/v1/tournament/weeks/{week}/brackets/{into}/{bracket}` must equal what `Tournament.count`, `word`, `entrant`,
 * `place_of`, `group_draw` and `duel`, `Trial.game` and the receipts' `TournamentClaimed` give, the byes and the leads
 * read through game-core's rules (`tournamentSeatOf`, `tournamentWinner`), and the draw's seats game-core's own
 * (`tournamentGroups`, `tournamentDraw`). Then a champion's claim block is replaced, and a second indexer that keeps one
 * block of history rebuilds from the chain: a past week keeps every row, so it answers the same.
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
  HeadAnswer, KnockoutBracketAnswer, KnockoutClaim, KnockoutGame, KnockoutRun, KnockoutStep, KnockoutWeekAnswer,
} from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, Game, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_TOURNAMENT_PORT || 5087);
const API = [8816, 8817] as const;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const DAY = 86_400;
const WEEK_S = 604_800;
/** `clock::FIRST_MONDAY_S`: week 0's first second. */
const FIRST_MONDAY = 345_600;
const ROUNDS = 6;
/** `trial::context::KIND_TOURNAMENT`. */
const KIND = 3n;
const CLAIMED = BigInt(hash.getSelectorFromName("TournamentClaimed"));
const STARTED = BigInt(hash.getSelectorFromName("TrialStarted"));
/** Crowns (`leagues.cairo`'s floors) of league 4 (group 2) and league 15 (group 5); a player never joined is Wood. */
const GROUP_2 = 800;
const GROUP_5 = 3000;

/** A game as game-core's duel reads it. */
interface TournamentGame { score: number; at: number }
/**
 * game-core's rules (`packages/game-core/src/tournament.ts`), loaded at run time: its imports hold enums, which this
 * package's `erasableSyntaxOnly` refuses to typecheck.
 */
interface Rules {
  TOURNAMENT_UNFINISHED_AT: number;
  tournamentBracketCount(players: number): number;
  tournamentDraw(players: number, seed: bigint): { bracket: number; seat: number }[];
  tournamentGroups(counts: readonly number[]): number[];
  tournamentGroupSeed(word: bigint, group: number): bigint;
  tournamentMergedIndex(counts: readonly number[], into: readonly number[], group: number, index: number): number;
  tournamentSeatOf(position: number): number;
  tournamentWinner(a: TournamentGame | null, b: TournamentGame | null): "a" | "b" | null;
}
const GAME_CORE = resolve(ROOT, "packages/game-core/src/tournament.ts");

/** A side's game of a round (`Tournament.duel`): id 0 is no game, time 0 an end not recorded. */
interface Duel { game_id: number; score: number; time: number }
/** What a player does with a round's game. */
type Action = "skip" | "surrender" | "build" | "unfinished";

describe.skipIf(!enabled)("devnet tournament", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let owner: Player;
  let people: Player[];
  let trial: string;
  let tournament: string;
  let week: number;
  let rules: Rules;
  const indexers: ChildProcess[] = [];
  /** Each claim's receipt event, by player. */
  const claims = new Map<string, KnockoutClaim>();
  /** Each game's player, by id, as started. */
  const starter = new Map<number, string>();
  /** What happened, for the coverage asserts and the summary. */
  const seen = { games: 0, recorded: 0, skipped: 0, unfinished: 0, late: 0, refusals: 0, vacant: 0 };

  const tip = async () => (await rpc(node.url, "starknet_blockNumber")) as number;
  const timeOf = async (block: number) =>
    ((await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: block } })) as { timestamp: number }).timestamp;
  /** Moves the node's time to `second` past `day` of the week, in a new block. */
  const toDay = async (day: number, second = 600) => {
    const now = await timeOf(await tip());
    const target = FIRST_MONDAY + week * WEEK_S + day * DAY + second;
    expect(target).toBeGreaterThan(now);
    await rpc(node.url, "devnet_increaseTime", { time: target - now });
    await rpc(node.url, "devnet_createBlock");
  };
  const context = (round: number) => KIND + BigInt(week) * 256n + BigInt(round) * (1n << 40n);
  /** Sends as `p` and keeps the receipt's claims. */
  const send = async (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[] = []) => {
    const receipt: Receipt = await p.send({ contractAddress: to, entrypoint, calldata });
    for (const e of receipt.events.filter((e) => BigInt(e.from_address) === BigInt(tournament))) {
      if (BigInt(e.keys[0]!) !== CLAIMED) continue;
      const [reached, champion, cobbles] = e.data.map(Number) as [number, number, number];
      claims.set(padded(e.keys[2]!), { reached, champion: champion === 1, cobbles, block: receipt.block_number });
    }
    return receipt;
  };
  const refused = async (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[], reason: string) => {
    // The fee estimate reverts with the contract's reason, as text or as its felt.
    const error = await send(p, to, entrypoint, calldata).then(() => undefined, (e: Error) => String(e.message));
    expect(error, `${entrypoint} refused`).toBeDefined();
    const felt = shortString.encodeShortString(reason).slice(2);
    expect(error!.includes(reason) || error!.toLowerCase().includes(felt), `${reason} in ${error}`).toBe(true);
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
  const call = async (entrypoint: string, calldata: (string | number | bigint)[]) => (await owner.call(tournament, entrypoint, calldata)).map(Number);
  const entrant = async (p: Player) => {
    const [registered, group, index, last, claimed] = await call("entrant", [p.address, week]);
    return { registered: registered === 1, group: group!, index: index!, last: last!, claimed: claimed === 1 };
  };
  const counts = async () => Promise.all(Array.from({ length: 9 }, async (_, g) => (await call("count", [week, g]))[0]!));
  const word = async () => (await owner.call(tournament, "word", [week]))[0]!;
  /** A view of the duels, read once per check. */
  const duels = () => {
    const cache = new Map<string, Promise<Duel>>();
    return (into: number, bracket: number, round: number, side: number) => {
      const key = `${into}/${bracket}/${round}/${side}`;
      if (!cache.has(key)) {
        cache.set(key, call("duel", [week, into, bracket, round, side]).then(([game_id, score, time]) => ({ game_id: game_id!, score: score!, time: time! })));
      }
      return cache.get(key)!;
    };
  };
  /** A side's game as the routes give it: its player `Trial.game` names, the score and time once recorded. */
  const knockout = async (round: number, side: number, d: Duel): Promise<KnockoutGame | null> => {
    if (d.game_id === 0) return null;
    const player = padded((await owner.call(trial, "game", [d.game_id]))[1]!);
    expect(player).toBe(starter.get(d.game_id));
    return { round, side, player_id: player, name: null, game_id: d.game_id, score: d.time ? d.score : null, time: d.time ? d.time : null };
  };
  /** game-core's reading of a duel's game (`tournamentGameOf`: an end not recorded counts 0, after every finished game). */
  const counted = (d: Duel): TournamentGame | null => (d.game_id === 0 ? null : d.time ? { score: d.score, at: d.time } : { score: 0, at: rules.TOURNAMENT_UNFINISHED_AT });
  /** Whether `side`'s game goes through (`tournamentWinner`, the even side first: it keeps a full tie). */
  const leads = (mine: Duel, theirs: Duel, side: number) => {
    const even = side % 2 === 0;
    const winner = even ? rules.tournamentWinner(counted(mine), counted(theirs)) : rules.tournamentWinner(counted(theirs), counted(mine));
    return winner === (even ? "a" : "b");
  };
  /** A bye from the draw's seats (game-core's materialised bracket): the other half of the match seats nobody. */
  const bye = (seat: number, size: number, round: number) => {
    const half = 1 << (round - 1);
    const from = ((seat >> (round - 1)) ^ 1) * half;
    for (let s = from; s < from + half; s++) if (rules.tournamentSeatOf(s) < size) return false;
    return true;
  };

  /** A player's run from the contract's views and the receipts; null when not registered. */
  const runOf = async (p: Player, duel: ReturnType<typeof duels>, drawn: boolean): Promise<KnockoutRun | null> => {
    const e = await entrant(p);
    if (!e.registered) return null;
    const id = padded(p.address);
    expect(e.claimed, `claimed ${id}`).toBe(claims.has(id));
    const steps: KnockoutStep[] = [];
    let seat: KnockoutRun["seat"] = null;
    if (drawn) {
      const [into, bracket, at, size] = (await call("place_of", [p.address, week])) as [number, number, number, number];
      const [drawInto, , block] = await call("group_draw", [week, e.group]);
      expect(drawInto).toBe(into);
      seat = { into, bracket, seat: at, size, brackets: rules.tournamentBracketCount(block!), players: block! };
      for (let round = 1; round <= ROUNDS; round++) {
        if (bye(at, size, round)) {
          steps.push({ round, bye: true, own: null, theirs: null, leads: true });
          continue;
        }
        const side = at >> (round - 1);
        const [mine, theirs] = await Promise.all([duel(into, bracket, round, side), duel(into, bracket, round, side ^ 1)]);
        const ahead = leads(mine, theirs, side);
        steps.push({ round, bye: false, own: await knockout(round, side, mine), theirs: await knockout(round, side ^ 1, theirs), leads: ahead });
        if (!ahead) break;
      }
    }
    return { player_id: id, group: e.group, index: e.index, seat, steps, claim: claims.get(id) ?? null };
  };

  /** Every route against the contract, at the served block; the answers, without their head. */
  const same = async (port: number = API[0]) => {
    await caught(port);
    const duel = duels();
    const drawn = (await word()) !== 0n;
    const groups = await counts();
    const out: unknown[] = [];
    const runs = new Map<Player, KnockoutRun | null>();
    for (const viewer of [owner, ...people]) {
      const run = await runOf(viewer, duel, drawn);
      runs.set(viewer, run);
      const got = answer(await get<KnockoutWeekAnswer>(port, `/v1/tournament/weeks/${week}?viewer=${padded(viewer.address)}`), "week");
      expect(got, `week of ${padded(viewer.address)}`).toEqual({ week, groups, drawn, run });
      out.push(got);
    }
    expect(answer(await get<KnockoutWeekAnswer>(port, `/v1/tournament/weeks/${week}`), "week")).toEqual({ week, groups, drawn, run: null });
    // Every bracket drawn: its players by seat, its games by round then side
    const brackets = new Map<string, { seat: number; player_id: string; name: null }[]>();
    for (const run of runs.values()) {
      if (!run?.seat) continue;
      const key = `${run.seat.into}/${run.seat.bracket}`;
      brackets.set(key, [...(brackets.get(key) ?? []), { seat: run.seat.seat, player_id: run.player_id, name: null }]);
    }
    for (const [key, entrants] of brackets) {
      const [into, bracket] = key.split("/").map(Number) as [number, number];
      const games: KnockoutGame[] = [];
      for (let round = 1; round <= ROUNDS; round++) {
        for (let side = 0; side < 64 >> (round - 1); side++) {
          const game = await knockout(round, side, await duel(into, bracket, round, side));
          if (game) games.push(game);
        }
      }
      const got = answer(await get<KnockoutBracketAnswer>(port, `/v1/tournament/weeks/${week}/brackets/${key}`), `bracket ${key}`);
      expect(got, `bracket ${key}`).toEqual({ week, into, bracket, entrants: entrants.sort((a, b) => a.seat - b.seat), games });
      out.push(got);
    }
    // A group nobody plays in has no bracket
    expect(await get(port, `/v1/tournament/weeks/${week}/brackets/1/0`)).toBe(404);
    return { out, runs };
  };

  /** `p` plays `round`'s game as `action` says; an unfinished game is returned to be surrendered later. */
  const play = async (p: Player, round: number, action: Action) => {
    if (action === "skip") {
      seen.skipped++;
      return undefined;
    }
    const begun = await send(p, trial, "start", [context(round)]);
    // The game's id: `Trial`'s `TrialStarted` (`open_game` is the Puzzle's)
    const event = begun.events.find((e) => BigInt(e.from_address) === BigInt(trial) && BigInt(e.keys[0]!) === STARTED)!;
    const id = Number(event.keys[1]);
    starter.set(id, padded(p.address));
    seen.games++;
    if (action === "build") {
      const game = new Game(p, trial, id);
      for (let i = 0; i < 3; i++) if (!(await game.build())) break;
    }
    if (action === "unfinished") {
      seen.unfinished++;
      return id;
    }
    await send(p, trial, "surrender", [id]);
    seen.recorded++;
    return undefined;
  };
  /** Who may play `round`: every round before led (or a bye), `round` not a bye, no game yet. */
  const eligible = (runs: Map<Player, KnockoutRun | null>, round: number) =>
    people.filter((p) => {
      const steps = runs.get(p)?.steps ?? [];
      const step = steps[round - 1];
      return step && !step.bye && !step.own && steps.slice(0, round - 1).every((s) => s.leads);
    }).sort((a, b) => {
      const [x, y] = [runs.get(a)!.seat!, runs.get(b)!.seat!];
      return x.into - y.into || x.bracket - y.bracket || x.seat - y.seat;
    });
  /** The round's policy by the eligible player's place in seat order: two neighbours usually meet. */
  const policy = (round: number, i: number): Action => {
    if (round === 2) return (["surrender", "build", "skip", "surrender"] as const)[i] ?? "surrender";
    if (round === 3) return (["surrender", "build", "unfinished", "surrender", "skip", "skip"] as const)[i] ?? (i % 3 === 0 ? "build" : "surrender");
    return i % 4 === 1 ? "build" : "surrender";
  };

  const startIndexer = (name: string, port: number, extra: string[] = []) => {
    const log = openSync(join(work, `${name}.log`), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(port), "--deployment", join(work, "devnet.json")];
    indexers.push(spawn(BIN, [...flags, "--db", join(work, `${name}.db`), "--poll", "200", "--rate", "0", "--no-names", ...extra], { stdio: ["ignore", log, log] }));
    closeSync(log);
  };

  beforeAll(async () => {
    rules = (await import(GAME_CORE)) as Rules;
    work = mkdtempSync(join(tmpdir(), "paved-devnet-tournament-"));
    committed = readFileSync(COMMITTED, "utf8");
    node = await startNode(NODE_PORT, 42, true, 21); // archive: devnet_abortBlocks; the owner and twenty players
    let written: string | null = null;
    try {
      process.env.PAVED_DEPLOY_UNMERGED ??= "1"; // a pull request's sources
      written = writtenFile(deploy(node.url));
    } finally {
      writeFileSync(join(work, "devnet.json"), readFileSync(written ?? COMMITTED, "utf8"));
      writeFileSync(COMMITTED, committed);
    }
    const deployment = JSON.parse(readFileSync(join(work, "devnet.json"), "utf8"));
    [owner, ...people] = (await players(node.url, 21)) as [Player, ...Player[]];
    expect(people).toHaveLength(20);
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const contract = (name: string) => ({ contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class") });
    const wait = (hash: string) => new RpcProvider({ nodeUrl: node.url }).waitForTransaction(hash);
    const made = async (name: string, constructorCalldata: (string | bigint)[]) => {
      const done = await owner.account.declareAndDeploy({ ...contract(name), constructorCalldata }, { tip: 0n });
      await wait(done.deploy.transaction_hash);
      return { address: done.deploy.contract_address, class_hash: String(done.declare.class_hash) };
    };
    const { Account: account, Missions: missions, MockVrfProvider: provider } = deployment.contracts;
    const engine = await owner.account.declareIfNot(contract("Engine"), { tip: 0n });
    if (engine.transaction_hash) await wait(engine.transaction_hash);
    const matchmaker = (await made("Matchmaker", [owner.address, missions.address, account.address, provider.address])).address;
    const trialMade = await made("Trial", [owner.address, engine.class_hash]);
    const tournamentMade = await made("Tournament", [owner.address]);
    [trial, tournament] = [trialMade.address, tournamentMade.address];
    deployment.contracts.Trial = trialMade;
    deployment.contracts.Tournament = tournamentMade;
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    const wire = (to: string, entrypoint: string, calldata: (string | number | bigint)[]) => ({ contractAddress: to, entrypoint, calldata });
    await owner.send([
      wire(matchmaker, "set_operator", [owner.address, 1]),
      wire(missions.address, "set_reporter", [matchmaker, 1]),
      wire(account.address, "set_reporter", [matchmaker, 1]),
      wire(account.address, "set_reporter", [tournament, 1]),
      wire(trial, "set_vrf_provider", [provider.address]),
      wire(trial, "set_organiser", [KIND, tournament]),
      wire(tournament, "set_trial", [trial]),
      wire(tournament, "set_matchmaker", [matchmaker]),
      wire(tournament, "set_account", [account.address]),
      wire(tournament, "set_vrf_provider", [provider.address]),
    ]);
    // People 0 and 1 stay Wood (never joined); 2 to 17 are in group 2; 18 and 19 in group 5.
    await owner.send(people.slice(2).flatMap((p, i) => [
      wire(matchmaker, "join", [p.address]),
      wire(matchmaker, "set_crowns", [p.address, i < 16 ? GROUP_2 : GROUP_5]),
    ]));
    // The next Monday, ten minutes in
    const now = await timeOf(await tip());
    week = Math.ceil((now - FIRST_MONDAY) / WEEK_S);
    await toDay(0);
    startIndexer("a", API[0]);
  }, 3_000_000); // the deploy builds and declares every class

  afterAll(() => {
    for (const indexer of indexers) indexer.kill("SIGTERM");
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("a week registered, drawn, played and claimed: every route equals the Tournament's views and the receipts", async () => {
    // Monday: registration
    expect((await same()).out.every((a) => (a as KnockoutWeekAnswer).run === null)).toBe(true);
    for (const p of people) await send(p, tournament, "register");
    await refused(people[0]!, tournament, "register", [], "Tournament: registered");
    await refused(people[0]!, tournament, "draw", [week], "Tournament: registration open");
    const registered = await counts();
    expect(registered).toEqual([2, 0, 16, 0, 0, 2, 0, 0, 0]);
    await same();

    // Tuesday: the draw, in a transaction of its own after the VRF request; round 1 is a bye for everyone
    await toDay(1);
    await refused(owner, tournament, "register", [], "Tournament: registration closed");
    const [salt] = await owner.call(tournament, "draw_salt", [week]);
    await owner.send([
      { contractAddress: (JSON.parse(readFileSync(join(work, "devnet.json"), "utf8")).contracts.MockVrfProvider as { address: string }).address, entrypoint: "request_random", calldata: [tournament, 1, salt!] },
      { contractAddress: tournament, entrypoint: "draw", calldata: [week] },
    ]);
    let { runs } = await same();
    // The seats are game-core's draw: the carry, the merged index, the shuffle from Poseidon(word, block)
    const into = rules.tournamentGroups(registered);
    const w = await word();
    for (const p of people) {
      const { group, index } = (await entrant(p))!;
      const seat = runs.get(p)!.seat!;
      const block = registered.reduce((sum, c, g) => sum + (into[g] === into[group] ? c : 0), 0);
      expect(seat.into).toBe(into[group]);
      expect(seat.players).toBe(block);
      expect(rules.tournamentDraw(block, rules.tournamentGroupSeed(w, seat.into))[rules.tournamentMergedIndex(registered, into, group, index)]).toEqual({ bracket: seat.bracket, seat: seat.seat });
    }
    expect(eligible(runs, 1)).toEqual([]);
    await refused(people[0]!, trial, "start", [context(1)], "Tournament: a bye");

    // Rounds 2 to 6, each on its day: the eligible play as the policy says; the runs over are claimed the day after
    let late: { p: Player; id: number } | undefined;
    for (let round = 2; round <= ROUNDS; round++) {
      await toDay(round);
      if (late) {
        await send(late.p, trial, "surrender", [late.id]); // after its round: Trial records nothing
        seen.late++;
        late = undefined;
      }
      runs = (await same()).runs;
      // The runs ended by the round before are claimed; a run still going is not over
      for (const p of people) {
        const run = runs.get(p)!;
        const last = run.steps.at(-1)!;
        if (claims.has(run.player_id) || !run.steps.some((s) => s.own)) continue;
        if (!last.leads && last.round < round) await send(p, tournament, "claim", [week]);
      }
      const players = eligible(runs, round);
      if (round === 3) {
        const out = people.find((p) => runs.get(p)!.steps.some((s) => s.own && !s.leads))!;
        await refused(out, trial, "start", [context(3)], "Tournament: knocked out");
        const going = players.find((p) => runs.get(p)!.steps.some((s) => s.own))!; // won round 2, round 3 to play
        await refused(going, tournament, "claim", [week], "Tournament: run not over");
        const absent = people.find((p) => !runs.get(p)!.steps.some((s) => s.own) && !players.includes(p))!;
        await refused(absent, tournament, "claim", [week], "Tournament: no game played");
      }
      for (const [i, p] of players.entries()) {
        const id = await play(p, round, policy(round, i));
        if (id !== undefined) late = { p, id };
      }
      runs = (await same()).runs;
    }

    // The next Monday: every run is over, the champions claim
    await toDay(7);
    if (late) {
      await send(late.p, trial, "surrender", [late.id]);
      seen.late++;
    }
    runs = (await same()).runs;
    // The champions (their final led) last: the block replaced below is then the last claim's
    const won = (p: Player) => runs.get(p)!.steps.at(-1)!.round === ROUNDS && runs.get(p)!.steps.at(-1)!.leads;
    const champions: Player[] = [];
    for (const p of [...people.filter((p) => !won(p)), ...people.filter(won)]) {
      const run = runs.get(p)!;
      if (claims.has(run.player_id) || !run.steps.some((s) => s.own)) continue;
      await send(p, tournament, "claim", [week]);
      if (claims.get(run.player_id)!.champion) champions.push(p);
    }
    expect(champions).toEqual(people.filter(won));
    expect(champions).toHaveLength(2); // Wood's final and group 2's bracket
    await refused(champions[0]!, tournament, "claim", [week], "Tournament: claimed");
    const final = await same();

    // A champion's claim block is replaced by an empty one, then the claim is sent again
    const champion = champions.at(-1)!;
    const id = padded(champion.address);
    const before = claims.get(id)!;
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: before.block } });
    claims.delete(id);
    await rpc(node.url, "devnet_createBlock");
    const unclaimed = await same();
    expect(unclaimed.runs.get(champion)!.claim).toBeNull();
    await send(champion, tournament, "claim", [week]);
    expect({ ...claims.get(id)!, block: 0 }).toEqual({ ...before, block: 0 });
    const reclaimed = await same();
    expect(reclaimed.out.length).toBe(final.out.length);

    // The week covered what it should: a no-show, a match nobody played, an unfinished game surrendered late
    for (const run of runs.values()) {
      for (const step of run?.steps ?? []) if (!step.bye && step.own && !step.theirs) seen.vacant++;
    }
    expect(seen.skipped).toBeGreaterThanOrEqual(3);
    expect(seen.unfinished).toBe(1);
    expect(seen.late).toBe(1);
    expect(seen.vacant).toBeGreaterThanOrEqual(1);
  });

  test("an indexer keeping one block rebuilds the week: every answer equal", async () => {
    const followed = await same();
    const started = Date.now();
    startIndexer("b", API[1], ["--depth", "1"]);
    const head = await caught(API[1]);
    const catchUp = Date.now() - started;
    const rebuilt = await same(API[1]);
    expect(rebuilt.out).toEqual(followed.out);
    const paid = [...claims.values()].map((c) => [c.reached, c.champion, c.cobbles]);
    console.log(
      `tournament on devnet: week ${week}, ${people.length} players (${JSON.stringify(await counts())}), ${seen.games} games ` +
        `(${seen.recorded} recorded, ${seen.unfinished} unfinished, ${seen.late} surrendered late), ${seen.skipped} no-shows, ` +
        `${seen.vacant} rounds against nobody, ${seen.refusals} refusals; claims ${JSON.stringify(paid)}; ${followed.out.length} ` +
        `answers equal; a second indexer (depth 1) reached block ${head.head.number} in ${catchUp} ms and answers the same`,
    );
  });
});
