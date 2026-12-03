/** The shadow run's comparison (scripts/services/shadow-compare.mts): `node --test scripts/services/shadow-compare.test.mts`. */
import assert from "node:assert/strict";
import { test } from "node:test";
import { ATTEMPTS, compare, type Get, quantile, run, type Sample, sampleOf, type Seen, targets, withoutBehind } from "./shadow-compare.mts";

const HEAD = '{"number":10,"hash":"0xa","timestamp":7}';
const seen = (body: string, status = 200, headers: Record<string, string> = { "content-type": "application/json" }): Seen => ({ status, headers, body, ms: 1 });
const ok = (rest: string, behind = 0, head = HEAD) => `{"version":1,"status":"ok","head":${head},"behind":${behind}${rest}}`;

test("behind is left out, and only behind", () => {
  assert.equal(withoutBehind(ok(',"x":1', 4)), `{"version":1,"status":"ok","head":${HEAD},"x":1}`);
  assert.equal(withoutBehind('{"version":1,"status":"loading","head":null}'), '{"version":1,"status":"loading","head":null}');
  // A `behind` deeper in the body is data: kept.
  const nested = `{"version":1,"status":"ok","head":${HEAD},"rows":{"behind":3}}`;
  assert.equal(withoutBehind(nested), nested);
});

test("the same answer at the same block, each process at its own distance to the tip, is the same", () => {
  assert.equal(compare("/v1/packs", seen(ok(',"packs":[]', 0)), seen(ok(',"packs":[]', 12))), null);
});

test("answers at two heights are asked again; the same height with another hash, or no head on one side, is a difference", () => {
  const other = '{"number":11,"hash":"0xb","timestamp":8}';
  assert.equal(compare("/v1/packs", seen(ok(',"packs":[]')), seen(ok(',"packs":[1]', 0, other))), "moved");
  const fork = '{"number":10,"hash":"0xf","timestamp":7}';
  const forked = compare("/v1/packs", seen(ok(',"packs":[]')), seen(ok(',"packs":[]', 0, fork)));
  assert.ok(forked !== null && forked !== "moved" && forked.what.startsWith("body"));
  const loading = compare("/v1/head", seen(ok("")), seen('{"version":1,"status":"loading","head":null}', 503));
  assert.deepEqual(loading, { target: "/v1/head", what: "status", ts: "200", rust: "503" });
  const crashed = compare("/v1/packs", seen(ok(',"packs":[]')), seen("Internal Server Error", 500, { "content-type": "text/plain" }));
  assert.deepEqual(crashed, { target: "/v1/packs", what: "status", ts: "200", rust: "500" });
});

test("a status, a header a client reads, the body's bytes and the keys' order are differences", () => {
  const a = seen(ok(',"a":1,"b":2'));
  assert.deepEqual(compare("/t", a, seen(ok(',"a":1,"b":2'), 500)), { target: "/t", what: "status", ts: "200", rust: "500" });
  const d = compare("/t", a, seen(ok(',"a":1,"b":2'), 200, { "content-type": "application/json", vary: "Origin" }));
  assert.deepEqual(d, { target: "/t", what: "header vary", ts: "(none)", rust: "Origin" });
  const order = compare("/t", a, seen(ok(',"b":2,"a":1')));
  assert.ok(order !== null && order !== "moved");
  assert.ok(order.what.startsWith("body, from character"));
  assert.ok(order.ts.includes('"a":1') && order.rust.includes('"b":2'));
});

test("the targets: the lists, the days, the golden player routes for each player, the games and the names", () => {
  const sample: Sample = { days: [12], players: [{ id: "0xp", day: 12 }], games: ["challenge/3"], names: ["Ana Bel"] };
  const all = targets(sample);
  assert.ok(all.includes("/v1/head") && all.includes("/v1/tournaments/12/leaderboard"));
  assert.ok(all.includes("/v1/players/0xp/quests?day=12") && all.includes("/v1/players/0xp/tournaments/12"));
  assert.ok(all.includes("/v1/games/challenge/3") && all.includes("/v1/names/Ana%20Bel"));
  assert.ok(!all.some((t) => t.includes("{")));
  assert.equal(new Set(all).size, all.length);
});

/** A fake indexer: answers by target, at a served block that the test may move. */
function fake(answers: Record<string, string>, head = () => HEAD): Get {
  return async (_base, target) => {
    const body = answers[target];
    if (body === undefined) return seen(`{"version":1,"status":"error","error":"not found","state":"ok","head":${head()}}`, 404);
    return seen(body.replace("HEAD", head()));
  };
}

test("the sample reads the latest days' leaderboards, one game per player and the names, from the reference", async () => {
  const get = fake({
    "/v1/tournaments?limit=2": ok(',"tournaments":[{"id":12},{"id":11}],"next":null'),
    "/v1/tournaments/12/leaderboard?limit=2": ok(',"entries":[{"player_id":"0x1","name":"ana"},{"player_id":"0x2","name":null}]'),
    "/v1/tournaments/11/leaderboard?limit=2": ok(',"entries":[{"player_id":"0x1"},{"player_id":"0x3"}]'),
    "/v1/players/0x1/games?limit=1": ok(',"games":[{"contract":"challenge","game_id":5}],"next":null'),
    "/v1/players/0x2/games?limit=1": ok(',"games":[],"next":null'),
  });
  assert.deepEqual(await sampleOf(get, "ts", 2), {
    days: [12, 11],
    players: [{ id: "0x1", day: 12 }, { id: "0x2", day: 12 }],
    games: ["challenge/5"],
    names: ["ana"],
  });
});

test("a run counts the same answers, asks a moved pair again, and reports a difference", async () => {
  const empty: Sample = { days: [], players: [], games: [], names: [] };
  const lists = Object.fromEntries(targets(empty).map((t) => [t, ok(`,"t":${JSON.stringify(t)}`).replace(HEAD, "HEAD")]));
  // The Rust side is one block behind on its first answer to /v1/head, then catches up; /v1/packs differs.
  let calls = 0;
  const later = '{"number":9,"hash":"0x9","timestamp":6}';
  const ts = fake(lists);
  const rust = fake({ ...lists, "/v1/packs": ok(',"t":"other"').replace(HEAD, "HEAD") }, () => (calls++ === 0 ? later : HEAD));
  const get: Get = (base, target) => (base === "ts" ? ts : rust)(base, target);
  const result = await run(get, "ts", "rust", empty, 0);
  assert.equal(result.asked, targets(empty).length);
  assert.deepEqual(result.moved, []);
  assert.deepEqual(result.differences.map((d) => d.target), ["/v1/packs"]);
  assert.equal(result.same, result.asked - 1);
});

test("quantiles by nearest rank", () => {
  assert.equal(quantile([], 0.99), 0);
  assert.equal(quantile([5, 1, 3], 0.5), 3);
  assert.equal(quantile(Array.from({ length: 100 }, (_, i) => i + 1), 0.99), 99);
});

test("a pair that never meets at one height, or an error on one side, fails the run", async () => {
  const empty: Sample = { days: [], players: [], games: [], names: [] };
  const lists = Object.fromEntries(targets(empty).map((t) => [t, ok(`,"t":${JSON.stringify(t)}`).replace(HEAD, "HEAD")]));
  const behind = '{"number":9,"hash":"0x9","timestamp":6}';
  let asked = 0;
  const ts = fake(lists);
  const rust: Get = async (base, target) => {
    if (target === "/v1/packs") return seen("Internal Server Error", 500, { "content-type": "text/plain" });
    if (target === "/v1/definitions") asked++;
    return fake(lists, () => (target === "/v1/definitions" ? behind : HEAD))(base, target);
  };
  const result = await run((base, target) => (base === "ts" ? ts : rust)(base, target), "ts", "rust", empty, 0);
  assert.equal(asked, ATTEMPTS);
  assert.deepEqual(result.moved, ["/v1/definitions"]);
  assert.deepEqual(
    result.differences.map((d) => [d.target, d.what, d.ts, d.rust]),
    [
      ["/v1/definitions", `served blocks did not meet in ${ATTEMPTS} attempts`, "10", "9"],
      ["/v1/packs", "status", "200", "500"],
    ],
  );
  assert.equal(result.same, result.asked - 2);
});

test("a request one side does not answer is a difference, and the run keeps what it found before and after", async () => {
  const empty: Sample = { days: [], players: [], games: [], names: [] };
  const lists = Object.fromEntries(targets(empty).map((t) => [t, ok(`,"t":${JSON.stringify(t)}`).replace(HEAD, "HEAD")]));
  const ts = fake(lists);
  const rust: Get = async (base, target) => {
    if (target === "/v1/skins") throw new Error("fetch failed");
    return fake({ ...lists, "/v1/packs": ok(',"t":"other"').replace(HEAD, "HEAD") })(base, target);
  };
  const result = await run((base, target) => (base === "ts" ? ts : rust)(base, target), "ts", "rust", empty, 0);
  assert.deepEqual(
    result.differences.map((d) => [d.target, d.what, d.ts, d.rust]),
    [
      ["/v1/packs", "body, from character 80", result.differences[0]!.ts, result.differences[0]!.rust],
      ["/v1/skins", "no answer", "HTTP 200", "no answer: fetch failed"],
    ],
  );
  assert.equal(result.same, result.asked - 2);
});
