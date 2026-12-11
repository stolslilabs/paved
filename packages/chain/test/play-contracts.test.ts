import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, test } from "vitest";
import { createCodecs, EVENT_CONTRACTS } from "../src/abis";
import { AbiCodec, selector } from "../src/codec";
import { RefusedError } from "../src/contract";
import { colossusBoardCount, colossusCell } from "../src/colossus";
import { resolveDeployment, type Deployment, type DeploymentFile } from "../src/deployment";
import { resolveEconomyDeployment, type EconomyDeploymentFile } from "../src/economy";
import { eventViews, eventWrites } from "../src/event-client";
import { joustContext } from "../src/guild";
import { masterpieceHand } from "../src/masterpiece";
import { tournamentContext } from "../src/tournament";
import { TRIAL_KIND, puzzleContext, trialContext, unpackTrialContext } from "../src/trial";
import type { CallProvider } from "../src/views";
import { bagPlan, bagPlans, cardsOf } from "../src/voyage";
import { WriteError, type Call, type WriteResult } from "../src/writer";

const RPC = "http://127.0.0.1:5050";
const ADDRESSES = { Trial: "0x71", Tournament: "0x72", Guild: "0x73", Voyage: "0x74", Masterpiece: "0x75", Colossus: "0x76" };

/** A deployment file of the Contracts v2 set without the economy (`--no-economy`): no `token`, no `Challenge`. */
const NO_ECONOMY: DeploymentFile = {
  chain_id: "0x534e5f5345504f4c4941",
  rpc_url: RPC,
  deployed_block: 3,
  contracts: {
    Account: { address: "0x3" },
    Missions: { address: "0x4" },
    MockVrfProvider: { address: "0x99" },
    ...Object.fromEntries(Object.entries(ADDRESSES).map(([name, address]) => [name, { address }])),
  },
};

const deployment = (file: DeploymentFile = NO_ECONOMY): Deployment => resolveDeployment({ network: "devnet", file });

/** A provider that answers each view from `answers` (by entry point), and keeps the calls. */
function provider(answers: Record<string, string[]> = {}): CallProvider & { calls: { entrypoint: string; calldata: string[] }[] } {
  const calls: { entrypoint: string; calldata: string[] }[] = [];
  return {
    calls,
    async callContract(call) {
      calls.push(call);
      const answer = answers[call.entrypoint];
      if (!answer) throw new Error(`no answer for ${call.entrypoint}`);
      return answer;
    },
  };
}

/** A writer that sends nothing: it keeps the calls and answers the receipt's events given, or fails with `revert`. */
function writer(events: WriteResult["events"] = [], revert?: string) {
  const sent: Call[][] = [];
  return {
    sent,
    address: "0xa11ce",
    async sendCalls(prepare: () => Promise<{ calls: Call[] }>) {
      const { calls } = await prepare();
      if (revert) throw new WriteError(`Transaction execution has failed: ${revert}`);
      sent.push(calls);
      return { transactionHash: "0x1", events };
    },
  };
}

describe("the deployment of the events (#1329)", () => {
  test("a deployment without the economy (no token, no Challenge) is configured by its Trial; its events' addresses are read", () => {
    const d = deployment();
    expect(d.configured).toBe(true);
    expect(d.missing).toEqual([]);
    expect(d.tokenDecimals).toBeNull();
    expect(d.addresses.Challenge).toBe("");
    for (const name of EVENT_CONTRACTS) expect(d.addresses[name]).toBe(ADDRESSES[name]);
    expect(resolveEconomyDeployment({ base: d, file: NO_ECONOMY as EconomyDeploymentFile }).configured).toBe(false);
  });

  test("without Challenge and Trial a deployment is not configured", () => {
    const d = deployment({ ...NO_ECONOMY, contracts: { Account: { address: "0x3" } } });
    expect(d.configured).toBe(false);
    expect(d.missing).toEqual(["Challenge address"]);
  });

  test("a deployment without the events keeps them empty: their reads are not-configured, their writes send nothing", async () => {
    const d = deployment({ ...NO_ECONOMY, contracts: { Challenge: { address: "0x2" } } });
    expect(d.configured).toBe(true);
    const views = eventViews(provider(), d, createCodecs());
    await expect(views.trial.currentDay()).rejects.toMatchObject({ kind: "not-configured" });
    await expect(views.colossus.site(1)).rejects.toMatchObject({ kind: "not-configured" });
    const w = writer();
    await expect(eventWrites(provider(), d, createCodecs(), w).tournament.register()).rejects.toThrow(/No Tournament contract/);
    expect(w.sent).toEqual([]);
  });

  test("the committed devnet file resolves; every event key it names is read", () => {
    const file = JSON.parse(readFileSync(resolve(__dirname, "../../../contracts/deployments/devnet.json"), "utf8")) as DeploymentFile;
    const d = resolveDeployment({ network: "devnet", file });
    for (const name of EVENT_CONTRACTS) expect(d.addresses[name]).toBe(file.contracts?.[name]?.address ?? "");
  });
});

describe("the codec's tuples and lists", () => {
  const codecs = createCodecs();

  test("a tuple decodes item by item (IPuzzle.leader, ITournament.place_of)", () => {
    expect(codecs.Trial.decodeResult("leader", ["0xa11ce", "0x2a", "0x64", "0x3", "0x1"])).toEqual(["0xa11ce", 42, 100, 3, true]);
    expect(codecs.Tournament.decodeResult("place_of", ["0x0", "0x1", "0x2", "0x2"])).toEqual([0, 1, 2, 2]);
  });

  test("a Span or an Array argument is its length then its items (IPuzzle.claim, IColossus.claim)", () => {
    expect(codecs.Trial.encodeCall("claim", [[20_000, 20_001]])).toEqual(["0x2", "0x4e20", "0x4e21"]);
    expect(codecs.Colossus.encodeCall("claim", [[3000]])).toEqual(["0x1", "0xbb8"]);
    expect(() => codecs.Colossus.encodeCall("claim", [3000])).toThrow(/takes a list/);
  });

  test("every event ABI's views and writes are known to its codec", () => {
    for (const name of EVENT_CONTRACTS) expect(codecs[name]).toBeInstanceOf(AbiCodec);
    expect(codecs.Guild.hasFunction("pair_salt")).toBe(true);
    expect(codecs.Masterpiece.hasFunction("histogram")).toBe(true);
  });
});

describe("the packed words", () => {
  test("a Trial context is kind + period * 2^8 + sub * 2^40 (`paved::trial::context::pack`), both ways", () => {
    expect(trialContext({ kind: 2, period: 3000, sub: 5 })).toBe(2n + 3000n * 256n + 5n * (1n << 40n));
    expect(unpackTrialContext(trialContext({ kind: 3, period: 2974, sub: 6 }))).toEqual({ kind: 3, period: 2974, sub: 6 });
    expect(puzzleContext(20_000)).toBe(BigInt(TRIAL_KIND.puzzle) + 20_000n * 256n);
    expect(joustContext(3000, 5)).toBe(trialContext({ kind: TRIAL_KIND.joust, period: 3000, sub: 5 }));
    expect(tournamentContext(3000, 6)).toBe(trialContext({ kind: TRIAL_KIND.tournament, period: 3000, sub: 6 }));
    expect(() => trialContext({ kind: 1, period: -1, sub: 0 })).toThrow(/Not a Trial context/);
  });

  test("a bag is 5 bits a card from the low bits, 25 cards a half (`ration::rules::pack`)", () => {
    const codes = Array.from({ length: 42 }, (_, i) => (i % 19) + 1);
    let low = 0n;
    let high = 0n;
    codes.forEach((code, card) => {
      if (card < 25) low += BigInt(code) << BigInt(card * 5);
      else high += BigInt(code) << BigInt((card - 25) * 5);
    });
    const bag = `0x${(low + (high << 128n)).toString(16)}`;
    expect(bagPlans(bag, 42)).toEqual(codes);
    expect(bagPlan(bag, 25)).toBe(codes[25]);
    expect(cardsOf(0b1010_0001n)).toEqual([0, 5, 7]);
  });

  test("a Masterpiece hand is 1 + 12 d + c; a Colossus cell 4 (plan - 1) + orientation, a stone 0x80", () => {
    expect(masterpieceHand(0)).toBeNull();
    expect(masterpieceHand(1)).toEqual({ day: 0, card: 0 });
    expect(masterpieceHand(1 + 12 * 3 + 7)).toEqual({ day: 3, card: 7 });
    expect(colossusCell(0)).toBeNull();
    expect(colossusCell(0x7f)).toBeNull();
    expect(colossusCell(4 * (10 - 1) + 2)).toEqual({ plan: 10, orientation: 2, stone: false });
    expect(colossusCell(0x80 + 4 * (3 - 1) + 4)).toEqual({ plan: 3, orientation: 4, stone: true });
    expect(colossusBoardCount(1)).toBe(13);
  });
});

describe("the events' writes", () => {
  test("Trial.start requests its draw first (spawn_salt), and the receipt's TrialStarted names the game", async () => {
    const p = provider({ spawn_salt: ["0x5a17"] });
    const started = { name: "TrialStarted", fields: { gameId: 7, player: "0xa11ce", context: "0x4e2001", deckSeed: "0xdec" } };
    const w = writer([started]);
    const result = await eventWrites(p, deployment(), createCodecs(), w).trial.start(puzzleContext(20_000));
    expect(result.gameId).toBe(7);
    expect(w.sent[0]!.map((c) => [c.contractAddress, c.entrypoint])).toEqual([["0x99", "request_random"], ["0x71", "start"]]);
    expect(w.sent[0]![0]!.calldata).toEqual(["0x71", "0x1", "0x5a17"]);
    expect(p.calls[0]).toMatchObject({ entrypoint: "spawn_salt", calldata: ["0xa11ce"] });
  });

  test("a move draws only when `draw(game).draws`; a surrender never", async () => {
    const draw = (draws: boolean) => ["0x7", "0x1", "0x2", "0x0", "0x1", draws ? "0x1" : "0x0", "0xd2a"];
    const w = writer();
    await eventWrites(provider({ draw: draw(true) }), deployment(), createCodecs(), w).trial.build(7, { orientation: 2, x: 10, y: 11 });
    await eventWrites(provider({ draw: draw(false) }), deployment(), createCodecs(), w).trial.discard(7);
    await eventWrites(provider(), deployment(), createCodecs(), w).trial.surrender(7);
    expect(w.sent.map((calls) => calls.map((c) => c.entrypoint))).toEqual([["request_random", "build"], ["discard"], ["surrender"]]);
    expect(w.sent[0]![1]!.calldata).toEqual(["0x7", "0x2", "0xa", "0xb"]);
  });

  test("the draws of the Tournament, the Joust's pairing, the boards' opens and the site's read their own salt views", async () => {
    const p = provider({ draw_salt: ["0x1"], pair_salt: ["0x2"] });
    const w = writer();
    const play = eventWrites(p, deployment(), createCodecs(), w);
    await play.tournament.draw(3000);
    await play.guild.pair(3000);
    await play.voyage.open(3000, 2);
    await play.masterpiece.open(3000, 2);
    await play.colossus.open(3000);
    expect(w.sent.map((calls) => calls.map((c) => `${c.contractAddress}.${c.entrypoint}`))).toEqual([
      ["0x99.request_random", "0x72.draw"],
      ["0x99.request_random", "0x73.pair"],
      ["0x99.request_random", "0x74.open"],
      ["0x99.request_random", "0x75.open"],
      ["0x99.request_random", "0x76.open"],
    ]);
    expect(p.calls.map((c) => `${c.entrypoint}(${c.calldata.join(",")})`)).toEqual([
      "draw_salt(0xbb8)",
      "pair_salt(0xbb8)",
      "draw_salt(0xa11ce,0xbb8,0x2)",
      "draw_salt(0xa11ce,0xbb8,0x2)",
      "draw_salt(0xbb8)",
    ]);
  });

  test("without a VRF provider a drawing write goes alone, and no salt is read", async () => {
    const d = resolveDeployment({ network: "testnet", file: NO_ECONOMY });
    expect(d.vrfProvider).toBe("");
    const p = provider();
    const w = writer();
    await eventWrites(p, d, createCodecs(), w).colossus.open(3000);
    expect(w.sent[0]!.map((c) => c.entrypoint)).toEqual(["open"]);
    expect(p.calls).toEqual([]);
  });

  test("Colossus.raiseAll raises several boards in one transaction, with no draw", async () => {
    const p = provider();
    const w = writer();
    await eventWrites(p, deployment(), createCodecs(), w).colossus.raiseAll(3000, [0, 1, 2]);
    expect(w.sent).toHaveLength(1);
    expect(w.sent[0]!.map((c) => `${c.contractAddress}.${c.entrypoint}(${c.calldata.join(",")})`)).toEqual(["0x76.raise(0xbb8,0x0)", "0x76.raise(0xbb8,0x1)", "0x76.raise(0xbb8,0x2)"]);
    expect(p.calls).toEqual([]);
  });

  test("a contract's revert is a typed refusal with the player's text; another stays a WriteError", async () => {
    const refused = eventWrites(provider(), deployment(), createCodecs(), writer([], "Failure reason: 'Puzzle: not the day's winner'.")).trial.claimPuzzle([1]);
    await expect(refused).rejects.toBeInstanceOf(RefusedError);
    await expect(refused).rejects.toMatchObject({ contract: "Trial", reason: "not-winner", message: "You did not finish first that day." });
    // The node may give the reason as its short string's hex
    const hex = `0x${Buffer.from("Joust: claimed").toString("hex")}`;
    await expect(eventWrites(provider(), deployment(), createCodecs(), writer([], hex)).guild.claim(3000)).rejects.toMatchObject({ reason: "claimed" });
    const other = eventWrites(provider(), deployment(), createCodecs(), writer([], "out of gas")).colossus.raise(3000, 1);
    await expect(other).rejects.toBeInstanceOf(WriteError);
    await expect(other).rejects.not.toBeInstanceOf(RefusedError);
  });

  test("the claims read their Cobbles from the receipt", async () => {
    const play = (events: WriteResult["events"]) => eventWrites(provider(), deployment(), createCodecs(), writer(events));
    const puzzle = await play([
      { name: "PuzzlePrizeClaimed", fields: { player: "0xa11ce", day: 1, cobbles: 250 } },
      { name: "PuzzlePrizeClaimed", fields: { player: "0xa11ce", day: 2, cobbles: 250 } },
    ]).trial.claimPuzzle([1, 2]);
    expect(puzzle.cobbles).toBe(500);
    const cup = await play([{ name: "TournamentClaimed", fields: { week: 3000, player: "0xa11ce", reached: 6, champion: true, cobbles: 300 } }]).tournament.claim(3000);
    expect(cup).toMatchObject({ cobbles: 300, reached: 6, champion: true });
    const voyage = await play([{ name: "ExpeditionClaimed", fields: { playerId: "0xa11ce", period: 3000, tier: 1, cobbles: 20 } }]).voyage.claim(3000);
    expect(voyage).toMatchObject({ tier: 1, cobbles: 20 });
  });

  test("the receipt events' selectors are the ABI's", () => {
    expect(createCodecs().Trial.eventSelector("TrialStarted")).toBe(selector("TrialStarted"));
    expect(createCodecs().Colossus.eventSelector("TilePlaced")).toBe(selector("TilePlaced"));
  });
});
