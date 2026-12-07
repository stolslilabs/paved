/**
 * The players' ranking and records on a local starknet-devnet 0.10 (#1228 part 5c): `scripts/deploy.sh devnet` deploys the
 * working tree; `Matchmaker` is not in it yet, so this test declares and deploys it from the same release build
 * (`contracts/target/release`), wired as `tests/arena.cairo` wires it (a reporter of `Missions` and `Account`), and names
 * it in the deployment file the Rust indexer reads. Its season clock starts at the next calendar season.
 *
 * Five players and an NPC village get crowns (`set_crowns`, `close_season`, ties set in one transaction and in separate
 * ones); the node's time then moves across four seasons (one with no transaction at all), so a season's end resets a count
 * that no call rolls; Alice and Bob play whole Challenge games in seasons 0, 1 and 2. After each step:
 * - `/v1/ranking/players` (every page), `/v1/ranking/players/{id}` and `/v1/ranking/among` must equal the order the
 *   contract gives: `Matchmaker.league(player).crowns` at the served block, ties by the chain order of the receipt's
 *   event that brought each to its count, then by address; no NPC, no player without a crowns event;
 * - `/v1/players/{id}/records` must equal the receipts' `Scored` of each player's games, each in the season
 *   `Matchmaker.league(..).season` gives while it is played, and its Hall of Fame `Matchmaker.league(player)` read at
 *   a block made in each season's last hour (its season checked there). A game with no discard has `Challenge.game`'s
 *   score the sum of its player's `Scored` points.
 * The contract's views are read at the tip, as the steps go: starknet-devnet 0.10 runs a call at a past block with the
 * node's current time, so a past block's season or reset cannot be read back.
 * Then a block is replaced, and a second indexer rebuilt from block 0 answers the same as the one that followed.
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
  PlayerRecordsAnswer, RankingAmongAnswer, RankingEntry, RankingPageAnswer, RankingPlaceAnswer, RecordSpan,
  SeasonStanding, StructureCategory,
} from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, Game, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_RANKING_PORT || 5086);
const API = [8814, 8815] as const;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const HOUR = 3600;
const SCORED = BigInt(hash.getSelectorFromName("Scored"));
/** The Matchmaker's events the indexer reads a village's row from (`guilds::crowns`), and the one that sets its count. */
const ROWS = new Set(["CrownsSet", "CrownsSettled", "CrownsHeld", "CrownsReleased", "OpponentDrawn", "SeasonClosed"].map((n) => BigInt(hash.getSelectorFromName(n))));
const CROWNS_SET = BigInt(hash.getSelectorFromName("CrownsSet"));
/** `types/category.cairo`'s structure types that score, in the Stats' order. */
const CATEGORIES: [number, StructureCategory][] = [[3, "City"], [2, "Road"], [1, "Forest"], [5, "Wonder"]];

/** `leagues.cairo`'s `SEASON_STARTS`: each calendar season's first second. */
const SEASON_STARTS = (() => {
  const source = readFileSync(resolve(ROOT, "contracts/src/matchmaker/leagues.cairo"), "utf8");
  const table = source.split("SEASON_STARTS: [u64; 200] = [")[1]!.split("];")[0]!;
  return table.split("\n").flatMap((line) => line.split("//")[0]!.split(",")).map((n) => n.trim()).filter(Boolean).map(Number);
})();

/** A crowns row the receipts give: its position in the chain, the village's count after it (the indexer's model). */
interface Row { block: number; index: number; count: number }
/** A `Scored` of a receipt: its block, the game's player, its type, its points. */
interface Score { block: number; player: string; category: number; points: number; season: number }

describe.skipIf(!enabled)("devnet ranking and records", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<string, { address: string; class_hash?: string }> };
  let owner: Player;
  let everyone: Player[];
  let matchmaker: string;
  let challenge: string;
  /** Season 1's first second on the clock set. */
  let start: number;
  const indexers: ChildProcess[] = [];
  /** Each village's crowns rows, from the receipts. */
  const rows = new Map<string, Row[]>();
  const scores: Score[] = [];
  /** The season under way, as `Matchmaker.league(..).season` gives it after the node's time last moved. */
  let season = 0;
  /** Each player's `Matchmaker.league` in each season's last hour, read then. */
  const standings = new Map<number, Map<string, { season: number; crowns: number; league: number }>>();
  /** Each Challenge game's player and whether it ended without a discard. */
  const games: { id: number; player: Player }[] = [];

  const send = async (p: Player, calls: { to: string; entrypoint: string; calldata: (string | number | bigint)[] }[]) => {
    const receipt: Receipt = await p.send(calls.map((c) => ({ contractAddress: c.to, entrypoint: c.entrypoint, calldata: c.calldata })));
    for (const [index, e] of receipt.events.entries()) {
      const from = BigInt(e.from_address);
      const selector = BigInt(e.keys[0]!);
      if (from === BigInt(matchmaker ?? 0) && ROWS.has(selector)) {
        const village = padded(e.keys[1]!);
        const mine = rows.get(village) ?? [];
        const count = selector === CROWNS_SET ? Number(BigInt(e.data[0]!)) : (mine.at(-1)?.count ?? 0);
        rows.set(village, [...mine, { block: receipt.block_number, index, count }]);
      }
      if (from === BigInt(challenge ?? 0) && selector === SCORED) {
        const game = games.find((g) => g.id === Number(BigInt(e.keys[1]!)))!;
        scores.push({ block: receipt.block_number, player: padded(game.player.address), category: Number(BigInt(e.data[1]!)), points: Number(BigInt(e.data[3]!)), season });
      }
    }
    return receipt;
  };
  const one = (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[] = []) => send(p, [{ to, entrypoint, calldata }]);
  /** A view at the tip. */
  const view = async (to: string, entrypoint: string, calldata: (string | bigint)[]) =>
    ((await rpc(node.url, "starknet_call", {
      request: { contract_address: to, entry_point_selector: hash.getSelectorFromName(entrypoint), calldata: calldata.map((f) => `0x${BigInt(f).toString(16)}`) },
      block_id: "latest",
    })) as string[]).map((f) => Number(BigInt(f)));
  /** `Matchmaker.league(village)` now: season, crowns, league. */
  const league = async (village: string) => {
    const [season, crowns, rank] = await view(matchmaker, "league", [village]);
    return { season: season!, crowns: crowns!, league: rank! };
  };
  const tip = async () => (await rpc(node.url, "starknet_blockNumber")) as number;
  const time = async (block: number) => ((await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: block } })) as { timestamp: number }).timestamp;
  const setTime = async (t: number) => rpc(node.url, "devnet_setTime", { time: t, generate_block: true });

  const get = async <T>(port: number, path: string): Promise<T | number> => {
    const response = await fetch(`http://127.0.0.1:${port}${path}`);
    return response.ok ? ((await response.json()) as T) : response.status;
  };
  /**
   * A route once the indexer serves the node's tip, by number and hash; its answer at that block, re-read until it is.
   * starknet-devnet 0.10 gives a block that replaces another the replaced block's hash (`paved-chain`'s `Header`: the
   * indexer tells them apart by their commitments, which the API does not serve), so a replaced block is waited for by
   * its parent first (the test below).
   */
  const ok = async <T extends { head: { number: number; hash: string } }>(port: number, path: string): Promise<T> => {
    const target = await tip();
    const { block_hash: hash } = (await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: target } })) as { block_hash: string };
    const at = (head: { number: number; hash: string }) => head.number === target && BigInt(head.hash) === BigInt(hash);
    const deadline = Date.now() + 60_000;
    for (;;) {
      const answer = await get<T>(port, path).catch(() => undefined);
      if (typeof answer === "object" && at(answer.head)) return answer;
      if (Date.now() > deadline) throw new Error(`GET ${path} on ${port}: not at block ${target} (${hash}): ${JSON.stringify(answer)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
  };

  /** The ranking the contract gives at `block`: each village with a crowns row, by `league(..).crowns`, then its key. */
  const ranking = async (block: number): Promise<RankingEntry[]> => {
    const ranked: { crowns: number; at: [number, number]; player: string }[] = [];
    for (const [player, mine] of rows) {
      if (BigInt(player) < 256n) continue; // an NPC village
      const upTo = mine.filter((r) => r.block <= block);
      if (!upTo.length) continue;
      // The first row of the last run of equal counts.
      let first = upTo.length - 1;
      while (first > 0 && upTo[first - 1]!.count === upTo.at(-1)!.count) first--;
      ranked.push({ crowns: (await league(player)).crowns, at: [upTo[first]!.block, upTo[first]!.index], player });
    }
    ranked.sort((a, b) => b.crowns - a.crowns || a.at[0] - b.at[0] || a.at[1] - b.at[1] || (a.player < b.player ? -1 : 1));
    return ranked.map((r, i) => ({ place: i + 1, player_id: r.player, crowns: r.crowns, name: null }));
  };
  const placed = (entries: RankingEntry[]) => entries.map((e, i) => ({ ...e, place: i + 1 }));

  /** A player's records the receipts and the contract give at `block` (time `now`). */
  const records = async (player: string, block: number, now: number) => {
    const span = (mine: Score[]): RecordSpan => {
      const structures = CATEGORIES.map(([id, category]) => {
        const of = mine.filter((s) => s.category === id);
        return { category, points: of.reduce((t, s) => t + s.points, 0), best: Math.max(0, ...of.map((s) => s.points)), closed: of.length };
      });
      const sum = (k: "points" | "closed") => structures.reduce((t, s) => t + s[k], 0);
      return { points: sum("points"), best: Math.max(0, ...structures.map((s) => s.best)), closed: sum("closed"), structures };
    };
    const mine = scores.filter((s) => s.player === player && s.block <= block);
    const seasons = [...new Set(mine.map((s) => s.season))].sort((a, b) => a - b);
    const current = (await league(player)).season;
    const hallOfFame: SeasonStanding[] = [];
    const firstRow = (rows.get(player) ?? []).find((r) => r.block <= block);
    for (let season = 1; season <= current && firstRow; season++) {
      const end = season === current ? now : SEASON_STARTS[SEASON_STARTS.indexOf(start) + season]! - 1;
      if ((await time(firstRow.block)) > end) continue;
      const standing = season === current ? await league(player) : standings.get(season)!.get(player)!;
      hallOfFame.push({ season, league: standing.league, crowns: standing.crowns });
    }
    return {
      player_id: player,
      season: current,
      seasons: seasons.map((season) => ({ season, ...span(mine.filter((s) => s.season === season)) })),
      all_time: span(mine),
      hall_of_fame: hallOfFame,
    };
  };

  /** Every route against the contract at the served block; the answers, for a second indexer to equal. */
  const same = async (port: number = API[0]) => {
    const first = await ok<RankingPageAnswer>(port, "/v1/ranking/players");
    const block = first.head.number;
    const expected = await ranking(block);
    const answers: unknown[] = [];
    const keep = <T extends { behind: number }>(answer: T) => {
      const { behind: _behind, ...rest } = answer;
      answers.push(rest);
      return answer;
    };
    expect({ total: first.total, entries: first.entries, next: first.next_offset }).toEqual({ total: expected.length, entries: expected, next: null });
    keep(first);
    for (let offset = 0; offset < expected.length + 2; offset += 2) {
      const page = keep(await ok<RankingPageAnswer>(port, `/v1/ranking/players?limit=2&offset=${offset}`));
      const next = offset + 2 < expected.length ? offset + 2 : null;
      expect({ total: page.total, entries: page.entries, next: page.next_offset }, `offset ${offset}`).toEqual({ total: expected.length, entries: expected.slice(offset, offset + 2), next });
    }
    const npc = padded("0x1");
    const listed = [...everyone.map((p) => padded(p.address)), npc];
    for (const player of listed) {
      const place = keep(await ok<RankingPlaceAnswer>(port, `/v1/ranking/players/${player}`));
      expect({ entry: place.entry, total: place.total }, `place of ${player}`).toEqual({ entry: expected.find((e) => e.player_id === player) ?? null, total: expected.length });
    }
    for (const among of [listed, listed.slice(1, 4), [npc]]) {
      const answer = keep(await ok<RankingAmongAnswer>(port, `/v1/ranking/among?players=${among.join(",")}`));
      expect(answer.entries, `among ${among.length}`).toEqual(placed(expected.filter((e) => among.includes(e.player_id))));
    }
    const now = await time(block);
    for (const player of listed.slice(0, -1)) {
      const answer = keep(await ok<PlayerRecordsAnswer>(port, `/v1/players/${player}/records`));
      const { version: _v, status: _s, head: _h, behind: _b, ...rest } = answer;
      expect(rest, `records of ${player}`).toEqual(await records(player, block, now));
    }
    return { expected, answers };
  };

  /** A paid Challenge game (as the scenario buys it), played to the deck's end: built where a tile fits, else discarded. */
  const play = async (p: Player) => {
    const u256 = (low: bigint, high: bigint) => low + (high << 128n);
    const economy = deployment.contracts.Economy!.address;
    const [token, low, high] = await p.call(challenge, "entry_price");
    await one(p, `0x${token!.toString(16)}`, "approve", [challenge, u256(low!, high!), 0]);
    const quote = await p.call(economy, "quote", [1]);
    const swap = await p.call(economy, "quote_swap", [quote[2]!, quote[3]!]);
    const minOut = (u256(swap[0]!, swap[1]!) * 99n) / 100n;
    const receipt = await one(p, challenge, "spawn", [1, 0, minOut & (2n ** 128n - 1n), minOut >> 128n]);
    const spawned = receipt.events.find((e) => BigInt(e.from_address) === BigInt(challenge) && e.keys.length === 3)!;
    const id = Number(BigInt(spawned.keys[1]!));
    games.push({ id, player: p });
    const game = new Game(p, challenge, id);
    // `Game` sends through the player: its receipts' `Scored` are read back from the blocks below.
    const from = await tip();
    for (;;) {
      if (!(await game.build()) && !(await game.discard())) break;
      if ((await p.call(challenge, "game", [id]))[5] === 1n) break;
    }
    if ((await p.call(challenge, "game", [id]))[5] !== 1n) await one(p, challenge, "surrender", [id]);
    const to = await tip();
    for (let block = from + 1; block <= to; block++) {
      if (scores.some((s) => s.block === block)) continue; // the surrender's, read by `send`
      const { transactions } = (await rpc(node.url, "starknet_getBlockWithReceipts", { block_id: { block_number: block } })) as {
        transactions: { receipt: { events: { from_address: string; keys: string[]; data: string[] }[] } }[];
      };
      for (const { receipt } of transactions) {
        for (const e of receipt.events) {
          if (BigInt(e.from_address) !== BigInt(challenge) || BigInt(e.keys[0]!) !== SCORED) continue;
          scores.push({ block, player: padded(p.address), category: Number(BigInt(e.data[1]!)), points: Number(BigInt(e.data[3]!)), season });
        }
      }
    }
    const state = await p.call(challenge, "game", [id]);
    const mine = scores.filter((s) => s.block > from - 1 && s.block <= to);
    if (state[8] === 0n) expect(Number(state[4]), `game ${id}'s score`).toBe(mine.reduce((t, s) => t + (s.player === padded(p.address) ? s.points : 0), 0));
    expect(mine.length, `game ${id} closed a structure`).toBeGreaterThan(0);
    return mine.length;
  };
  /** Moves the node's time to `t` (a block made then), and reads the season under way. */
  const moveTo = async (t: number) => {
    await setTime(t);
    season = (await league(owner.address)).season;
  };
  /** Makes a block in the last hour of season `ending`, and keeps every player's standing then. */
  const endSeason = async (ending: number) => {
    await moveTo(SEASON_STARTS[SEASON_STARTS.indexOf(start) + ending]! - HOUR);
    expect(season).toBe(ending);
    const then = new Map<string, { season: number; crowns: number; league: number }>();
    for (const p of everyone) then.set(padded(p.address), await league(p.address));
    standings.set(ending, then);
  };
  const enterSeason = async (entering: number) => {
    await moveTo(SEASON_STARTS[SEASON_STARTS.indexOf(start) + entering - 1]! + HOUR);
    expect(season).toBe(entering);
  };

  const startIndexer = (name: string, port: number) => {
    const log = openSync(join(work, `${name}.log`), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(port), "--deployment", join(work, "devnet.json")];
    indexers.push(spawn(BIN, [...flags, "--db", join(work, `${name}.db`), "--poll", "200", "--rate", "0", "--no-names"], { stdio: ["ignore", log, log] }));
    closeSync(log);
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-ranking-"));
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
    deployment = JSON.parse(readFileSync(join(work, "devnet.json"), "utf8"));
    const all = await players(node.url, 6);
    owner = all[0]!;
    everyone = all.slice(1);
    const { Account: account, Missions: missions, MockVrfProvider: provider, Challenge, Faucet } = deployment.contracts;
    challenge = Challenge!.address;
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const done = await owner.account.declareAndDeploy(
      { contract: read("Matchmaker", "contract_class"), casm: read("Matchmaker", "compiled_contract_class"), constructorCalldata: [owner.address, missions!.address, account!.address, provider!.address] },
      { tip: 0n },
    );
    await new RpcProvider({ nodeUrl: node.url }).waitForTransaction(done.deploy.transaction_hash);
    matchmaker = done.deploy.contract_address;
    deployment.contracts.Matchmaker = { address: matchmaker, class_hash: String(done.declare.class_hash) };
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    await one(owner, matchmaker, "set_operator", [owner.address, 1]);
    await one(owner, missions!.address, "set_reporter", [matchmaker, 1]);
    await one(owner, account!.address, "set_reporter", [matchmaker, 1]);
    const now = await time(await tip());
    start = SEASON_STARTS.find((s) => s > now + HOUR)!;
    await one(owner, matchmaker, "set_season_clock", [start]);
    for (const p of everyone) await one(p, Faucet!.address, "mint", [p.address, 100_000_000n, 0]);
    startIndexer("a", API[0]);
  }, 3_000_000); // the deploy builds and declares every class

  afterAll(() => {
    for (const indexer of indexers) indexer.kill("SIGTERM");
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("crowns over four seasons, ties, an NPC, Challenge games in three seasons: every answer equals the contract's state and the receipts", async () => {
    const [alice, bob, carol, dave, erin] = everyone as [Player, Player, Player, Player, Player];
    const at = (p: Player, crowns: number) => ({ to: matchmaker, entrypoint: "set_crowns", calldata: [p.address, crowns] });
    // Season 0 (the clock not started): Erin never joins; Bob, Carol and Dave tie, Carol and Dave in one transaction.
    for (const p of [alice, bob, carol, dave]) await one(owner, matchmaker, "join", [p.address]);
    expect((await same()).expected).toEqual([]);
    await send(owner, [at(alice, 1200)]);
    await send(owner, [at(bob, 800)]);
    await send(owner, [at(dave, 800), at(carol, 800)]);
    await one(owner, matchmaker, "set_npc", [1, 9000]);
    const closed0 = await play(alice);
    let { expected } = await same();
    expect(expected.map((e) => [e.player_id, e.crowns])).toEqual([[alice, 1200], [bob, 800], [dave, 800], [carol, 800]].map(([p, c]) => [padded((p as Player).address), c]));

    // Season 1: Alice above the reset, Bob at it; Carol's season closed by its call; games of Bob and Alice.
    await enterSeason(1);
    await send(owner, [at(alice, 7000)]);
    await send(owner, [at(bob, 5000)]);
    await one(dave, matchmaker, "close_season", [carol.address]);
    const closed1 = (await play(bob)) + (await play(alice));
    expected = (await same()).expected;
    expect(expected.slice(0, 2).map((e) => e.crowns)).toEqual([7000, 5000]);
    await endSeason(1);

    // Season 2: no call rolls Alice, whose count comes back to 5,000: she is placed by her event, before Bob's.
    await enterSeason(2);
    expected = (await same()).expected;
    expect(expected.slice(0, 2).map((e) => [e.player_id, e.crowns])).toEqual([[padded(alice.address), 5000], [padded(bob.address), 5000]]);
    await send(owner, [at(dave, 5000)]);
    const closed2 = await play(alice);
    await same();
    await endSeason(2);

    // Season 3 passes with one block, made at its end; season 4: Erin joins and gets crowns.
    await endSeason(3);
    await enterSeason(4);
    await one(owner, matchmaker, "join", [erin.address]);
    await send(owner, [at(erin, 2500)]);
    const before = await same();
    const records = before.answers.filter((a): a is PlayerRecordsAnswer => typeof a === "object" && a !== null && "hall_of_fame" in a);
    const aliceRecords = records.find((r) => r.player_id === padded(alice.address))!;
    expect(aliceRecords.hall_of_fame.map((s) => [s.season, s.crowns])).toEqual([[1, 7000], [2, 5000], [3, 5000], [4, 5000]]);
    expect(aliceRecords.seasons.map((s) => s.season)).toEqual([0, 1, 2]);
    expect(scores.length).toBe(closed0 + closed1 + closed2);

    // Erin's block is replaced by one that gives her fewer crowns.
    // The indexer first goes back to its parent (Erin, with no crowns event left, out of the ranking), then follows the
    // replacement as a new block.
    const back = await tip();
    const hashOf = async (n: number) => ((await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: n } })) as { block_hash: string }).block_hash;
    const abortedHash = await hashOf(back);
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: back } });
    for (const [player, mine] of rows) rows.set(player, mine.filter((r) => r.block < back));
    expected = (await same()).expected;
    expect(expected.map((e) => e.player_id)).not.toContain(padded(erin.address));
    const replaced = await send(owner, [at(erin, 900)]);
    expect(replaced.block_number).toBe(back);
    expected = (await same()).expected;
    expect(expected.find((e) => e.player_id === padded(erin.address))!.crowns).toBe(900);
    const rewinds = readFileSync(join(work, "a.log"), "utf8").split("\n").filter((line) => line.includes("rewind"));
    console.log(
      `ranking and records on devnet: ${expected.length} players ranked, ${scores.length} structures closed in ${games.length} ` +
        `Challenge games over seasons 0 to 2, head block ${back}; block ${back} aborted (hash ${abortedHash}) and replaced ` +
        `(hash ${await hashOf(back)}); the indexer's rewinds:\n${rewinds.join("\n")}`,
    );
  });

  test("an indexer rebuilt from block 0 answers what the one that followed answers", async () => {
    const followed = await same();
    const started = Date.now();
    startIndexer("b", API[1]);
    const rebuilt = await same(API[1]);
    console.log(`a second indexer rebuilt from block 0 caught up and answered every route in ${Date.now() - started} ms`);
    expect(rebuilt.answers).toEqual(followed.answers);
  });
});
