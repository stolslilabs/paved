/**
 * The Puzzle and the weekly events on a local devnet (#1329), played through the client's own code: `PavedClient`'s writer and
 * its events' writes (`trial.ts`, `tournament.ts`, `guild.ts`, `voyage.ts`, `masterpiece.ts`, `colossus.ts`), no browser. The
 * clock is moved as `paved::tests::assembly::player_loop` moves it: one week from its Monday, each event on its day, the claims
 * on the next Monday. Alice plays the Puzzle (claimed the next day), registers for the Tournament with Bob (drawn on Tuesday,
 * the final on Sunday), creates a guild that Bob joins and registers it for the Joust (paired on Friday, a game on Saturday,
 * settled on the next Monday), builds her Expedition and her Masterpiece every day of the week (their moves chosen by
 * game-core's rules on the cards the chain dealt), and opens, raises and builds the week's Colossus. Then she claims each.
 *
 * Where the assembly test writes storage (a test shortcut), this run cannot: the devnet has no storage write. It plays instead.
 * Its one shortcut is the XP of earlier play: the deployer makes itself a reporter of `Account` and grants Alice 300 XP (level 3,
 * which a guild's creation and the Expedition's tiers ask), as the indexer's Joust comparison does. The week is the next one
 * whose Masterpiece is a wonder (the kind a week of play counts most often).
 *
 * On demand only: `PAVED_E2E=1` (`bun run test:events`). It starts and deploys nothing (`devnet/devnet.ts`): a fresh node and
 * `scripts/deploy.sh devnet` (or `--unmerged`, with `E2E_DEPLOYMENT` naming the file it wrote). Alice and Bob are the
 * predeployed accounts 5 and 6 (0 is the deployer, 1 to 4 the other devnet tests').
 */
import { CENTER, Expedition, Masterpiece, OrientationType, PlanType, masterpieceKindOf, type ExpeditionEntry, type MasterpieceEntry } from "@paved/game-core";
import { beforeAll, describe, expect, test } from "vitest";
import { RefusedError } from "../src/contract";
import type { EventViews, EventWrites } from "../src/event-client";
import { guildNameOf } from "../src/guild";
import { PavedClient, type PavedRpc } from "../src/paved-client";
import { colossusBoardCount } from "../src/colossus";
import { masterpieceHand } from "../src/masterpiece";
import { joustContext } from "../src/guild";
import { tournamentContext } from "../src/tournament";
import { puzzleContext, trialOverOf, type TrialWrites } from "../src/trial";
import { bagPlan, cardsOf } from "../src/voyage";
import type { PavedWriter } from "../src/writer";
import { connectDevnet, rpc, type DevAccount, type Devnet } from "./devnet/devnet";

const enabled = process.env.PAVED_E2E === "1";
const DAY = 86_400;
const WEEK_S = 604_800;
/** `clock::FIRST_MONDAY_S`: week 0's first second. */
const FIRST_MONDAY = 345_600;
const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);
/** The four cells around the starter. */
const AROUND: [number, number][] = [[0, 1], [1, 0], [0, -1], [-1, 0]];

const log = (line: string) => console.log(line);

describe.skipIf(!enabled)("the Puzzle and the weekly events on devnet (#1329)", () => {
  let devnet: Devnet;
  let client: PavedClient;
  let views: EventViews;
  let alice: { me: DevAccount; writer: PavedWriter; play: EventWrites };
  let bob: { me: DevAccount; writer: PavedWriter; play: EventWrites };
  let week: number;
  let guildId = 0;
  let puzzleDay = 0;
  const claims: Record<string, number> = {};

  const tip = async () => Number(await rpc(devnet.rpcUrl, "starknet_blockNumber"));
  const now = () => client.now();
  /** Moves the node's time to second `second` of day `day` of `w`, in a new block (the assembly test's `at_time(on_day(...))`). */
  const toDay = async (w: number, day: number, second = 100) => {
    const target = FIRST_MONDAY + w * WEEK_S + day * DAY + second;
    const at = await now();
    expect(target, `the clock moves forward to week ${w} day ${day}`).toBeGreaterThan(at);
    await rpc(devnet.rpcUrl, "devnet_increaseTime", { time: target - at });
    await rpc(devnet.rpcUrl, "devnet_createBlock");
    log(`clock: week ${w}, day ${day} (${new Date(target * 1000).toISOString()}), block ${await tip()}`);
  };
  const as = (account: DevAccount) => {
    const writer = client.writer(account.account, { tip: 0n });
    return { me: account, writer, play: client.playWrites(writer) };
  };

  /** A `Trial` game played as the assembly test plays one: the first build the game accepts beside the starter, a discard, the surrender. */
  const playTrial = async (trial: TrialWrites, context: bigint, label: string) => {
    const { gameId } = await trial.start(context);
    let built = false;
    for (const [dx, dy] of AROUND) {
      for (const orientation of [1, 2, 3, 4]) {
        if (built) break;
        try {
          await trial.build(gameId, { orientation, x: CENTER + dx, y: CENTER + dy });
          built = true;
        } catch (error) {
          if (!(error instanceof Error) || error instanceof RefusedError) throw error; // a refused placement is a plain WriteError
        }
      }
    }
    expect(built, `${label}: a tile built`).toBe(true);
    await trial.discard(gameId);
    const over = trialOverOf((await trial.surrender(gameId)).events);
    log(`${label}: game ${gameId} built, discarded and ended, score ${over?.score}, recorded ${over?.recorded}`);
    expect(over?.recorded).toBe(true);
    return gameId;
  };

  // The Expedition: the cards the chain dealt, played by game-core's rules on a board replayed from them.
  const expedition = { order: [] as PlanType[], chainCard: [] as number[], held: new Set<number>(), entries: [] as ExpeditionEntry[], bag: "0x0", total: 0 };
  const playExpeditionDay = async (day: number) => {
    const opened = await alice.play.voyage.open(week, day);
    if (expedition.bag === "0x0") expedition.bag = await views.voyage.bag(week);
    const fresh = cardsOf(opened.hand).filter((c) => !expedition.held.has(c));
    expect(fresh.length, `day ${day}'s cards`).toBe(opened.drawn);
    for (const c of fresh) {
      expedition.held.add(c);
      expedition.chainCard.push(c);
      expedition.order.push(PLANS[bagPlan(expedition.bag, c)]!);
    }
    expedition.entries.push({ k: "draw", day });
    const board = Expedition.replay(week, 0n, expedition.entries, expedition.order);
    expect(board.hand.map((c) => expedition.chainCard[c.card]).sort((a, b) => a! - b!), "game-core's hand is the chain's").toEqual([...expedition.held].sort((a, b) => a - b));
    let laid = 0;
    let discarded = 0;
    while (board.hand.length) {
      let best: { card: number; o: number; x: number; y: number; score: number } | null = null;
      for (const card of board.hand) {
        for (const p of board.legalPlacements(card.plan)) {
          const trial = board.clone();
          trial.build(card.card, p);
          if (!best || trial.score > best.score) best = { card: card.card, o: ORIENTATIONS.indexOf(p.orientation), x: p.x, y: p.y, score: trial.score };
        }
      }
      const entry: ExpeditionEntry = best ? { k: "build", card: best.card, o: best.o, x: best.x, y: best.y } : { k: "discard", card: board.hand[0]!.card };
      const chainCard = expedition.chainCard[entry.card]!;
      const sent = entry.k === "build" ? await alice.play.voyage.play(chainCard, entry.o, CENTER + entry.x, CENTER + entry.y) : await alice.play.voyage.play(chainCard, 0, 0, 0);
      expedition.held.delete(chainCard);
      board.apply(entry);
      expedition.entries.push(entry);
      if (entry.k === "build") laid++;
      else discarded++;
      expedition.total = sent.total;
      expect(sent.total, "the chain's total is game-core's").toBe(board.score);
    }
    log(`expedition: day ${day}, ${opened.drawn} cards drawn, ${laid} laid, ${discarded} discarded, total ${expedition.total}`);
  };

  // The Masterpiece: one card in hand at a time, its plan the day's cards' (`cards`), laid where game-core's rules grow the week's kind most.
  const masterpiece = { order: [] as PlanType[], entries: [] as MasterpieceEntry[], cards: new Map<number, string>(), score: 0 };
  const playMasterpieceDay = async (day: number) => {
    let { hand } = await alice.play.masterpiece.open(week, day);
    let laid = 0;
    let discarded = 0;
    while (hand) {
      const { day: d, card } = masterpieceHand(hand)!;
      if (!masterpiece.cards.has(d)) masterpiece.cards.set(d, await views.masterpiece.cards(week, d));
      masterpiece.order.push(PLANS[bagPlan(masterpiece.cards.get(d)!, card)]!);
      const board = Masterpiece.replay(week, 0n, masterpiece.entries, masterpiece.order);
      let best: { o: number; x: number; y: number; value: number } | null = null;
      for (const p of board.legalPlacements()) {
        const trial = board.clone();
        trial.build(p);
        const piece = trial.piece();
        const prospect = trial.prospect();
        const value = (piece ? piece.size * 1000 + piece.points : 0) + (prospect ? prospect.size * 900 : 0);
        if (!best || value > best.value) best = { o: ORIENTATIONS.indexOf(p.orientation), x: p.x, y: p.y, value };
      }
      const entry: MasterpieceEntry = best ? { k: "build", o: best.o, x: best.x, y: best.y } : { k: "discard" };
      const sent = entry.k === "build" ? await alice.play.masterpiece.play(entry.o, CENTER + entry.x, CENTER + entry.y) : await alice.play.masterpiece.play(0, 0, 0);
      masterpiece.entries.push(entry);
      if (entry.k === "build") laid++;
      else discarded++;
      hand = sent.hand;
      masterpiece.score = sent.score;
    }
    const board = await views.masterpiece.board(alice.me.address, week);
    log(`masterpiece: day ${day}, ${laid} laid, ${discarded} discarded, masterpiece size ${board.size}, score ${masterpiece.score}`);
  };

  // The Colossus: a tile of the day's hand laid in the first hole the contract accepts beside a tile (a refused try is not sent).
  const placeColossusTile = async (day: number, boards: number) => {
    const plans = await views.colossus.hand(alice.me.address, week, day);
    for (let board = 1; board < boards; board++) {
      const cells = await views.colossus.cells(week, board);
      const side = Math.round(Math.sqrt(cells.length));
      const filled = (x: number, y: number) => x >= 0 && y >= 0 && x < side && y < side && cells[y * side + x] !== 0 && cells[y * side + x] !== 0x7f;
      for (let at = 0; at < cells.length; at++) {
        const x = at % side;
        const y = Math.floor(at / side);
        if (cells[at] !== 0 || !AROUND.some(([dx, dy]) => filled(x + dx, y + dy))) continue;
        for (let s = 0; s < plans.length; s++) {
          for (const orientation of [1, 2, 3, 4]) {
            try {
              const placed = await alice.play.colossus.place(board, 3 * day + s, orientation, x, y);
              log(`colossus: day ${day}, card ${3 * day + s} laid on board ${board} at (${x}, ${y}), ${placed.stones} stones, gauge ${placed.gauge}`);
              return;
            } catch (error) {
              if (!(error instanceof Error)) throw error; // the contract refused this try before anything was sent
            }
          }
        }
      }
    }
    throw new Error(`colossus: no tile of day ${day} could be laid`);
  };

  beforeAll(async () => {
    devnet = await connectDevnet();
    client = new PavedClient(devnet.deployment, devnet.provider as unknown as PavedRpc);
    views = client.play;
    for (const name of ["Trial", "Tournament", "Guild", "Voyage", "Masterpiece", "Colossus"] as const) {
      expect(devnet.deployment.addresses[name], `${name} in the deployment file`).not.toBe("");
    }
    alice = as(devnet.accounts[5]!);
    bob = as(devnet.accounts[6]!);
    // The week: the next one whose Masterpiece is a wonder
    week = Math.floor(((await now()) - FIRST_MONDAY) / WEEK_S) + 1;
    while (masterpieceKindOf(week) !== "wonder") week++;
    log(`devnet: ${devnet.rpcUrl}, block ${await tip()}, Alice ${alice.me.address}, Bob ${bob.me.address}, week ${week}`);
    // The one shortcut: the XP of earlier play (300, level 3), granted by the deployer made a reporter of Account
    const owner = devnet.accounts[0]!.account;
    const account = devnet.deployment.addresses.Account;
    const grant = await owner.execute(
      [
        { contractAddress: account, entrypoint: "set_reporter", calldata: [owner.address, "0x1"] },
        // `grant` takes at most 100 XP a call (`MAX_GRANT_XP`), source 3 (an attack's)
        ...[1, 2, 3].map(() => ({ contractAddress: account, entrypoint: "grant", calldata: [alice.me.address, `0x${(100n + (3n << 40n)).toString(16)}`] })),
      ],
      { tip: 0n },
    );
    await devnet.provider.waitForTransaction(grant.transaction_hash, { retryInterval: 100 });
    log("shortcut: Alice granted 300 XP (level 3) by the deployer, a reporter of Account");
  }, 120_000);

  test("Monday: the Puzzle played, the Tournament and the Joust registered, the boards opened", async () => {
    await toDay(week, 0);
    puzzleDay = await views.trial.currentDay();
    await playTrial(alice.play.trial, puzzleContext(puzzleDay), `puzzle: day ${puzzleDay}`);
    const leader = await views.trial.leader(puzzleDay);
    expect(BigInt(leader.player!)).toBe(BigInt(alice.me.address));
    log(`puzzle: day ${puzzleDay}'s leader is Alice at ${leader.score}`);

    await alice.play.tournament.register();
    await bob.play.tournament.register();
    expect((await views.tournament.entrant(alice.me.address, week)).registered).toBe(true);
    log(`tournament: Alice and Bob registered for week ${week}`);
    await expect(alice.play.tournament.register()).rejects.toMatchObject({ reason: "registered" });

    const created = await alice.play.guild.create({ name: "Alpha", emblem: 0x08000000, joinType: 1, minLevel: 0, minCrowns: 0 });
    guildId = created.guildId;
    await bob.play.guild.join(guildId);
    await alice.play.guild.register(guildId);
    const team = await views.guild.team(week, guildId);
    expect(team.registered).toBe(true);
    log(`joust: guild ${guildId} (${guildNameOf((created.events.find((e) => e.name === "GuildCreated")!.fields.name as string))}) created by Alice, joined by Bob, registered in band ${team.band}`);

    await playExpeditionDay(0);
    await playMasterpieceDay(0);

    const colossus = alice.play.colossus;
    await colossus.open(week);
    const site = await views.colossus.site(week);
    const boards = colossusBoardCount(site.rings);
    for (let board = 0; board < boards; board++) await colossus.raise(week, board);
    expect((await views.colossus.site(week)).raised).toBe(boards);
    log(`colossus: week ${week}'s site opened (${site.rings} ring(s)) and its ${boards} boards raised`);
    await placeColossusTile(0, boards);
  }, 900_000);

  test("Tuesday to Sunday: the Puzzle claimed, the Tournament drawn and its final, the Joust paired and played, the boards built", async () => {
    const boards = colossusBoardCount((await views.colossus.site(week)).rings);
    for (let day = 1; day <= 6; day++) {
      await toDay(week, day);
      if (day === 1) {
        await expect(bob.play.trial.claimPuzzle([puzzleDay])).rejects.toMatchObject({ reason: "not-winner" });
        const claimed = await alice.play.trial.claimPuzzle([puzzleDay]);
        claims.puzzle = claimed.cobbles;
        log(`puzzle: day ${puzzleDay} claimed by Alice, ${claimed.cobbles} Cobbles (Bob's claim refused: not-winner)`);
        await bob.play.tournament.draw(week);
        log(`tournament: week ${week} drawn, its word ${await views.tournament.word(week)}`);
      }
      if (day === 4) {
        await bob.play.guild.pair(week);
        log(`joust: week ${week} paired, guild ${guildId}'s opponent ${await views.guild.opponentOf(week, guildId)} (0: a bye)`);
      }
      if (day === 5) await playTrial(alice.play.trial, joustContext(week, day), "joust: Alice's game of Saturday");
      if (day === 6) {
        const place = await views.tournament.placeOf(alice.me.address, week);
        log(`tournament: Alice in group ${place.into}, bracket ${place.bracket}, seat ${place.seat} of ${place.players}`);
        await playTrial(alice.play.trial, tournamentContext(week, day), "tournament: Alice's final");
        await playTrial(bob.play.trial, tournamentContext(week, day), "tournament: Bob's final");
      }
      await playExpeditionDay(day);
      await playMasterpieceDay(day);
      await placeColossusTile(day, boards);
    }
  }, 1_800_000);

  test("the next Monday: each event claimed", async () => {
    await toDay(week + 1, 0);
    const tournament = await alice.play.tournament.claim(week);
    claims.tournament = tournament.cobbles;
    log(`tournament: claimed by Alice, round ${tournament.reached} reached, champion ${tournament.champion}, ${tournament.cobbles} Cobbles`);

    await bob.play.guild.settle(week, guildId);
    const team = await views.guild.team(week, guildId);
    const joust = await alice.play.guild.claim(week);
    claims.joust = joust.cobbles;
    log(`joust: guild ${guildId} settled (outcome ${team.outcome}, rating ${await views.guild.rating(guildId)}), Alice claimed ${joust.cobbles} Cobbles`);

    const voyage = await alice.play.voyage.claim(week);
    claims.expedition = voyage.cobbles;
    log(`expedition: total ${expedition.total}, tier ${voyage.tier} claimed, ${voyage.cobbles} Cobbles`);

    const built = await alice.play.masterpiece.claim(week);
    claims.masterpiece = built.cobbles;
    log(`masterpiece: place ${built.place}, tier ${built.tier} claimed, ${built.cobbles} Cobbles`);

    const raised = await alice.play.colossus.claim([week]);
    claims.colossus = raised.cobbles;
    log(`colossus: claimed ${raised.cobbles} Cobbles`);

    for (const [event, cobbles] of Object.entries(claims)) expect(cobbles, `${event}'s Cobbles`).toBeGreaterThan(0);
    log(`claims: ${JSON.stringify(claims)}, ${Object.values(claims).reduce((a, b) => a + b, 0)} Cobbles in all, block ${await tip()}`);
  }, 600_000);
});
