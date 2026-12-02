import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { hash } from "starknet";
import { describe, expect, test } from "vitest";
import {
  DecodeError,
  EMITTERS,
  FILTERED,
  IGNORED,
  SELECTORS,
  canonical,
  decode,
  padded,
  SKIN_PLANS,
  unpackSkins,
} from "./events.ts";
import { MAX_TOURNAMENT_ID } from "./api.ts";
import { ev, raw, skinWord } from "./testing/fake-node.ts";

type AbiItem = {
  type: string;
  kind?: string;
  name: string;
  members?: { name: string; type: string; kind: string }[];
};

const abiPath = (name: string) => resolve(import.meta.dirname, `../../../contracts/abis/${name}.json`);
const abi = (name: string): AbiItem[] => JSON.parse(readFileSync(abiPath(name), "utf8"));

/** The contract whose ABI declares the quest and achievement events: `Missions` since #1182 (`Setup` since D-24 before). */
const QUESTS = "Missions";
/**
 * The contracts whose ABIs are committed: every event of each is known. The past ones (Tutorial and Lobby with D-21 and
 * D-24, Setup with #1182) have no ABI in the tree any more; their events stay known by name. Avatar's are fetched by
 * selector (`FILTERED`): only those reach the decoder.
 */
const CONTRACTS = ["Challenge", "Account", "Missions", "Economy", "Collection"];

/** The event structs of a contract's ABI that `paved::events` declares (the ones the indexer may meet). */
const pavedEvents = (name: string) =>
  abi(name).filter(
    (item) => item.type === "event" && item.kind === "struct" && item.name.startsWith("paved::events::"),
  );

const shortOf = (item: AbiItem) => item.name.split("::").at(-1)!;

describe("the ABIs", () => {
  test("every event of every contract is indexed or ignored, with the selector of its name", () => {
    // Lobby ran inside Challenge and Tutorial by library call: its events came from their addresses. A past contract's events
    // stay known, so that a replay of an old history never halts.
    for (const contract of CONTRACTS) {
      const items = abi(contract).filter((item) => item.type === "event" && item.kind === "struct");
      expect(items.length).toBeGreaterThan(0);
      for (const item of items) {
        const name = shortOf(item);
        const known = name in EMITTERS || (IGNORED as readonly string[]).includes(name);
        expect(known, `${contract}.${name}`).toBe(true);
        expect(SELECTORS[name as keyof typeof SELECTORS]).toBe(canonical(hash.getSelectorFromName(name)));
      }
    }
  });

  test("the keys and data of the game events are the ABI's, in order", () => {
    const shapes = {
      GameSpawned: { keys: ["game_id", "player_id"], data: ["mode", "day_id", "start_time", "price"] },
      GameOver: { keys: ["game_id", "player_id", "day_id"], data: ["mode", "score", "start_time", "end_time"] },
    };
    for (const contract of ["Challenge"]) {
      for (const item of pavedEvents(contract)) {
        const shape = shapes[shortOf(item) as keyof typeof shapes];
        if (!shape) continue;
        expect(item.members!.filter((m) => m.kind === "key").map((m) => m.name)).toEqual(shape.keys);
        expect(item.members!.filter((m) => m.kind === "data").map((m) => m.name)).toEqual(shape.data);
      }
    }
  });

  test("Challenge declares the game events; PlayerCreated is a past event, known by name and skipped (D-25 (E))", () => {
    const names = (contract: string) => pavedEvents(contract).map(shortOf);
    expect(names("Challenge")).toEqual(expect.arrayContaining(["GameSpawned", "GameOver"]));
    // D-23b removed it from the event enum: no committed ABI declares it any more.
    for (const contract of CONTRACTS) expect(names(contract), contract).not.toContain("PlayerCreated");
    expect(EMITTERS.GameSpawned).toEqual(["challenge"]);
    expect(EMITTERS.GameOver).toEqual(["challenge"]);
    expect("PlayerCreated" in EMITTERS).toBe(false);
    expect((IGNORED as readonly string[]).includes("PlayerCreated")).toBe(true);
    expect(SELECTORS.PlayerCreated).toBe(canonical(hash.getSelectorFromName("PlayerCreated")));
    // From any source still read (the game contract's ABI declared it until D-23b), whatever its shape: skipped, never a halt.
    for (const source of ["challenge", "setup", "economy", "collection"] as const) {
      const e = ev.pastCreated(source, 0x1234, 0x416461);
      expect(decode(source, e.keys, e.data), source).toBeNull();
      expect(decode(source, [SELECTORS.PlayerCreated], []), source).toBeNull();
    }
  });

  test("Challenge's pause events (G4) are known by name and skipped, from any source, whatever their shape", () => {
    for (const name of ["GuardianSet", "SpawnPaused", "SpawnUnpaused"] as const) {
      expect((IGNORED as readonly string[]).includes(name), name).toBe(true);
      expect(name in EMITTERS, name).toBe(false);
      expect(SELECTORS[name]).toBe(canonical(hash.getSelectorFromName(name)));
      for (const source of ["challenge", "setup", "economy", "collection"] as const) {
        expect(decode(source, [SELECTORS[name]], []), `${name} ${source}`).toBeNull();
        expect(decode(source, [SELECTORS[name]], ["0x1"]), `${name} ${source}`).toBeNull();
      }
    }
  });

  test("Challenge emits the wiring, EconomySet and CollectionSet, Account its EconomySet, with the address in the data (#1182)", () => {
    expect(EMITTERS.EconomySet).toEqual(["challenge", "account", "setup"]);
    expect(EMITTERS.CollectionSet).toEqual(["challenge", "setup"]);
    const wiring = (contract: string) =>
      abi(contract).filter(
        (item) => item.type === "event" && item.kind === "struct" && ["EconomySet", "CollectionSet"].includes(shortOf(item)),
      );
    expect(CONTRACTS.filter((contract) => wiring(contract).length > 0)).toEqual(["Challenge", "Account"]);
    const shapes = (contract: string) =>
      wiring(contract)
        .map((item) => [shortOf(item), item.members!.map((m) => [m.name, m.kind, m.type.split("::").at(-1)])])
        .sort();
    expect(shapes("Challenge")).toEqual([
      ["CollectionSet", [["collection", "data", "ContractAddress"]]],
      ["EconomySet", [["economy", "data", "ContractAddress"]]],
    ]);
    expect(shapes("Account")).toEqual([["EconomySet", [["economy", "data", "ContractAddress"]]]]);
  });
});

describe("the quest and achievement events (quiver 0.2.0)", () => {
  const quiver = (contract: string, name: string) =>
    abi(contract).find((item) => item.type === "event" && item.kind === "struct" && shortOf(item) === name)!;
  const members = (contract: string, name: string, kind: string) =>
    quiver(contract, name).members!.filter((m) => m.kind === kind).map((m) => `${m.name}: ${m.type.split("::").at(-1)}`);

  test("their keys and data are the ABI's, in the order the decoder reads them", () => {
    expect(members(QUESTS, "QuestDefined", "key")).toEqual(["quest_id: u32"]);
    // schedule (start, end, duration, interval), then the tasks span, then the conditions span
    expect(members(QUESTS, "QuestDefined", "data")).toEqual([
      "schedule: QuestSchedule",
      "tasks: QuestTask>",
      "conditions: u32>",
    ]);
    expect(members(QUESTS, "QuestProgressed", "key")).toEqual(["player_id: felt252", "task_id: u32"]);
    expect(members(QUESTS, "QuestProgressed", "data")).toEqual(["count: u32"]);
    expect(members(QUESTS, "QuestRetired", "key")).toEqual(["quest_id: u32"]);
    expect(members(QUESTS, "AchievementDefined", "key")).toEqual(["achievement_id: u32"]);
    expect(members(QUESTS, "AchievementDefined", "data").map((m) => m.split(":")[0])).toEqual(["window", "tasks", "points"]);
    expect(members(QUESTS, "AchievementDefined", "data").at(-1)).toBe("points: u16");
    expect(members(QUESTS, "AchievementProgressed", "key")).toEqual(["player_id: felt252", "task_id: u32"]);
    expect(members(QUESTS, "AchievementProgressed", "data")).toEqual(["count: u32"]);
    expect(members(QUESTS, "AchievementRetired", "key")).toEqual(["achievement_id: u32"]);
    // the structs the decoder flattens: schedule, window, task
    const structs = Object.fromEntries(
      abi(QUESTS)
        .filter((item) => item.type === "struct")
        .map((item) => [item.name.split("::").at(-1), item.members!.map((m) => `${m.name}: ${m.type.split("::").at(-1)}`)]),
    );
    expect(structs.QuestSchedule).toEqual(["start: u64", "end: u64", "duration: u32", "interval: u32"]);
    expect(structs.AchievementWindow).toEqual(["start: u64", "end: u64"]);
    expect(structs.QuestTask).toEqual(["task_id: u32", "total: u32"]);
    expect(structs.AchievementTask).toEqual(["task_id: u32", "total: u32"]);
  });

  test("Missions declares all six and is their only emitter (D-24, #1182; the past Setup before it)", () => {
    for (const name of ["QuestDefined", "QuestProgressed", "QuestRetired", "AchievementDefined", "AchievementProgressed", "AchievementRetired"] as const) {
      expect(quiver(QUESTS, name), name).toBeDefined();
      expect(EMITTERS[name], name).toEqual(["missions", "setup"]);
      expect((IGNORED as readonly string[]).includes(name), name).toBe(false);
    }
    // set_reporter emits both reporter events: known, not indexed.
    for (const name of ["QuestReporterSet", "AchievementReporterSet"]) {
      expect((IGNORED as readonly string[]).includes(name), name).toBe(true);
    }
  });

  test("QuestDefined", () => {
    const e = ev.questDefined(4, { start: 172800, end: 0, duration: 86400, interval: 86400, tasks: [[3, 3000]], conditions: [1, 2] });
    expect(decode("setup", e.keys, e.data)).toEqual({
      name: "QuestDefined",
      questId: 4,
      start: 172800n,
      end: 0n,
      duration: 86400,
      interval: 86400,
      tasks: [{ taskId: 3, total: 3000 }],
      conditions: [1, 2],
    });
    const three = ev.questDefined(1, { tasks: [[1, 1], [2, 2], [3, 3]] });
    expect(decode("setup", three.keys, three.data)).toMatchObject({ tasks: [{ taskId: 1 }, { taskId: 2 }, { taskId: 3 }] });
  });

  test("progress events", () => {
    const quest = ev.questProgressed(0x1234, 3, 1450);
    expect(decode("setup", quest.keys, quest.data)).toEqual({ name: "QuestProgressed", playerId: 0x1234n, taskId: 3, count: 1450 });
    const e = ev.achievementProgressed(0x1234, 5, 2);
    expect(decode("setup", e.keys, e.data)).toEqual({ name: "AchievementProgressed", playerId: 0x1234n, taskId: 5, count: 2 });
  });

  test("the tutorial claim is Setup's AchievementProgressed of task 10, count 1 (D-21)", () => {
    const claim = ev.tutorialClaimed(0x1234);
    expect(decode("setup", claim.keys, claim.data)).toEqual({ name: "AchievementProgressed", playerId: 0x1234n, taskId: 10, count: 1 });
  });

  test("from Challenge's address the six are past events: skipped, never a halt (P-51 ruling 5)", () => {
    for (const e of [
      ev.questDefined(1, { source: "challenge" }),
      ev.questProgressed(0x1234, 3, 1, "challenge"),
      ev.questRetired(1, "challenge"),
      ev.achievementDefined(1, { source: "challenge" }),
      ev.achievementProgressed(0x1234, 10, 1, "challenge"),
      ev.achievementRetired(1, "challenge"),
    ]) {
      expect(decode("challenge", e.keys, e.data)).toBeNull();
    }
  });

  test("AchievementDefined and the retirements", () => {
    const e = ev.achievementDefined(9, { start: 0, end: 0, tasks: [[8, 1]], points: 50 });
    expect(decode("setup", e.keys, e.data)).toEqual({
      name: "AchievementDefined",
      achievementId: 9,
      start: 0n,
      end: 0n,
      tasks: [{ taskId: 8, total: 1 }],
      points: 50,
    });
    const quest = ev.questRetired(2);
    expect(decode("setup", quest.keys, quest.data)).toEqual({ name: "QuestRetired", questId: 2 });
    const achievement = ev.achievementRetired(3);
    expect(decode("setup", achievement.keys, achievement.data)).toEqual({ name: "AchievementRetired", achievementId: 3 });
  });

  test("a wrong emitter, shape, span length or width is a DecodeError", () => {
    const defined = ev.questDefined(1);
    expect(() => decode("economy", defined.keys, defined.data)).toThrow(DecodeError); // Economy defines nothing
    const quest = ev.questProgressed(1, 1, 1);
    expect(() => decode("economy", quest.keys, quest.data)).toThrow(DecodeError);
    expect(() => decode("collection", quest.keys, quest.data)).toThrow(DecodeError);
    expect(() => decode("setup", quest.keys, [...quest.data, "0x1"])).toThrow(DecodeError);
    expect(() => decode("setup", quest.keys.slice(0, 2), quest.data)).toThrow(DecodeError);
    expect(() => decode("setup", [quest.keys[0]!, quest.keys[1]!, "0x0"], quest.data)).toThrow(DecodeError); // task id 0
    const wide = ev.questProgressed(1, 1, 2 ** 32);
    expect(() => decode("setup", wide.keys, wide.data)).toThrow(DecodeError);
    // spans: a length that does not match the data, no task, too many tasks or conditions
    expect(() => decode("setup", defined.keys, [...defined.data, "0x1"])).toThrow(DecodeError);
    expect(() => decode("setup", defined.keys, defined.data.slice(0, -1))).toThrow(DecodeError);
    const none = ev.questDefined(1, { tasks: [] });
    expect(() => decode("setup", none.keys, none.data)).toThrow(DecodeError);
    const four = ev.questDefined(1, { tasks: [[1, 1], [2, 1], [3, 1], [4, 1]] });
    expect(() => decode("setup", four.keys, four.data)).toThrow(DecodeError);
    const eight = ev.questDefined(1, { conditions: [1, 2, 3, 4, 5, 6, 7, 8] });
    expect(() => decode("setup", eight.keys, eight.data)).toThrow(DecodeError);
    const zero = ev.questDefined(1, { tasks: [[0, 1]] });
    expect(() => decode("setup", zero.keys, zero.data)).toThrow(DecodeError);
    const points = ev.achievementDefined(1, { points: 65536 });
    expect(() => decode("setup", points.keys, points.data)).toThrow(DecodeError); // u16
    const above = ev.questDefined(1, { start: 2 ** 60 });
    expect(() => decode("setup", above.keys, above.data)).toThrow(DecodeError); // above 2^53
    const retired = ev.questRetired(1);
    expect(() => decode("setup", retired.keys, ["0x1"])).toThrow(DecodeError);
  });
});

describe("decode", () => {
  test("GameSpawned", () => {
    const e = ev.spawned("challenge", 7, 0x1234, { day: 20733, start: 1791869000, price: 9 });
    expect(decode("challenge", e.keys, e.data)).toEqual({
      name: "GameSpawned",
      gameId: 7,
      playerId: 0x1234n,
      mode: 1,
      dayId: 20733n,
      startTime: 1791869000n,
      price: 9n,
    });
  });

  test("GameOver", () => {
    const e = ev.over("challenge", 55, 0x1234, 64);
    expect(decode("challenge", e.keys, e.data)).toEqual({
      name: "GameOver",
      gameId: 55,
      playerId: 0x1234n,
      dayId: 100n,
      mode: 1,
      score: 64,
      startTime: 1000000n,
      endTime: 1000500n,
    });
    // Only Challenge plays: a game event from Setup is a contract change the indexer was not told about.
    expect(() => decode("setup", e.keys, e.data)).toThrow(DecodeError);
  });

  test("an event that is known and not indexed is skipped", () => {
    const e = ev.built("challenge", 1);
    expect(decode("challenge", e.keys, e.data)).toBeNull();
  });

  test("an unknown selector, a missing key, a wrong count, a wide value, or the wrong contract is a DecodeError", () => {
    expect(() => decode("challenge", ["0x1234"], [])).toThrow(DecodeError);
    expect(() => decode("challenge", [], [])).toThrow(DecodeError);
    const e = ev.spawned("challenge", 7, 1);
    expect(() => decode("challenge", e.keys.slice(0, 2), e.data)).toThrow(DecodeError);
    expect(() => decode("challenge", e.keys, e.data.slice(1))).toThrow(DecodeError);
    expect(() => decode("economy", e.keys, e.data)).toThrow(DecodeError); // Economy does not emit GameSpawned
    const wide = ev.spawned("challenge", 2 ** 32, 1);
    expect(() => decode("challenge", wide.keys, wide.data)).toThrow(DecodeError);
    const widerMode = ev.spawned("challenge", 1, 1, { mode: 256 });
    expect(() => decode("challenge", widerMode.keys, widerMode.data)).toThrow(DecodeError);
    const nofelt = { keys: [e.keys[0]!, "nope", e.keys[2]!], data: e.data };
    expect(() => decode("challenge", nofelt.keys, nofelt.data)).toThrow(DecodeError);
    const tooBig = ev.spawned("challenge", 1, 1, { start: 2 ** 60 });
    expect(() => decode("challenge", tooBig.keys, tooBig.data)).toThrow(DecodeError); // above 2^53
  });
});

describe("the day id bound", () => {
  test("a day id above MAX_TOURNAMENT_ID (the API's bound) is a DecodeError, the bound itself decodes", () => {
    const id = BigInt(MAX_TOURNAMENT_ID);
    const spawned = ev.spawned("challenge", 1, 1, { day: id });
    expect(decode("challenge", spawned.keys, spawned.data)).toMatchObject({ dayId: id });
    const over = ev.over("challenge", 1, 1, 10, { day: id });
    expect(decode("challenge", over.keys, over.data)).toMatchObject({ dayId: id });
    // Below 2^53, so the old check let these through
    const spawnedAbove = ev.spawned("challenge", 1, 1, { day: id + 1n });
    expect(() => decode("challenge", spawnedAbove.keys, spawnedAbove.data)).toThrow(DecodeError);
    const overAbove = ev.over("challenge", 1, 1, 10, { day: id + 1n });
    expect(() => decode("challenge", overAbove.keys, overAbove.data)).toThrow(DecodeError);
  });
});

describe("Economy's events", () => {
  const members = (name: string, kind: string) =>
    abi("Economy")
      .find((item) => item.type === "event" && item.kind === "struct" && shortOf(item) === name)!
      .members!.filter((m) => m.kind === kind)
      .map((m) => `${m.name}: ${m.type.split("::").at(-1)}`);

  test("their keys and data are the ABI's, in the order the decoder reads them", () => {
    expect(members("Purchased", "key")).toEqual(["game_id: u32", "player_id: felt252"]);
    expect(members("Purchased", "data")).toEqual([
      "day: u64",
      "stake: u8",
      "price: u256",
      "referrer: ContractAddress",
      "referral: u256",
      "burned_quote: u256",
      "burned: u256",
      "margin: u256",
      "supply: u256",
      "factor: u32",
      "reference: u128",
      "vault_paved: u256",
    ]);
    expect(members("Recorded", "key")).toEqual(["game_id: u32"]);
    expect(members("Recorded", "data")).toEqual(["score: u32", "expired: bool"]);
    expect(members("DayClosed", "key")).toEqual(["day: u64"]);
    expect(members("DayClosed", "data")).toEqual(["mean: u64", "weight: u32", "prior: u64", "ema_after: u64"]);
    expect(members("Settled", "key")).toEqual(["game_id: u32", "player_id: felt252"]);
    expect(members("Settled", "data")).toEqual(["day: u64", "score: u32", "threshold: u64", "reward: u128"]);
  });

  test("Economy's own variants are not flat: each is named as its struct, whose name is the selector", () => {
    type Enum = AbiItem & { variants: { name: string; type: string; kind: string }[] };
    const enums = abi("Economy").filter((item) => item.type === "event" && item.kind === "enum") as Enum[];
    const event = enums.find((item) => item.name === "paved::systems::economy::Economy::Event")!;
    const own = event.variants.filter((variant) => variant.kind !== "flat");
    for (const variant of own) {
      expect(variant.kind, variant.name).toBe("nested");
      expect(variant.type.split("::").at(-1)).toBe(variant.name);
    }
    expect(own.map((v) => v.name).sort()).toEqual(
      ["DayClosed", "EconomyConfigured", "GameSet", "PoolSet", "Purchased", "Recorded", "RouterSet", "SellerSet", "Settled", "Sold"],
    );
    for (const name of ["Purchased", "Recorded", "DayClosed", "Settled"] as const) expect(EMITTERS[name]).toEqual(["economy"]);
    // The components (P-42): flat, so their events keep their own names as selectors, and every one is ignored.
    const flat = event.variants.filter((variant) => variant.kind === "flat");
    expect(flat.map((v) => v.name).sort()).toEqual(["OwnableEvent", "UpgradeableEvent"]);
    for (const variant of flat) {
      const component = enums.find((item) => item.name === variant.type)!;
      for (const inner of component.variants) {
        expect(inner.kind, inner.name).toBe("nested");
        expect(inner.type.split("::").at(-1)).toBe(inner.name);
        expect((IGNORED as readonly string[]).includes(inner.name), inner.name).toBe(true);
      }
    }
  });

  test("Purchased: u256 amounts from their low and high felts", () => {
    const big = 2n ** 128n + 5n; // a high half of 1
    const e = ev.purchased(7, 0x1234, {
      day: 20733,
      stake: 3,
      referrer: 0xbeef,
      referral: 300_000n,
      burned: big,
      supply: 2n ** 200n,
      factor: 9_876,
      reference: 2n ** 128n - 1n,
      vaultPaved: big + 1n,
    });
    expect(decode("economy", e.keys, e.data)).toEqual({
      name: "Purchased",
      gameId: 7,
      playerId: 0x1234n,
      day: 20733n,
      stake: 3,
      price: 6_000_000n,
      referrer: 0xbeefn,
      referral: 300_000n,
      burnedQuote: 4_200_000n,
      burned: big,
      margin: 1_800_000n,
      supply: 2n ** 200n,
      factor: 9_876,
      reference: 2n ** 128n - 1n,
      vaultPaved: big + 1n,
    });
    // The 17 data of the purchase before P-56 (no vault_paved) are not this contract's event: the decoder halts on them.
    expect(() => decode("economy", e.keys, e.data.slice(0, 17))).toThrow(DecodeError);
  });

  test("Recorded, DayClosed and Settled", () => {
    const recorded = ev.recorded(7, 5000, true);
    expect(decode("economy", recorded.keys, recorded.data)).toEqual({ name: "Recorded", gameId: 7, score: 5000, expired: true });
    const live = ev.recorded(8, 0);
    expect(decode("economy", live.keys, live.data)).toMatchObject({ expired: false, score: 0 });
    const closed = ev.dayClosed(20733, { mean: 4_215_689, weight: 21, prior: 3_353_000, emaAfter: 3_500_000 });
    expect(decode("economy", closed.keys, closed.data)).toEqual({
      name: "DayClosed",
      day: 20733n,
      mean: 4_215_689n,
      weight: 21,
      prior: 3_353_000n,
      emaAfter: 3_500_000n,
    });
    const settled = ev.settled(7, 0x1234, { day: 20733, score: 5000, threshold: 4_215_689, reward: 2n ** 100n });
    expect(decode("economy", settled.keys, settled.data)).toEqual({
      name: "Settled",
      gameId: 7,
      playerId: 0x1234n,
      day: 20733n,
      score: 5000,
      threshold: 4_215_689n,
      reward: 2n ** 100n,
    });
  });

  test("the past prize events (D-20) are known by name and skipped, and no ABI declares them any more", () => {
    for (const name of ["Sponsored", "Claimed", "Reclaimed"] as const) {
      for (const contract of CONTRACTS) {
        const declared = abi(contract).filter((item) => item.type === "event" && item.kind === "struct").map(shortOf);
        expect(declared, `${contract}.${name}`).not.toContain(name);
      }
    }
    for (const name of ["Sponsored", "Reclaimed"] as const) {
      expect(name in EMITTERS, name).toBe(false);
      expect((IGNORED as readonly string[]).includes(name), name).toBe(true);
    }
    // `Claimed` is the Vault's since D-31, indexed from it alone: the past prize claim of any other source is still skipped.
    expect(EMITTERS.Claimed).toEqual(["vault"]);
    expect((IGNORED as readonly string[]).includes("Claimed")).toBe(false);
    // Their layouts before D-20 (public-interface.md, "Past events"), each from Challenge's address.
    for (const event of [ev.sponsored(20733, 0xabc), ev.claimed(20733, 0x1234, 1), ev.reclaimed(20733, 0xabc)]) {
      expect(decode("challenge", event.keys, event.data)).toBeNull();
    }
    const past = ev.claimed(20733, 0x1234, 1);
    for (const source of ["challenge", "setup", "economy", "collection", "arena"] as const) {
      expect(decode(source, past.keys, past.data), source).toBeNull();
      expect(decode(source, [SELECTORS.Claimed], []), source).toBeNull();
    }
    // From the Vault, the prize claim's layout (a day key; data player, rank, reward) is no claim of its USDC: a halt.
    expect(() => decode("vault", past.keys, past.data)).toThrow(DecodeError);
  });

  test("the owner events of Economy are known and skipped", () => {
    for (const name of ["EconomyConfigured", "PoolSet", "GameSet", "RouterSet"] as const) {
      expect(decode("economy", [SELECTORS[name]], ["0x1", "0x2"]), name).toBeNull();
    }
  });

  test("the EconomySet of Challenge, Account (and the past Setup) carries the address in its data", () => {
    expect(SELECTORS.EconomySet).toBe(canonical(hash.getSelectorFromName("EconomySet")));
    for (const source of ["challenge", "account", "setup"] as const) {
      expect(decode(source, [SELECTORS.EconomySet], ["0x4444"])).toEqual({ name: "EconomySet", economy: 0x4444n });
    }
    expect(() => decode("challenge", [SELECTORS.EconomySet], [])).toThrow(DecodeError);
    expect(() => decode("account", [SELECTORS.EconomySet, "0x1"], ["0x4444"])).toThrow(DecodeError);
    expect(() => decode("economy", [SELECTORS.EconomySet], ["0x4444"])).toThrow(DecodeError);
    expect(() => decode("missions", [SELECTORS.EconomySet], ["0x4444"])).toThrow(DecodeError);
  });

  test("a wrong emitter, shape, half, bool or day is a DecodeError", () => {
    const e = ev.purchased(1, 1);
    expect(() => decode("challenge", e.keys, e.data)).toThrow(DecodeError); // Challenge does not emit Purchased
    expect(() => decode("economy", e.keys, e.data.slice(1))).toThrow(DecodeError);
    expect(() => decode("economy", e.keys.slice(0, 2), e.data)).toThrow(DecodeError);
    const half = [...e.data];
    half[3] = `0x${(2n ** 128n).toString(16)}`; // price.high wider than u128
    expect(() => decode("economy", e.keys, half)).toThrow(/price.high/);
    const reference = ev.purchased(1, 1, { reference: 2n ** 128n });
    expect(() => decode("economy", reference.keys, reference.data)).toThrow(/reference/);
    const day = ev.purchased(1, 1, { day: MAX_TOURNAMENT_ID + 1 });
    expect(() => decode("economy", day.keys, day.data)).toThrow(/day/);
    const recorded = ev.recorded(1, 1);
    expect(() => decode("economy", recorded.keys, [recorded.data[0]!, "0x2"])).toThrow(/bool/);
    const closed = ev.dayClosed(1, { mean: 2 ** 60 });
    expect(() => decode("economy", closed.keys, closed.data)).toThrow(/above 2\^53/);
    const settled = ev.settled(1, 1);
    expect(() => decode("setup", settled.keys, settled.data)).toThrow(DecodeError);
    expect(() => decode("economy", settled.keys, [...settled.data, "0x0"])).toThrow(DecodeError);
  });
});

describe("Collection's MintersSet", () => {
  test("its ABI members are the data [challenge, tutorial] and no key; it is known by name and skipped", () => {
    const event = abi("Collection").find((item) => item.type === "event" && item.kind === "struct" && shortOf(item) === "MintersSet")!;
    expect(event.members!.map((m) => [m.name, m.kind])).toEqual([
      ["challenge", "data"],
      ["tutorial", "data"],
    ]);
    expect(SELECTORS.MintersSet).toBe(canonical("0x02632a922cf815e41989d3cf4de3982c06135cb9800aae1009c741731db43102"));
    expect((IGNORED as readonly string[]).includes("MintersSet")).toBe(true);
    expect("MintersSet" in EMITTERS).toBe(false);
  });

  test("a raw MintersSet does not halt the decoder, whatever its shape", () => {
    expect(decode("collection", [SELECTORS.MintersSet], ["0x1111", "0x2222"])).toBeNull();
    expect(decode("collection", [SELECTORS.MintersSet], [])).toBeNull();
  });
});

describe("Collection's mint", () => {
  test("its Transfer keys are the ABI's: from, to and the token id are all keys, and there is no data", () => {
    const transfer = abi("Collection").find((item) => item.type === "event" && item.kind === "struct" && shortOf(item) === "Transfer")!;
    expect(transfer.members!.map((m) => [m.name, m.kind])).toEqual([
      ["from", "key"],
      ["to", "key"],
      ["token_id", "key"],
    ]);
  });

  test("a Challenge token is the game id; a past Tutorial token (2^32 + the game id) is skipped (D-21)", () => {
    const challenge = ev.minted(0x41, 7);
    expect(decode("collection", challenge.keys, challenge.data)).toEqual({
      name: "Transfer",
      to: 0x41n,
      tokenId: 7,
      contract: "challenge",
      gameId: 7,
    });
    const tutorial = ev.minted(0x41, 2 ** 32 + 7);
    expect(decode("collection", tutorial.keys, tutorial.data)).toBeNull();
    const last = ev.minted(0x41, 2 ** 33 - 1);
    expect(decode("collection", last.keys, last.data)).toBeNull();
    // The largest Challenge id stays a safe integer.
    const top = ev.minted(0x41, 2 ** 32 - 1);
    expect(decode("collection", top.keys, top.data)).toMatchObject({ contract: "challenge", gameId: 2 ** 32 - 1 });
  });

  test("Setup's CollectionSet carries the address in its data", () => {
    expect(decode("setup", [SELECTORS.CollectionSet], ["0x5555"])).toEqual({ name: "CollectionSet", collection: 0x5555n });
    expect(() => decode("setup", [SELECTORS.CollectionSet, "0x7"], [])).toThrow(DecodeError);
    expect(() => decode("collection", [SELECTORS.CollectionSet], ["0x5555"])).toThrow(DecodeError);
  });

  test("a wrong emitter, a transfer that is not a mint, a token of no game, a wide id or a shape is a DecodeError", () => {
    const good = ev.minted(0x41, 7);
    expect(() => decode("challenge", good.keys, good.data)).toThrow(DecodeError);
    const keys = (...rest: string[]) => [SELECTORS.Transfer, ...rest];
    expect(() => decode("collection", keys("0x9", "0x41", "0x7", "0x0"), [])).toThrow(/only mints/);
    expect(() => decode("collection", keys("0x0", "0x41", "0x0", "0x0"), [])).toThrow(/game id 0/);
    expect(() => decode("collection", keys("0x0", "0x41", `0x${(2n ** 33n).toString(16)}`, "0x0"), [])).toThrow(/no game contract/);
    expect(() => decode("collection", keys("0x0", "0x41", "0x7", "0x1"), [])).toThrow(DecodeError);
    expect(() => decode("collection", keys("0x0", "0x41", "0x7"), [])).toThrow(DecodeError);
    expect(() => decode("collection", good.keys, ["0x1"])).toThrow(DecodeError);
  });
});

describe("felts", () => {
  test("canonical and padded", () => {
    expect(canonical("0x00ABc")).toBe("0xabc");
    expect(padded(0xabcn)).toBe(`0x${"0".repeat(61)}abc`);
    expect(padded(0n)).toHaveLength(66);
  });
});

describe("Cobbles v1 events (Missions, cobbles-v1.md 6.2)", () => {
  const NAMES = ["QuestCobblesSet", "AchievementCobblesSet", "CobblesClaimed", "CreditClaimed", "CreditSpent"] as const;

  test("Missions declares all five, with the keys and data the decoder reads, and is their only emitter", () => {
    const shapes = {
      QuestCobblesSet: { keys: ["quest_id"], data: ["cobbles", "kind"] },
      AchievementCobblesSet: { keys: ["achievement_id"], data: ["cobbles"] },
      CobblesClaimed: { keys: ["player_id"], data: ["kind", "id", "period", "cobbles", "balance"] },
      CreditClaimed: { keys: ["player_id"], data: ["kind", "period", "credits"] },
      CreditSpent: { keys: ["player_id"], data: ["game_id", "credits"] },
    };
    const items = abi("Missions").filter((item) => item.type === "event" && item.kind === "struct");
    for (const name of NAMES) {
      const item = items.find((found) => shortOf(found) === name);
      expect(item, name).toBeDefined();
      expect(item!.members!.filter((m) => m.kind === "key").map((m) => m.name), name).toEqual(shapes[name].keys);
      expect(item!.members!.filter((m) => m.kind === "data").map((m) => m.name), name).toEqual(shapes[name].data);
      expect(EMITTERS[name], name).toEqual(["missions", "setup"]);
      expect((IGNORED as readonly string[]).includes(name), name).toBe(false);
    }
  });

  test("QuestCobblesSet and AchievementCobblesSet are indexed: the quests page needs their amounts", () => {
    const q = ev.questCobblesSet(7, 15, 2);
    expect(decode("setup", q.keys, q.data)).toEqual({ name: "QuestCobblesSet", questId: 7, cobbles: 15, kind: 2 });
    const removed = ev.questCobblesSet(7, 0);
    expect(decode("setup", removed.keys, removed.data)).toEqual({ name: "QuestCobblesSet", questId: 7, cobbles: 0, kind: 0 });
    const a = ev.achievementCobblesSet(3, 90);
    expect(decode("setup", a.keys, a.data)).toEqual({ name: "AchievementCobblesSet", achievementId: 3, cobbles: 90 });
    // a kind other than 0, 1, 2 is not the contract's
    const bad = ev.questCobblesSet(7, 5, 3);
    expect(() => decode("setup", bad.keys, bad.data)).toThrow(DecodeError);
  });

  test("CobblesClaimed", () => {
    const e = ev.cobblesClaimed(0x1234, 1, 5, 20_000, 15, 2n ** 40n as unknown as number);
    expect(decode("setup", e.keys, e.data)).toEqual({
      name: "CobblesClaimed",
      playerId: 0x1234n,
      kind: 1,
      id: 5,
      period: 20_000n,
      cobbles: 15,
      balance: 2n ** 40n,
    });
    const claim = ev.cobblesClaimed(0x1234, 2, 9, 0, 50, 50);
    expect(decode("setup", claim.keys, claim.data)).toMatchObject({ kind: 2, id: 9, period: 0n });
    // a star of a Story level: level 1 of campaign 2, its third star
    const star = ev.cobblesClaimed(0x1234, 3, 0x201, 3, 15, 65);
    expect(decode("setup", star.keys, star.data)).toMatchObject({ kind: 3, id: 0x201, period: 3n, cobbles: 15 });
    // a league's bonus and a season's reward (#644): id the league, period the season
    const league = ev.cobblesClaimed(0x1234, 4, 4, 2, 10, 75);
    expect(decode("setup", league.keys, league.data)).toMatchObject({ kind: 4, id: 4, period: 2n, cobbles: 10 });
    const season = ev.cobblesClaimed(0x1234, 5, 22, 2, 250, 325);
    expect(decode("setup", season.keys, season.data)).toMatchObject({ kind: 5, id: 22, period: 2n, cobbles: 250 });
    // a village reward taken as Cobbles (#642): id 0, period the reward's index
    const reward = ev.cobblesClaimed(0x1234, 6, 0, 7, 5, 330);
    expect(decode("setup", reward.keys, reward.data)).toMatchObject({ kind: 6, id: 0, period: 7n, cobbles: 5 });
    // a kind of none of them, a cobbles value wider than u8, a balance above 2^53, a missing member
    for (const [kind, cobbles, balance] of [
      [0, 5, 5],
      [7, 5, 5],
      [1, 256, 256],
      [1, 5, 2 ** 60],
    ] as const) {
      const bad = ev.cobblesClaimed(0x1234, kind as 1, 5, 1, cobbles, balance);
      expect(() => decode("setup", bad.keys, bad.data), `${kind} ${cobbles} ${balance}`).toThrow(DecodeError);
    }
    expect(() => decode("setup", e.keys, e.data.slice(0, 4))).toThrow(DecodeError);
    expect(() => decode("challenge", e.keys, e.data)).toThrow(/does not emit it/);
  });

  test("CreditClaimed and CreditSpent", () => {
    const c = ev.creditClaimed(0x1234, 2, 2_500, 3);
    expect(decode("setup", c.keys, c.data)).toEqual({
      name: "CreditClaimed",
      playerId: 0x1234n,
      kind: 2,
      period: 2_500n,
      credits: 3,
    });
    const s = ev.creditSpent(0x1234, 42, 2);
    expect(decode("setup", s.keys, s.data)).toEqual({ name: "CreditSpent", playerId: 0x1234n, gameId: 42, credits: 2 });
    const wide = ev.creditClaimed(0x1234, 1, 1, 65_536);
    expect(() => decode("setup", wide.keys, wide.data)).toThrow(DecodeError);
    const kind = ev.creditClaimed(0x1234, 3 as 1, 1, 1);
    expect(() => decode("setup", kind.keys, kind.data)).toThrow(DecodeError);
    expect(() => decode("setup", s.keys, s.data.slice(0, 1))).toThrow(DecodeError);
  });
});

describe("Cobbles v1 part 2 events (the packs and their sales, cobbles-v1.md section 2)", () => {
  const declared = (contract: string, name: string) => {
    const item = abi(contract).find((found) => found.type === "event" && found.kind === "struct" && shortOf(found) === name);
    expect(item, `${contract}.${name}`).toBeDefined();
    const members = (kind: string) => item!.members!.filter((m) => m.kind === kind).map((m) => `${m.name}: ${m.type.split("::").at(-1)}`);
    return { keys: members("key"), data: members("data") };
  };

  test("the ABIs declare the four events, with the keys and data the decoders read, and one emitter each", () => {
    expect(declared("Account", "PackSet")).toEqual({
      keys: ["pack_id: u8"],
      data: ["cobbles: u32", "price: u128", "active: bool"],
    });
    expect(declared("Account", "PackBought")).toEqual({
      keys: ["player_id: felt252"],
      data: ["pack_id: u8", "cobbles: u32", "price: u128", "referrer: ContractAddress", "balance: u64"],
    });
    expect(declared("Economy", "Sold")).toEqual({
      keys: ["player_id: felt252"],
      data: [
        "price: u256",
        "referrer: ContractAddress",
        "referral: u256",
        "burned_quote: u256",
        "burned: u256",
        "margin: u256",
        "supply: u256",
        "vault_paved: u256",
      ],
    });
    expect(declared("Economy", "SellerSet")).toEqual({ keys: [], data: ["seller: ContractAddress"] });
    expect(EMITTERS.PackSet).toEqual(["account", "setup"]);
    expect(EMITTERS.PackBought).toEqual(["account", "setup"]);
    expect(EMITTERS.Sold).toEqual(["economy"]);
    for (const name of ["PackSet", "PackBought", "Sold"]) expect((IGNORED as readonly string[]).includes(name), name).toBe(false);
  });

  test("SellerSet is owner configuration no screen needs: known by name and skipped", () => {
    expect((IGNORED as readonly string[]).includes("SellerSet")).toBe(true);
    expect(decode("economy", [SELECTORS.SellerSet], ["0x1234"])).toBeNull();
    expect(Object.keys(EMITTERS)).not.toContain("SellerSet");
  });

  test("PackSet", () => {
    const e = ev.packSet(3, 500, 40_000_000n);
    expect(decode("setup", e.keys, e.data)).toEqual({ name: "PackSet", packId: 3, cobbles: 500, price: 40_000_000n, active: true });
    const off = ev.packSet(8, 1, 1n, false);
    expect(decode("setup", off.keys, off.data)).toMatchObject({ packId: 8, active: false });
    // a pack id of 0 or above 8, a cobbles value wider than u32, a price wider than u128, an active that is no bool, a missing member
    for (const bad of [
      ev.packSet(0, 50, 5n),
      ev.packSet(9, 50, 5n),
      ev.packSet(1, 2 ** 32, 5n),
      ev.packSet(1, 50, 2n ** 128n),
      raw("setup", "PackSet", [1], [50, 5, 2]),
    ]) {
      expect(() => decode("setup", bad.keys, bad.data)).toThrow(DecodeError);
    }
    expect(() => decode("setup", e.keys, e.data.slice(0, 2))).toThrow(DecodeError);
    expect(() => decode("economy", e.keys, e.data)).toThrow(/does not emit it/);
  });

  test("PackBought", () => {
    const e = ev.packBought(0x1234, 2, 100, 9_000_000n, 0xe5, 2 ** 40);
    expect(decode("setup", e.keys, e.data)).toEqual({
      name: "PackBought",
      playerId: 0x1234n,
      packId: 2,
      cobbles: 100,
      price: 9_000_000n,
      referrer: 0xe5n,
      balance: 2n ** 40n,
    });
    const none = ev.packBought(0x1234, 1, 50, 5_000_000n, 0, 50);
    expect(decode("setup", none.keys, none.data)).toMatchObject({ referrer: 0n, balance: 50n });
    // a pack id of 0 or above 8, a balance above 2^53, a missing member
    for (const bad of [ev.packBought(0x1234, 0, 50, 5n, 0, 50), ev.packBought(0x1234, 9, 50, 5n, 0, 50), ev.packBought(0x1234, 1, 50, 5n, 0, 2 ** 60)]) {
      expect(() => decode("setup", bad.keys, bad.data)).toThrow(DecodeError);
    }
    expect(() => decode("setup", e.keys, e.data.slice(0, 4))).toThrow(DecodeError);
    expect(() => decode("economy", e.keys, e.data)).toThrow(/does not emit it/);
  });

  test("Sold", () => {
    const e = ev.sold(0x1234, {
      price: 2n ** 130n,
      referrer: 0xe5,
      referral: 450_000n,
      burnedQuote: 1n,
      burned: 2n,
      margin: 3n,
      supply: 4n,
      vaultPaved: 2n ** 129n,
    });
    expect(decode("economy", e.keys, e.data)).toEqual({
      name: "Sold",
      playerId: 0x1234n,
      price: 2n ** 130n,
      referrer: 0xe5n,
      referral: 450_000n,
      burnedQuote: 1n,
      burned: 2n,
      margin: 3n,
      supply: 4n,
      vaultPaved: 2n ** 129n,
    });
    expect(() => decode("economy", e.keys, e.data.slice(0, 14))).toThrow(DecodeError);
    expect(() => decode("economy", e.keys, [...e.data, "0x0"])).toThrow(DecodeError);
    const wide = raw("economy", "Sold", [0x1234], [2n ** 128n, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    expect(() => decode("economy", wide.keys, wide.data)).toThrow(DecodeError);
    expect(() => decode("setup", e.keys, e.data)).toThrow(/does not emit it/);
  });
});

describe("Cobbles v1 part 3 events (the skins, cobbles-v1.md section 5)", () => {
  const SKIN_SOURCE = resolve(import.meta.dirname, "../../../contracts/src/components/skin.cairo");
  /** The members of an event struct of `skin.cairo` (Avatar's since #1182), `name: type` each, split into keys and data in declared order. */
  const inSource = (name: string) => {
    const match = new RegExp(`pub struct ${name} \\{([^}]*)\\}`).exec(readFileSync(SKIN_SOURCE, "utf8"));
    expect(match, `${name} in skin.cairo`).not.toBeNull();
    const keys: string[] = [];
    const data: string[] = [];
    let key = false;
    for (const line of match![1]!.split("\n").map((l) => l.trim())) {
      if (line === "#[key]") key = true;
      else if (line.startsWith("pub ")) {
        (key ? keys : data).push(line.replace(/^pub /, "").replace(/,$/, ""));
        key = false;
      }
    }
    return { keys, data };
  };
  const abiHas = (name: string) =>
    abi("Avatar").some((found) => found.type === "event" && found.kind === "struct" && shortOf(found) === name);

  test("the contract declares the three events with the keys and data the decoders read, and one emitter each", () => {
    const expected = {
      SkinPriced: { keys: ["theme: u8", "plan: u8"], data: ["cobbles: u8"] },
      SkinBought: { keys: ["player_id: felt252"], data: ["theme: u8", "plan: u8", "cobbles: u8", "balance: u64"] },
      SkinsActivated: { keys: ["player_id: felt252"], data: ["active: felt252"] },
    };
    for (const [name, shape] of Object.entries(expected)) {
      expect(inSource(name), name).toEqual(shape);
      // The committed ABI follows the source once CORE regenerates it (scripts/abis.sh): when it declares the event, it says the same.
      if (abiHas(name)) {
        const item = abi("Avatar").find((found) => found.type === "event" && shortOf(found) === name)!;
        const members = (kind: string) => item.members!.filter((m) => m.kind === kind).map((m) => `${m.name}: ${m.type.split("::").at(-1)}`);
        expect({ keys: members("key"), data: members("data") }, `${name} in the ABI`).toEqual(shape);
      }
      expect(EMITTERS[name as keyof typeof EMITTERS]).toEqual(["avatar", "setup"]);
      expect((IGNORED as readonly string[]).includes(name), name).toBe(false);
      expect(SELECTORS[name as keyof typeof SELECTORS]).toBe(canonical(hash.getSelectorFromName(name)));
    }
  });

  test("SkinPriced", () => {
    const e = ev.skinPriced(1, 19, 100);
    expect(decode("setup", e.keys, e.data)).toEqual({ name: "SkinPriced", theme: 1, plan: 19, cobbles: 100 });
    const top = ev.skinPriced(255, 1, 50);
    expect(decode("setup", top.keys, top.data)).toMatchObject({ theme: 255, plan: 1, cobbles: 50 });
    // 0 withdraws a skin from sale
    const off = ev.skinPriced(2, 7, 0);
    expect(decode("setup", off.keys, off.data)).toMatchObject({ theme: 2, plan: 7, cobbles: 0 });
    // theme 0 (the default has no skin), plan 0 or 20, a price the contract refuses (1 to 49, 101 and up), a wider theme, a missing member
    for (const bad of [
      ev.skinPriced(0, 1, 50),
      ev.skinPriced(1, 0, 50),
      ev.skinPriced(1, 20, 50),
      ev.skinPriced(1, 1, 49),
      ev.skinPriced(1, 1, 101),
      ev.skinPriced(256, 1, 50),
      ev.skinPriced(1, 1, 256),
    ]) {
      expect(() => decode("setup", bad.keys, bad.data)).toThrow(DecodeError);
    }
    expect(() => decode("setup", e.keys, [])).toThrow(DecodeError);
    expect(() => decode("setup", e.keys.slice(0, 2), e.data)).toThrow(DecodeError);
    expect(() => decode("economy", e.keys, e.data)).toThrow(/does not emit it/);
  });

  test("SkinBought", () => {
    const e = ev.skinBought(0x1234, 1, 19, 100, 2 ** 40);
    expect(decode("setup", e.keys, e.data)).toEqual({
      name: "SkinBought",
      playerId: 0x1234n,
      theme: 1,
      plan: 19,
      cobbles: 100,
      balance: 2n ** 40n,
    });
    // the balance can be 0: the skin took the last cobbles
    const last = ev.skinBought(0x1234, 255, 1, 50, 0);
    expect(decode("setup", last.keys, last.data)).toMatchObject({ theme: 255, plan: 1, balance: 0n });
    // theme 0, plan 0 or 20, a price of 0 (not for sale) or out of 50 to 100, a balance above 2^53, a missing member
    for (const bad of [
      ev.skinBought(0x1234, 0, 1, 50, 5),
      ev.skinBought(0x1234, 1, 0, 50, 5),
      ev.skinBought(0x1234, 1, 20, 50, 5),
      ev.skinBought(0x1234, 1, 1, 0, 5),
      ev.skinBought(0x1234, 1, 1, 49, 5),
      ev.skinBought(0x1234, 1, 1, 101, 5),
      ev.skinBought(0x1234, 1, 1, 50, 2 ** 60),
    ]) {
      expect(() => decode("setup", bad.keys, bad.data)).toThrow(DecodeError);
    }
    expect(() => decode("setup", e.keys, e.data.slice(0, 3))).toThrow(DecodeError);
    expect(() => decode("setup", e.keys, [...e.data, "0x0"])).toThrow(DecodeError);
    expect(() => decode("challenge", e.keys, e.data)).toThrow(/does not emit it/);
  });

  test("SkinsActivated: the packed word, theme of plan p in byte p - 1", () => {
    // all 19 plans, each with its own theme (plan p shows theme p + 100), plan 1 in the lowest byte
    const all = Array.from({ length: SKIN_PLANS }, (_, i) => [i + 1, i + 101] as const);
    const e = ev.skinsActivated(0x1234, skinWord(all));
    const decoded = decode("setup", e.keys, e.data);
    expect(decoded).toMatchObject({ name: "SkinsActivated", playerId: 0x1234n });
    expect(decoded && "themes" in decoded && decoded.themes).toEqual(all.map(([, theme]) => theme));
    expect(skinWord(all) & 0xffn).toBe(101n); // plan 1 in byte 0
    expect(skinWord(all) >> 144n).toBe(119n); // plan 19 in byte 18, the top byte
    // theme 0 is the default: the all-default word is 0, and a plan set back to 0 reads 0
    const none = ev.skinsActivated(0x1234, 0);
    expect(decode("setup", none.keys, none.data)).toMatchObject({ active: 0n, themes: new Array(19).fill(0) });
    const mixed = ev.skinsActivated(0x1234, skinWord([[1, 0], [2, 3], [19, 255]]));
    expect(decode("setup", mixed.keys, mixed.data)).toMatchObject({
      themes: [0, 3, ...new Array(16).fill(0), 255],
    });
    // the top plan id alone, theme 255: the widest word the contract writes, 2^152 - 2^144
    const top = ev.skinsActivated(0x1234, skinWord([[19, 255]]));
    expect(decode("setup", top.keys, top.data)).toMatchObject({ active: 255n << 144n });
    expect(unpackSkins(2n ** 152n - 1n)).toEqual(new Array(19).fill(255));
    // a word wider than 19 bytes is no word of the contract; a missing member or an extra one
    const wide = ev.skinsActivated(0x1234, 2n ** 152n);
    expect(() => decode("setup", wide.keys, wide.data)).toThrow(DecodeError);
    expect(() => unpackSkins(2n ** 152n)).toThrow(DecodeError);
    expect(() => decode("setup", e.keys, [])).toThrow(DecodeError);
    expect(() => decode("setup", e.keys, [...e.data, "0x0"])).toThrow(DecodeError);
    expect(() => decode("economy", e.keys, e.data)).toThrow(/does not emit it/);
  });
});

describe("the Vault's claims (D-31)", () => {
  type Enum = AbiItem & { variants: { name: string; type: string; kind: string }[] };
  const vault = () => abi("Vault");
  const declared = (name: string) => {
    const item = vault().find((found) => found.type === "event" && found.kind === "struct" && shortOf(found) === name)!;
    const members = (kind: string) => item.members!.filter((m) => m.kind === kind).map((m) => `${m.name}: ${m.type.split("::").at(-1)}`);
    return { keys: members("key"), data: members("data") };
  };

  test("the ABI declares both with the keys and data the decoders read; only they are fetched, by their selectors", () => {
    expect(declared("Claimed")).toEqual({ keys: ["account: ContractAddress"], data: ["amount: u256"] });
    expect(declared("Collected")).toEqual({ keys: ["holder: ContractAddress"], data: ["recipient: ContractAddress", "amount: u256"] });
    // The Vault's own variants are nested, each named as its struct: the selector is the struct's name.
    const event = (vault().filter((item) => item.type === "event" && item.kind === "enum") as Enum[]).find(
      (item) => item.name === "paved::systems::vault::Vault::Event",
    )!;
    for (const name of ["Claimed", "Collected"]) {
      const variant = event.variants.find((v) => v.name === name)!;
      expect(variant.kind, name).toBe("nested");
      expect(variant.type.split("::").at(-1)).toBe(name);
      expect(SELECTORS[name as "Claimed" | "Collected"]).toBe(canonical(hash.getSelectorFromName(name)));
    }
    expect(FILTERED.vault).toEqual(["Claimed", "Collected"]);
    expect(EMITTERS.Claimed).toEqual(["vault"]);
    expect(EMITTERS.Collected).toEqual(["vault"]);
    // Every other event of the Vault (its own, the components': ERC20's Transfer, ERC4626, the votes, the owner's) has a
    // selector the filter does not ask for, so none reaches the decoder.
    const others = vault()
      .filter((item) => item.type === "event" && item.kind === "struct")
      .map(shortOf)
      .filter((name) => name !== "Claimed" && name !== "Collected");
    expect(others).toEqual(expect.arrayContaining(["Paid", "Transfer", "Deposit", "Withdraw", "DelegateVotesChanged", "Paused"]));
    for (const name of others) expect([SELECTORS.Claimed, SELECTORS.Collected], name).not.toContain(canonical(hash.getSelectorFromName(name)));
    // PLAYER-RENAME: Avatar's names too, and its skins (#1182), alone of its events.
    expect(Object.keys(FILTERED)).toEqual(["vault", "avatar"]);
    expect(FILTERED.avatar).toEqual(["Renamed", "SkinPriced", "SkinBought", "SkinsActivated"]);
  });

  test("Claimed: the account and a u256 amount", () => {
    const big = 2n ** 128n + 7n;
    const e = ev.vaultClaimed(0xa1, big);
    expect(decode("vault", e.keys, e.data)).toEqual({ name: "Claimed", account: 0xa1n, amount: big });
    const small = ev.vaultClaimed(0xa1, 1_500_000n);
    expect(decode("vault", small.keys, small.data)).toEqual({ name: "Claimed", account: 0xa1n, amount: 1_500_000n });
    // A claim of nothing reverts on chain; a half wider than u128; a missing or extra member, a missing key
    for (const [keys, data] of [
      [e.keys, ["0x0", "0x0"]],
      [e.keys, [`0x${(2n ** 128n).toString(16)}`, "0x0"]],
      [e.keys, e.data.slice(0, 1)],
      [e.keys, [...e.data, "0x0"]],
      [e.keys.slice(0, 1), e.data],
      [[...e.keys, "0x1"], e.data],
    ] as const) {
      expect(() => decode("vault", keys, data), JSON.stringify([keys, data])).toThrow(DecodeError);
    }
    expect(() => decode("vault", e.keys, ["0x0", "0x0"])).toThrow(/amount 0/);
  });

  test("Collected: the holder, the recipient and a u256 amount", () => {
    const e = ev.vaultCollected(0xc3, 0x0e, 250_000n);
    expect(decode("vault", e.keys, e.data)).toEqual({ name: "Collected", holder: 0xc3n, recipient: 0x0en, amount: 250_000n });
    const high = ev.vaultCollected(0xc3, 0x0e, 2n ** 200n);
    expect(decode("vault", high.keys, high.data)).toMatchObject({ amount: 2n ** 200n });
    for (const [keys, data] of [
      [e.keys, [e.data[0]!, "0x0", "0x0"]],
      [e.keys, e.data.slice(0, 2)],
      [e.keys, [...e.data, "0x0"]],
      [e.keys.slice(0, 1), e.data],
      [e.keys, [e.data[0]!, "0x1", `0x${(2n ** 128n).toString(16)}`]],
    ] as const) {
      expect(() => decode("vault", keys, data), JSON.stringify([keys, data])).toThrow(DecodeError);
    }
    // Only the Vault emits it.
    for (const source of ["challenge", "setup", "economy", "collection", "arena"] as const) {
      expect(() => decode(source, e.keys, e.data), source).toThrow(/does not emit it/);
    }
  });

  test("the Vault emits nothing else the decoder reads: a Transfer of its shares, if one reached it, halts", () => {
    const t = ev.vaultTransfer(0xa1, 0xb2, 10n ** 18n);
    expect(() => decode("vault", t.keys, t.data)).toThrow(DecodeError);
    const p = ev.vaultPaid(0xe, 1n);
    expect(() => decode("vault", p.keys, p.data)).toThrow(/unknown event of vault/);
  });
});
