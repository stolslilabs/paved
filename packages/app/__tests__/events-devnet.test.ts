/**
 * The Puzzle and the weekly events on a local devnet through the app's own data path (#1329): the chain's sources
 * (`src/data/chain/*.ts`) built on a `PlayChain` as `play-client.ts` builds it (`PavedClient.play`, `playWrites(writer)`, `now()`,
 * and `EventIndexer` on the Rust indexer that follows the node), and the device's games (`PuzzleGame`, `ExpeditionGame`,
 * `MasterpieceGame`) playing their records. The clock moves as `paved::tests::assembly::player_loop` moves it (and as
 * `packages/chain/test/events-devnet.test.ts` does): one week from its Monday, each event on its day, the claims on the next Monday.
 *
 * The steps any player may take are the sources' own: the Tournament's draw (its first game of the week), the Joust's pairing (its
 * first game) and settlement (its claim), the Colossus site's open (the signer's first read) and its boards' raise (the first tile).
 * Every write a source sends is recorded, and the test's own writes (the XP of earlier play, a guild's creation and a join, which no
 * event's source sends) are recorded apart: none of them is a lifecycle step. Each step is checked on chain before and after.
 *
 * On demand only: `PAVED_E2E=1` (`bun run test:events`). It starts and deploys nothing: a fresh node, `scripts/deploy.sh devnet
 * --unmerged` (`E2E_DEPLOYMENT` names the file it wrote) and `paved-services --role indexer` on that file (`E2E_INDEXER_URL`).
 * Alice and Bob are the predeployed accounts 5 and 6 (0 is the deployer).
 */
import { readFileSync } from "node:fs";
import { CENTER, MASTERPIECE_TILES, Masterpiece, OrientationType, PlanType, masterpieceKindOf, type MasterpieceEntry, type SeededMove } from "@paved/game-core";
import {
  EventIndexer,
  PavedClient,
  colossusBoardCount,
  createIndexerClient,
  resolveDeployment,
  type DeploymentFile,
  type EventWrites,
  type PavedRpc,
  type PavedWriter,
} from "@paved/chain";
import { Account, RpcProvider } from "starknet";
import { beforeAll, describe, expect, test } from "vitest";
import { chainColossus } from "../src/data/chain/colossus";
import { chainExpedition } from "../src/data/chain/expedition";
import { chainJoust } from "../src/data/chain/joust";
import { chainMasterpiece } from "../src/data/chain/masterpiece";
import type { PlayChain } from "../src/data/chain/play";
import { chainPuzzle } from "../src/data/chain/puzzle";
import { chainTournament } from "../src/data/chain/tournament";
import { ExpeditionGame } from "../src/data/expedition-game";
import { MasterpieceGame } from "../src/data/masterpiece-game";
import { PuzzleGame, type SeededRecord } from "../src/data/puzzle-game";
import type { SeededPlayAnswer } from "../src/data/puzzle-source";

const enabled = process.env.PAVED_E2E === "1";
const DAY = 86_400;
const WEEK_S = 604_800;
/** `clock::FIRST_MONDAY_S`: week 0's first second. */
const FIRST_MONDAY = 345_600;
const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);
/** The steps anyone may take: only the sources send them. */
const LIFECYCLE = ["tournament.draw", "guild.pair", "guild.settle", "colossus.open", "colossus.raise", "colossus.raiseAll"];

const log = (line: string) => console.log(line);

async function rpc(url: string, method: string, params: unknown = {}): Promise<any> {
  const res = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
  const body = (await res.json()) as { result?: unknown; error?: unknown };
  if (body.error) throw new Error(`${method}: ${JSON.stringify(body.error)}`);
  return body.result;
}

/** `writes` with each call recorded in `sent` as `<contract>.<entrypoint>` (the getters, `player` among them, read through). */
function recorded(writes: EventWrites, sent: string[]): EventWrites {
  const wrap = <T extends object>(group: string, target: T): T =>
    new Proxy(target, {
      get(t, prop) {
        const value = Reflect.get(t, prop, t);
        if (typeof value !== "function" || typeof prop !== "string") return value;
        return (...args: unknown[]) => {
          sent.push(`${group}.${prop}`);
          return (value as (...a: unknown[]) => unknown).apply(t, args);
        };
      },
    });
  return Object.fromEntries(Object.entries(writes).map(([group, w]) => [group, wrap(group, w as object)])) as unknown as EventWrites;
}

describe.skipIf(!enabled)("the Puzzle and the weekly events on devnet, through the app's chain sources (#1329)", () => {
  let rpcUrl: string;
  let indexerUrl: string;
  let client: PavedClient;
  let indexer: EventIndexer;
  let week: number;
  let puzzleDay = 0;
  let guildId = 0;
  const claims: Record<string, number> = {};

  /** A player: their account, the sources the app builds for them, what those sent, and the test's own writes. */
  const playerOf = (account: Account) => {
    const writer: PavedWriter = client.writer(account, { tip: 0n });
    const sent: string[] = [];
    const own: string[] = [];
    const chain: PlayChain = { views: client.play, writes: (() => {
      const writes = recorded(client.playWrites(writer), sent);
      return () => writes;
    })(), indexer: () => indexer, now: () => client.now() };
    return {
      me: account.address,
      sent,
      own,
      /** The test's own writes (no event's source sends them), recorded apart. */
      direct: recorded(client.playWrites(writer), own),
      puzzle: chainPuzzle(chain),
      tournament: chainTournament(chain),
      joust: chainJoust(chain),
      expedition: chainExpedition(chain),
      masterpiece: chainMasterpiece(chain),
      colossus: chainColossus(chain),
    };
  };
  let alice: ReturnType<typeof playerOf>;
  let bob: ReturnType<typeof playerOf>;

  const tip = async () => Number(await rpc(rpcUrl, "starknet_blockNumber"));
  /** Waits until the indexer serves the node's tip: the sources' indexer reads then see every write sent. */
  const synced = async () => {
    const target = await tip();
    const deadline = Date.now() + 60_000;
    for (;;) {
      const head = await fetch(`${indexerUrl}/v1/head`)
        .then((r) => (r.ok ? (r.json() as Promise<{ status: string; head: { number: number } }>) : undefined))
        .catch(() => undefined);
      if (head?.status === "ok" && head.head.number >= target) return;
      if (Date.now() > deadline) throw new Error(`the indexer did not reach block ${target}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 100));
    }
  };
  /** Moves the node's time to second `second` of day `day` of `w`, in a new block (the assembly test's `at_time(on_day(...))`). */
  const toDay = async (w: number, day: number, second = 100) => {
    const target = FIRST_MONDAY + w * WEEK_S + day * DAY + second;
    const at = await client.now();
    expect(target, `the clock moves forward to week ${w} day ${day}`).toBeGreaterThan(at);
    await rpc(rpcUrl, "devnet_increaseTime", { time: target - at });
    await rpc(rpcUrl, "devnet_createBlock");
    await synced();
    log(`clock: week ${w}, day ${day} (${new Date(target * 1000).toISOString()}), block ${await tip()}`);
  };
  const views = () => client.play;

  /**
   * A game of `Trial` played on the device as the board plays it (`PuzzleGame` on the source's record): the best build of the tile
   * in hand by the board's preview, a discard where none fits, four moves, then the surrender. Each move goes through the source.
   */
  const playOnBoard = async (record: SeededRecord, send: (move: SeededMove) => Promise<SeededPlayAnswer | void>, label: string) => {
    const board = PuzzleGame.open(record, send);
    let built = 0;
    let discarded = 0;
    for (let n = 0; n < 4 && !board.snapshot.state.game?.over; n++) {
      let best: { orientation: number; x: number; y: number; points: number } | null = null;
      for (const orientation of [1, 2, 3, 4]) {
        for (const slot of board.slots(orientation)) {
          const points = board.preview({ orientation, ...slot });
          if (points !== null && (!best || points > best.points)) best = { orientation, ...slot, points };
        }
      }
      if (best) expect(board.place(best)).toBe(true);
      else expect(board.discard()).toBe(true);
      await board.idle();
      expect(board.snapshot.refused, `${label}: the chain took the move`).toBeNull();
      if (best) built++;
      else discarded++;
    }
    expect(board.surrender()).toBe(true);
    await board.idle();
    expect(board.snapshot.refused).toBeNull();
    const game = await views().trial.game(record.id);
    expect(game.over).toBe(true);
    expect(game.score, `${label}: the chain's score is the board's`).toBe(board.snapshot.state.game?.score);
    log(`${label}: game ${record.id} played on the board (${built} built, ${discarded} discarded, surrendered), score ${game.score}`);
    return game;
  };

  /** The day's Expedition: the source opens the day (its draw), the device's board plays every card of the hand through the source. */
  const expeditionDay = async (day: number) => {
    await synced();
    const source = alice.expedition;
    const record = await source.open(alice.me);
    const board = ExpeditionGame.open(record, (move) => source.play(alice.me, week, move));
    const drawn = board.snapshot.hand.length;
    let laid = 0;
    let discarded = 0;
    while (board.snapshot.hand.length) {
      let best: { card: number; orientation: number; x: number; y: number; points: number } | null = null;
      for (const { card } of board.snapshot.hand) {
        board.select(card);
        for (const orientation of [1, 2, 3, 4]) {
          for (const slot of board.slots(orientation)) {
            const points = board.preview({ orientation, ...slot });
            if (points !== null && (!best || points > best.points)) best = { card, orientation, ...slot, points };
          }
        }
      }
      board.select(best ? best.card : board.snapshot.hand[0]!.card);
      expect(best ? board.place(best) : board.discard()).toBe(true);
      await board.idle();
      expect(board.snapshot.refused, "expedition: the chain took the move").toBeNull();
      if (best) laid++;
      else discarded++;
    }
    await synced();
    const state = await source.state(alice.me);
    expect(state.board?.score, "expedition: the state's total is the board's").toBe(board.snapshot.score);
    log(`expedition: day ${day} opened by the source (${drawn} cards in hand), ${laid} laid, ${discarded} discarded, total ${board.snapshot.score}`);
  };

  /** The day's Masterpiece: the source opens the day, the device's board plays each card in hand through the source. */
  const masterpieceDay = async (day: number) => {
    await synced();
    const source = alice.masterpiece;
    const record = await source.open(alice.me);
    const entries: MasterpieceEntry[] = [...record.log];
    const order: number[] = [...record.order!];
    const board = MasterpieceGame.open(record, day, async (move) => {
      // The move's place in the order: the moves sent before it (the board sends them one at a time, in order)
      const place = entries.length;
      const answer = await source.play(alice.me, week, move);
      entries.push(move);
      if (answer) order.splice(place + 1, order.length, ...answer.next);
      return answer;
    });
    let laid = 0;
    let discarded = 0;
    while (board.snapshot.hand !== null) {
      // The move chosen on a replica of the board, as the chain loop chooses it: the week's kind grown most.
      const padded = Array.from({ length: MASTERPIECE_TILES }, (_, place) => PLANS[order[place] ?? 1]!);
      const replica = Masterpiece.replay(week, 0n, entries, padded);
      let best: { o: number; x: number; y: number; value: number } | null = null;
      for (const p of replica.legalPlacements()) {
        const trial = replica.clone();
        trial.build(p);
        const piece = trial.piece();
        const prospect = trial.prospect();
        const value = (piece ? piece.size * 1000 + piece.points : 0) + (prospect ? prospect.size * 900 : 0);
        if (!best || value > best.value) best = { o: ORIENTATIONS.indexOf(p.orientation), x: p.x, y: p.y, value };
      }
      expect(best ? board.place({ orientation: best.o, x: CENTER + best.x, y: CENTER + best.y }) : board.discard()).toBe(true);
      await board.idle();
      expect(board.snapshot.refused, "masterpiece: the chain took the move").toBeNull();
      if (best) laid++;
      else discarded++;
    }
    await synced();
    const state = await source.state(alice.me);
    expect(state.board?.played, "masterpiece: the state counts the board's moves").toBe(entries.length);
    log(`masterpiece: day ${day} opened by the source, ${laid} laid, ${discarded} discarded, masterpiece ${state.board?.piece?.size ?? 0} tiles, score ${state.board?.score}`);
  };

  /** The day's Colossus tile: the hand from the source's state, the best placement its options offer on a district, laid by it. */
  const colossusDay = async (day: number) => {
    await synced();
    const source = alice.colossus;
    const state = await source.state(alice.me);
    const hand = state.me!.hand;
    expect(hand.length, `colossus: day ${day}'s hand`).toBeGreaterThan(0);
    const boards = colossusBoardCount((await views().colossus.site(week)).rings);
    for (let board = 1; board < boards; board++) {
      let best: { card: number; x: number; y: number; orientation: number; stones: number } | null = null;
      for (const { card } of hand) {
        for (const p of (await source.options(alice.me, board, card)).placements) if (!best || p.stones > best.stones) best = { card, ...p };
      }
      if (!best) continue;
      const placed = await source.place(alice.me, { board, card: best.card, x: best.x, y: best.y, orientation: best.orientation });
      log(`colossus: day ${day}, card ${best.card} laid on board ${board} at (${best.x}, ${best.y}), ${placed.stones} stones, gauge ${placed.after}/${placed.cells}, Alice ${placed.mine.tiles} tiles, place ${placed.mine.place}`);
      return;
    }
    throw new Error(`colossus: no tile of day ${day}'s hand fits a district`);
  };

  beforeAll(async () => {
    const path = process.env.E2E_DEPLOYMENT;
    indexerUrl = (process.env.E2E_INDEXER_URL ?? "").replace(/\/$/, "");
    expect(path, "E2E_DEPLOYMENT names the deployment file").toBeTruthy();
    expect(indexerUrl, "E2E_INDEXER_URL names the indexer").toBeTruthy();
    const file = JSON.parse(readFileSync(path!, "utf8")) as DeploymentFile;
    const deployment = resolveDeployment({ network: "devnet", file });
    for (const name of ["Trial", "Tournament", "Guild", "Voyage", "Masterpiece", "Colossus"] as const) {
      expect(deployment.addresses[name], `${name} in the deployment file`).not.toBe("");
    }
    rpcUrl = deployment.rpcUrl;
    const provider = new RpcProvider({ nodeUrl: rpcUrl });
    client = new PavedClient(deployment, provider as unknown as PavedRpc);
    indexer = new EventIndexer(createIndexerClient(indexerUrl)!);
    const predeployed: Array<{ address: string; private_key: string }> = await rpc(rpcUrl, "devnet_getPredeployedAccounts");
    const accounts = predeployed.map((a) => new Account({ provider, address: a.address, signer: a.private_key }));
    alice = playerOf(accounts[5]!);
    bob = playerOf(accounts[6]!);
    // The week: the next one whose Masterpiece is a wonder (as the chain loop's)
    week = Math.floor(((await client.now()) - FIRST_MONDAY) / WEEK_S) + 1;
    while (masterpieceKindOf(week) !== "wonder") week++;
    await synced();
    log(`devnet: ${rpcUrl}, indexer ${indexerUrl}, block ${await tip()}, Alice ${alice.me}, Bob ${bob.me}, week ${week}`);
    // The one shortcut: the XP of earlier play (300, level 3), granted by the deployer made a reporter of Account
    const owner = accounts[0]!;
    const account = deployment.addresses.Account;
    const grant = await owner.execute(
      [
        { contractAddress: account, entrypoint: "set_reporter", calldata: [owner.address, "0x1"] },
        ...[1, 2, 3].map(() => ({ contractAddress: account, entrypoint: "grant", calldata: [alice.me, `0x${(100n + (3n << 40n)).toString(16)}`] })),
      ],
      { tip: 0n },
    );
    await provider.waitForTransaction(grant.transaction_hash, { retryInterval: 100 });
    log("shortcut: Alice granted 300 XP (level 3) by the deployer, a reporter of Account");
  }, 120_000);

  test("Monday: the Puzzle played, the Tournament and the Joust registered, the Colossus site opened by a read", async () => {
    await toDay(week, 0);
    const v = views();

    // The Puzzle: today's game started, played on the board, then today's standing from the indexer
    const record = await alice.puzzle.start(alice.me);
    puzzleDay = record.day;
    await playOnBoard(record, (move) => alice.puzzle.play(alice.me, record.id, move), `puzzle: day ${puzzleDay}`);
    await synced();
    const standing = await alice.puzzle.standing(puzzleDay, alice.me);
    expect(standing.me?.place).toBe(1);
    log(`puzzle: day ${puzzleDay}'s standing (indexer): Alice first of ${standing.players} at ${standing.me?.score}`);

    // The Tournament: both register through their source
    await alice.tournament.register(alice.me);
    await bob.tournament.register(bob.me);
    await synced();
    const tState = await alice.tournament.state(alice.me);
    expect(tState).toMatchObject({ week, registered: true });
    log(`tournament: Alice and Bob registered for week ${week} (state: ${tState.entrants} entrants in ${tState.league})`);

    // The Joust: a guild (the test's own writes: no event's source creates one), registered through the source
    const created = await alice.direct.guild.create({ name: "Alpha", emblem: 0x08000000, joinType: 1, minLevel: 0, minCrowns: 0 });
    guildId = created.guildId;
    await bob.direct.guild.join(guildId);
    await alice.joust.register(alice.me);
    expect((await v.guild.team(week, guildId)).registered).toBe(true);
    await synced();
    const jState = await alice.joust.state(alice.me);
    expect(jState).toMatchObject({ week, registered: true, guild: { id: guildId } });
    log(`joust: guild ${guildId} (${jState.guild?.name}) created by Alice, joined by Bob, registered by the source (state: ${jState.guild?.members} members, phase ${jState.phase})`);

    // The Colossus: the site is not opened until Alice's first read of the week
    expect((await v.colossus.site(week)).opened, "colossus: the site is closed before the first read").toBe(false);
    const cState = await alice.colossus.state(alice.me);
    const site = await v.colossus.site(week);
    expect(site.opened, "colossus: the state's read opened the site").toBe(true);
    expect(alice.sent).toContain("colossus.open");
    const boards = colossusBoardCount(site.rings);
    log(`colossus: state opened week ${week}'s site (sent by the source; ${site.rings} ring(s), ${boards} boards, hand of ${cState.me?.hand.length})`);
    const district = await alice.colossus.board(alice.me, 1);
    log(`colossus: board 1 (${district.name}) read before its raise: ${district.tiles.length} pre-built tiles, ${district.holes} holes`);
    expect(site.raised).toBe(0);
    await colossusDay(0);
    expect((await v.colossus.site(week)).raised, "colossus: the first tile raised every board").toBe(boards);
    expect(alice.sent).toContain("colossus.raiseAll");
    log(`colossus: place raised the site's ${boards} boards (sent by the source)`);

    await expeditionDay(0);
    await masterpieceDay(0);
  }, 900_000);

  test("Tuesday to Sunday: the Puzzle claimed, the Joust paired by its first game, the Tournament drawn by its final, the boards built", async () => {
    const v = views();
    for (let day = 1; day <= 6; day++) {
      await toDay(week, day);
      if (day === 1) {
        await synced();
        const prizes = await alice.puzzle.prizes(alice.me);
        expect(prizes.find((p) => p.day === puzzleDay)?.claimed).toBe(false);
        const claimed = await alice.puzzle.claim(alice.me, [puzzleDay]);
        claims.puzzle = claimed.cobbles;
        log(`puzzle: claim of day ${puzzleDay} (prize read from the indexer), ${claimed.cobbles} Cobbles`);
      }
      if (day === 4) {
        expect((await v.guild.joustWeek(week)).paired, "joust: not paired before the first game").toBe(false);
        const record = await alice.joust.start(alice.me);
        expect((await v.guild.joustWeek(week)).paired, "joust: the first game paired the week").toBe(true);
        expect(alice.sent).toContain("guild.pair");
        log(`joust: start paired week ${week} (pair sent by the source), guild ${guildId}'s opponent ${await v.guild.opponentOf(week, guildId)} (0: a bye), game ${record.id}, boost ${record.boost}`);
        await playOnBoard(record, (move) => alice.joust.play(alice.me, record.id, move), "joust: Alice's game of Friday");
        await synced();
        const result = await alice.joust.result(record.id);
        const state = await alice.joust.state(alice.me);
        log(`joust: result of game ${record.id} (indexer): score ${result.score}, game ${result.game}, total ${result.totalAfter}; state: ${state.me?.played} played, best ${state.me?.best}`);
      }
      if (day === 6) {
        expect(BigInt(await v.tournament.word(week)), "tournament: not drawn before the first game").toBe(0n);
        const record = await alice.tournament.start(alice.me);
        const word = await v.tournament.word(week);
        expect(BigInt(word), "tournament: the first game drew the week").not.toBe(0n);
        expect(alice.sent).toContain("tournament.draw");
        log(`tournament: start drew week ${week} (draw sent by the source), its word ${word}; Alice's final is game ${record.id} (round ${record.round})`);
        await playOnBoard(record, (move) => alice.tournament.play(alice.me, record.id, move), "tournament: Alice's final");
        const bobs = await bob.tournament.start(bob.me);
        expect(bob.sent, "tournament: Bob's start found the week drawn").not.toContain("tournament.draw");
        await playOnBoard(bobs, (move) => bob.tournament.play(bob.me, bobs.id, move), "tournament: Bob's final");
        await synced();
        const state = await alice.tournament.state(alice.me);
        log(`tournament: state (indexer's bracket): Alice ${state.run?.status}, round ${state.run?.reached}, ${state.run?.players} players`);
      }
      await colossusDay(day);
      await expeditionDay(day);
      await masterpieceDay(day);
    }
  }, 1_800_000);

  test("the next Monday: each event claimed through its source, the Joust settled by its claim", async () => {
    const v = views();
    await toDay(week + 1, 0);

    const tournament = await alice.tournament.claim(alice.me, week);
    claims.tournament = tournament.cobbles;
    log(`tournament: claim, ${tournament.cobbles} Cobbles`);

    expect((await v.guild.team(week, guildId)).outcome, "joust: not settled before the claim").toBe(0);
    const joust = await alice.joust.claim(alice.me, week);
    const team = await v.guild.team(week, guildId);
    expect(team.outcome, "joust: the claim settled the week").not.toBe(0);
    expect(alice.sent).toContain("guild.settle");
    claims.joust = joust.cobbles;
    log(`joust: claim settled week ${week} (settle sent by the source, outcome ${team.outcome}) and claimed ${joust.cobbles} Cobbles`);
    await synced();
    const last = (await alice.joust.state(alice.me)).result;
    log(`joust: last week's result (state): ${last?.outcome}, rating ${last?.ratingBefore} -> ${last?.ratingAfter}, claimed ${last?.claimed}`);

    const expedition = await alice.expedition.claim(alice.me, week);
    claims.expedition = expedition.cobbles;
    log(`expedition: claim, ${expedition.cobbles} Cobbles`);

    const masterpiece = await alice.masterpiece.claim(alice.me, week);
    claims.masterpiece = masterpiece.cobbles;
    log(`masterpiece: claim, ${masterpiece.cobbles} Cobbles`);

    const colossus = await alice.colossus.claim(alice.me, week);
    claims.colossus = colossus.cobbles;
    log(`colossus: claim, ${colossus.cobbles} Cobbles`);

    for (const [event, cobbles] of Object.entries(claims)) expect(cobbles, `${event}'s Cobbles`).toBeGreaterThan(0);
    // The test sent no step anyone may take: the sources did, each once
    for (const step of LIFECYCLE) {
      expect(alice.own, `the test sent no ${step}`).not.toContain(step);
      expect(bob.own, `the test sent no ${step}`).not.toContain(step);
    }
    for (const step of ["tournament.draw", "guild.pair", "guild.settle", "colossus.open", "colossus.raiseAll"]) {
      expect([...alice.sent, ...bob.sent].filter((s) => s === step), `${step} sent once, by a source`).toHaveLength(1);
    }
    log(`test's own writes: Alice ${JSON.stringify(alice.own)}, Bob ${JSON.stringify(bob.own)}`);
    log(`sources' lifecycle writes: ${JSON.stringify([...alice.sent, ...bob.sent].filter((s) => LIFECYCLE.includes(s)))}`);
    log(`claims: ${JSON.stringify(claims)}, ${Object.values(claims).reduce((a, b) => a + b, 0)} Cobbles in all, block ${await tip()}`);
  }, 600_000);
});
