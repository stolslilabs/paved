/** The shadow run's comparison (scripts/services/shadow-compare.mts): `node --test scripts/services/shadow-compare.test.mts`. */
import assert from "node:assert/strict";
import { test } from "node:test";
import { type Clock, compare, type Get, quantile, run, type Sample, sampleOf, type Seen, targets, withoutBehind } from "./shadow-compare.mts";

const head = (n: number, hash = `0x${n}`) => `{"number":${n},"hash":"${hash}","timestamp":7}`;
const seen = (body: string, status = 200, headers: Record<string, string> = { "content-type": "application/json" }): Seen => ({ status, headers, body, ms: 1 });
const ok = (rest: string, h = head(10), behind = 0) => `{"version":1,"status":"ok","head":${h},"behind":${behind}${rest}}`;
const none: Sample = { days: [], players: [], games: [], names: [] };
const eight: Sample = { days: [12, 11], players: Array.from({ length: 8 }, (_, i) => ({ id: `0x${i}`, day: 12 })), games: ["challenge/1"], names: ["ana"] };
/** A fake indexer at the height `height(target)`; `body(target)` changes an answer. */
const fake = (height: (t: string) => number, body = (t: string) => `,"t":${JSON.stringify(t)}`): Get => async (_b, t) => seen(ok(body(t), head(height(t))));
const both = (ts: Get, rust: Get): Get => (base, t) => (base === "ts" ? ts : rust)(base, t);
const clock = (): Clock & { at: number; slept: number } => {
  const c = { at: 0, slept: 0, now: () => c.at, sleep: async (ms: number) => { c.at += ms; c.slept += ms; } };
  return c;
};

test("behind is left out, and only at the envelope", () => {
  assert.equal(withoutBehind(ok(',"x":1', head(10), 4)), `{"version":1,"status":"ok","head":${head(10)},"x":1}`);
  const nested = `{"version":1,"status":"ok","head":${head(10)},"rows":{"behind":3}}`;
  assert.equal(withoutBehind(nested), nested);
  assert.equal(compare("/v1/packs", seen(ok("", head(10), 0)), seen(ok("", head(10), 12))), null);
});

test("only two 200s at two heights are asked again; anything else differing is a difference at once", () => {
  assert.equal(compare("/t", seen(ok("")), seen(ok("", head(11)))), "moved");
  const differs = (ts: Seen, rust: Seen) => {
    const d = compare("/t", ts, rust);
    assert.ok(d !== null && d !== "moved");
    return d.what;
  };
  assert.equal(differs(seen(ok("")), seen(`{"version":1,"status":"rewinding","head":${head(9)}}`, 503)), "status");
  assert.equal(differs(seen(ok("")), seen("Internal Server Error", 500, { "content-type": "text/plain" })), "status");
  assert.ok(differs(seen(ok("")), seen(ok("", head(10, "0xf")))).startsWith("body"));
  assert.equal(differs(seen(ok("")), seen(ok(""), 200, { "content-type": "application/json", vary: "Origin" })), "header vary");
  assert.ok(differs(seen(ok(',"a":1,"b":2')), seen(ok(',"b":2,"a":1'))).startsWith("body, from character"));
});

test("the targets (the lists, the days, the golden player routes, the games, the names), and the quantiles", () => {
  const all = targets({ days: [12], players: [{ id: "0xp", day: 12 }], games: ["challenge/3"], names: ["Ana Bel"] });
  for (const t of ["/v1/head", "/v1/tournaments/12/leaderboard", "/v1/players/0xp", "/v1/players/0xp/quests?day=12", "/v1/players/0xp/tournaments/12", "/v1/games/challenge/3", "/v1/names/Ana%20Bel"]) assert.ok(all.includes(t), t);
  assert.equal(new Set(all).size, all.length);
  assert.equal(targets(eight).length, 7 + 6 + 8 * 18 + 2);
  assert.deepEqual([quantile([], 0.99), quantile([5, 1, 3], 0.5), quantile(Array.from({ length: 100 }, (_, i) => i + 1), 0.99)], [0, 3, 99]);
});

test("the sample reads the latest days' leaderboards, a game per player and the names, from the reference", async () => {
  const answers: Record<string, string> = {
    "/v1/tournaments?limit=2": ok(',"tournaments":[{"id":12},{"id":11}]'),
    "/v1/tournaments/12/leaderboard?limit=2": ok(',"entries":[{"player_id":"0x1","name":"ana"},{"player_id":"0x2","name":null}]'),
    "/v1/tournaments/11/leaderboard?limit=2": ok(',"entries":[{"player_id":"0x3"}]'),
    "/v1/players/0x1/games?limit=1": ok(',"games":[{"contract":"challenge","game_id":5}]'),
    "/v1/players/0x2/games?limit=1": ok(',"games":[]'),
  };
  const sample = await sampleOf(async (_b, t) => seen(answers[t]!), "ts", 2);
  assert.deepEqual(sample, { days: [12, 11], players: [{ id: "0x1", day: 12 }, { id: "0x2", day: 12 }], games: ["challenge/5"], names: ["ana"] });
});

test("a run: a pair one block apart is asked again; a 500, a dropped request and another body are differences", async () => {
  let first = true;
  const rust: Get = async (b, t) => {
    if (t === "/v1/skins") throw new Error("fetch failed");
    if (t === "/v1/definitions") return seen("Internal Server Error", 500, { "content-type": "text/plain" });
    const late = t === "/v1/head" && first;
    if (late) first = false;
    return fake(() => (late ? 9 : 10), (x) => (x === "/v1/packs" ? ',"t":"other"' : `,"t":${JSON.stringify(x)}`))(b, t);
  };
  const result = await run(both(fake(() => 10), rust), "ts", "rust", none, 0, 60_000, clock());
  assert.deepEqual(result.moved, []);
  assert.deepEqual(
    result.differences.map((d) => [d.target, d.what.split(",")[0], d.rust.slice(0, 9)]),
    [["/v1/definitions", "status", "500"], ["/v1/packs", "body", result.differences[1]!.rust.slice(0, 9)], ["/v1/skins", "no answer", "no answer"]],
  );
  assert.equal(result.same, result.asked - 3);
});

test("a lasting skew costs one pair's retries, not the run's, and every pair is reported", async () => {
  const c = clock();
  const result = await run(both(fake(() => 10), fake(() => 9)), "ts", "rust", eight, 5_000, 15 * 60_000, c);
  assert.equal(result.asked, targets(eight).length);
  assert.equal(result.differences.length, result.asked);
  assert.ok(result.differences.every((d) => d.what === "served blocks did not meet" && d.ts === "10" && d.rust === "9"));
  assert.equal(c.slept, 5 * 5_000);
});

test("past the run's budget the targets left are one difference, and the run still ends with its result", async () => {
  const c = clock();
  const slow: Get = async (b, t) => {
    c.at += 10_000;
    return fake(() => 10)(b, t);
  };
  const result = await run(both(slow, fake(() => 10)), "ts", "rust", eight, 0, 60_000, c);
  assert.equal(result.asked, 7);
  assert.deepEqual(result.differences, [{ target: targets(eight)[7], what: "run budget of 60 s spent", ts: `${targets(eight).length - 7} targets not asked`, rust: "" }]);
});
