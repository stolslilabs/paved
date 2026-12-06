/**
 * The guilds' lists on a local starknet-devnet 0.10 (#1230 part 2c): `scripts/deploy.sh devnet` deploys the working tree;
 * `Guild` and `Matchmaker` are not in it yet, so this test declares and deploys both from the same release build
 * (`contracts/target/release`), wires `Guild` to `Account` (the levels) and `Matchmaker` (the crowns), and names them in the
 * deployment file the Rust indexer reads. Four players create a guild each (Open, By request, Invite only, Open), with
 * crowns set by the owner; then a player joins, leaves, a guild disbands, a leader joins another, crowns change, and a week
 * passes. After each step every list is rebuilt from the contracts (`Guild.guild`, `Guild.membership`, `Guild.guild_of_name`,
 * `Account.player_level`, `Matchmaker.league`, and each Guild event's block time for the activity) through game-core's rules
 * (`searchGuilds`, `filterGuilds`, `suggestGuilds`, `rankGuilds`, `guildPlace`), and the indexer's `/v1/guilds` (by name, by
 * tag, empty, with each filter), `/v1/guilds/suggestions`, `/v1/guilds/ranking` and `/v1/guilds/{id}/place` must equal it.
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
  ApiHead, GuildListingRow, GuildPlaceAnswer, GuildRankingAnswer, GuildSearchAnswer, GuildSuggestionsAnswer, HeadAnswer,
} from "../../../chain/src/wire.ts";
import {
  type GuildCandidate, type GuildFilters, type GuildJoinType, type GuildListing, filterGuilds, guildPlace, guildTag,
  rankGuilds, searchGuilds, suggestGuilds,
} from "../../../game-core/src/social/guild.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_GUILD_LISTS_PORT || 5083);
const API_PORT = 8800;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const RELEASE = resolve(ROOT, "contracts/target/release");
const EMBLEM = 0x04020103;
const WEEK = 7 * 86_400;
const JOIN_TYPES: GuildJoinType[] = ["open", "request", "invite"];
const NONCE_RAISED = hash.getSelectorFromName("NonceRaised");
const felt = (text: string) => BigInt(`0x${Buffer.from(text).toString("hex")}`);

type Listing = GuildListing & { row: GuildListingRow };

describe.skipIf(!enabled)("devnet guild lists", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let deployment: { contracts: Record<string, { address: string; class_hash?: string }> };
  let owner: Player;
  let everyone: Player[];
  let guild: string;
  let matchmaker: string;
  let account: string;
  let indexer: ChildProcess | undefined;
  /** Each guild's name as created, by ID: no slot keeps it (the client reads it from the creation's event). */
  const names = new Map<number, string>();
  /** Each Guild event's guild and block time, as the receipts give them (`NonceRaised` names no guild). */
  const events: { guild: number; time: number }[] = [];
  const send = async (p: Player, to: string, entrypoint: string, calldata: (string | number | bigint)[] = []) => {
    const receipt: Receipt = await p.send({ contractAddress: to, entrypoint, calldata });
    const mine = receipt.events.filter((e) => BigInt(e.from_address) === BigInt(guild ?? 0) && BigInt(e.keys[0]!) !== BigInt(NONCE_RAISED));
    if (mine.length) {
      const block = await rpc(node.url, "starknet_getBlockWithTxHashes", { block_id: { block_number: receipt.block_number } });
      for (const e of mine) events.push({ guild: Number(e.keys[1]), time: block.timestamp });
    }
    return receipt;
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
  const ok = async <T>(path: string): Promise<T> => {
    const answer = await route<T>(path);
    if (typeof answer === "number") throw new Error(`GET ${path}: ${answer}`);
    return answer;
  };
  const crowns = async (p: Player) => Number((await owner.call(matchmaker, "league", [p.address]))[1]);
  /** A player as the rules read them: `Account.player_level`, `Matchmaker.league`, `Guild.membership`. */
  const candidate = async (p: Player): Promise<GuildCandidate> => {
    const [, level] = await owner.call(account, "player_level", [p.address]);
    const [id] = await owner.call(guild, "membership", [p.address]);
    return { level: Number(level), crowns: await crowns(p), guild: Number(id) || null };
  };
  /** The live guilds from the contracts, by ID, their activity the events of the week before `head`'s time. */
  const listings = async (head: ApiHead): Promise<Listing[]> => {
    const count = Number((await owner.call(guild, "guild_count"))[0]);
    const scores = new Map<number, number>();
    for (const p of everyone) {
      const { guild: id, crowns } = await candidate(p);
      if (id) scores.set(id, (scores.get(id) ?? 0) + crowns);
    }
    const found: Listing[] = [];
    for (let id = 1; id <= count; id++) {
      const [live, ranks, joinType, minLevel, minCrowns, emblem] = (await owner.call(guild, "guild", [id])).map(Number);
      if (!live) continue;
      const name = names.get(id)!;
      expect(Number((await owner.call(guild, "guild_of_name", [felt(name)]))[0])).toBe(id);
      const members = 1 + [0, 1, 2, 3].reduce((sum, rank) => sum + ((ranks! >> (8 * rank)) & 0xff), 0);
      const score = scores.get(id) ?? 0;
      const active = events.filter((e) => e.guild === id && e.time > head.timestamp - WEEK).length;
      const row = { guild_id: id, name, emblem: emblem!, join_type: joinType!, min_level: minLevel!, min_crowns: minCrowns!, members, score, active };
      found.push({ id, name, joinType: JOIN_TYPES[joinType! - 1]!, requirements: { level: minLevel!, crowns: minCrowns! }, members, score, active, row });
    }
    return found;
  };
  const rows = (guilds: Listing[]) => guilds.map((g) => g.row);
  /** Every list against the contracts' state: the searches, each player's suggestions, the ranking, each guild's place. */
  const same = async () => {
    const ranking = await ok<GuildRankingAnswer>("/v1/guilds/ranking");
    const all = await listings(ranking.head);
    expect(ranking.guilds).toEqual(rows(rankGuilds(all)));
    const searches: [string, GuildFilters, Listing[]][] = [];
    const meets = await candidate(everyone[4]!);
    for (const [q, f] of [["", {}], ["mill", {}], ["MILL ", { joinType: "open" }], ["pond", {}], ["stone", { maxMembers: 1 }]] as const) {
      const base = q.trim() ? searchGuilds(all, q, all.length) : rankGuilds(all, all.length);
      searches.push([q, f, base]);
      searches.push([q, { ...f, meets }, base], [q, { ...f, minMembers: 2 }, base]);
    }
    for (const g of all) searches.push([`#${guildTag(g.id).toLowerCase()}`, {}, searchGuilds(all, `#${guildTag(g.id)}`)]);
    for (const [q, f, base] of searches) {
      const params = new URLSearchParams({ q });
      if (f.joinType) params.set("join_type", String(JOIN_TYPES.indexOf(f.joinType) + 1));
      if (f.meets) params.set("meets", padded(everyone[4]!.address));
      if (f.minMembers !== undefined) params.set("min_members", String(f.minMembers));
      if (f.maxMembers !== undefined) params.set("max_members", String(f.maxMembers));
      const answer = await ok<GuildSearchAnswer>(`/v1/guilds?${params}`);
      expect(answer.guilds, `/v1/guilds?${params}`).toEqual(rows(filterGuilds(base, f).slice(0, 30)));
    }
    for (const p of everyone) {
      const answer = await ok<GuildSuggestionsAnswer>(`/v1/guilds/suggestions?player=${padded(p.address)}`);
      expect(answer.guilds, `suggestions of ${p.address}`).toEqual(rows(suggestGuilds(all, await candidate(p))));
    }
    for (let id = 1; id <= names.size; id++) {
      const place = guildPlace(all, id);
      const answer = await route<GuildPlaceAnswer>(`/v1/guilds/${id}/place`);
      expect(typeof answer === "number" ? answer : { place: answer.place, guild: answer.guild }).toEqual(
        place ? { place: place.place, guild: place.guild.row } : 404,
      );
    }
    return all;
  };

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-guild-lists-"));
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
    const all = await players(node.url, 6);
    owner = all[0]!;
    everyone = all.slice(1);
    const { Account, Missions: missions, MockVrfProvider: provider } = deployment.contracts;
    account = Account!.address;
    const read = (name: string, suffix: string) => JSON.parse(readFileSync(join(RELEASE, `paved_${name}.${suffix}.json`), "utf8"));
    const made = async (name: string, constructorCalldata: string[]) => {
      const done = await owner.account.declareAndDeploy(
        { contract: read(name, "contract_class"), casm: read(name, "compiled_contract_class"), constructorCalldata },
        { tip: 0n },
      );
      await new RpcProvider({ nodeUrl: node.url }).waitForTransaction(done.deploy.transaction_hash);
      deployment.contracts[name] = { address: done.deploy.contract_address, class_hash: String(done.declare.class_hash) };
      return done.deploy.contract_address;
    };
    guild = await made("Guild", [owner.address]);
    matchmaker = await made("Matchmaker", [owner.address, missions!.address, account, provider!.address]);
    writeFileSync(join(work, "devnet.json"), JSON.stringify(deployment, null, 2));
    await send(owner, guild, "set_account", [account]);
    await send(owner, guild, "set_matchmaker", [matchmaker]);
    await send(owner, matchmaker, "set_operator", [owner.address, 1]);
    await send(owner, account, "set_reporter", [owner.address, 1]);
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

  test("four guilds through joins, a leave, a disband, crowns and a week: every list equals the contracts' state by game-core's rules", async () => {
    const [alice, bob, carol, dave, erin] = everyone as [Player, Player, Player, Player, Player];
    // Level 2 for the four leaders (100 XP of an attack, granted by the owner); Erin stays at level 1.
    for (const p of [alice, bob, carol, dave]) await send(owner, account, "grant", [p.address, 100n + (3n << 40n)]);
    for (const [p, n] of [[alice, 300], [bob, 800], [carol, 1200], [dave, 0], [erin, 400]] as const) {
      await send(owner, matchmaker, "join", [p.address]);
      if (n) await send(owner, matchmaker, "set_crowns", [p.address, n]);
    }
    expect(await same()).toEqual([]);

    // [name, join type, minimum level, minimum crowns]
    const created = [["The Mill", 1, 2, 0], ["Mill Pond", 2, 1, 500], ["Old Stone", 3, 1, 0], ["Millwrights", 1, 1, 0]] as const;
    for (const [i, p] of [alice, bob, carol, dave].entries()) {
      const [name, joinType, level, minCrowns] = created[i]!;
      await send(p, guild, "create", [felt(name), EMBLEM, joinType, level, minCrowns]);
      names.set(i + 1, name);
    }
    const four = await same();
    expect(rankGuilds(four).map((g) => g.id)).toEqual([3, 2, 1, 4]);
    expect(searchGuilds(four, "mill").map((g) => g.id)).toEqual([2, 4, 1]);

    await send(erin, guild, "join", [4]);
    expect((await same()).find((g) => g.id === 4)).toMatchObject({ members: 2, score: 400, active: 2 });
    await send(erin, guild, "leave");
    await send(dave, guild, "disband", [felt("Millwrights")]);
    expect((await same()).map((g) => g.id)).toEqual([1, 2, 3]);
    await send(dave, guild, "join", [1]);
    await send(owner, matchmaker, "set_crowns", [erin.address, 600]); // Erin now meets Mill Pond's 500
    expect((await same()).find((g) => g.id === 1)).toMatchObject({ members: 2, score: 300 });

    // A week later no guild is active: the suggestions go by score alone.
    await rpc(node.url, "devnet_increaseTime", { time: WEEK + 60 });
    await rpc(node.url, "devnet_createBlock");
    expect((await same()).map((g) => g.active)).toEqual([0, 0, 0]);
  });
});
