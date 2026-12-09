// The golden answers of the read API (#1226): each group below is a database (a scenario of
// services/crates/indexer/tests/differential/, replayed through this indexer, or none: a fresh indexer, still loading), a
// server's options, and requests sent as they are written (method, raw target, headers). This server's answers (status,
// the headers a client reads, the body's bytes) are in services/crates/indexer/tests/differential/api/<file>.json; the Rust server must give the
// same (services/crates/indexer/tests/api.rs), and this test keeps this one to them.
//
// `PAVED_WRITE_GOLDEN=1 bun run test --filter @paved/indexer -- golden` writes the files instead: a new request, or a
// change of this server that the Rust one follows in the same pull request.
import { request as httpRequest } from "node:http";
import { readFileSync, writeFileSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { fileURLToPath } from "node:url";
import { describe, expect, test } from "vitest";
import { NameResolver } from "./names.ts";
import { serve } from "./server.ts";
import { FakeNode } from "./testing/fake-node.ts";
import { replay, type Scenario } from "./testing/scenario.ts";
import { indexerOf } from "./testing/setup.ts";

const DIR = fileURLToPath(new URL("../../../services/crates/indexer/tests/differential/api/", import.meta.url));
const SCENARIOS = fileURLToPath(new URL("../../../services/crates/indexer/tests/differential/", import.meta.url));
const WRITE = process.env.PAVED_WRITE_GOLDEN === "1";

/** The headers of an answer a client reads; the others (date, connection, length) are the HTTP stack's. */
const HEADERS = ["content-type", "cache-control", "vary", "access-control-allow-origin", "access-control-expose-headers", "retry-after"];

type Request = { method?: string; target: string; headers?: Record<string, string> };
type Group = {
  about: string;
  scenario: string | null;
  /** `names`: a names' resolver (never flushed) over these cached Cartridge usernames (null: looked up, none). */
  server: { origins: string[]; rate: number; burst: number; names?: Record<string, string | null> };
  requests: Request[];
};

const ORIGIN = "http://localhost:5173";
const OPEN = { origins: [ORIGIN], rate: 0, burst: 20 };
const get = (target: string, headers?: Record<string, string>): Request => (headers ? { target, headers } : { target });

/** The frame (the first part of #1226): the envelope, the errors, the states, CORS, the rate limit, `/v1/head`. */
const FRAME: Group[] = [
  {
    about: "A fresh indexer, loading: a route is 503, a bad request is still 400 or 404, with the state and no head.",
    scenario: null,
    server: OPEN,
    requests: [
      get("/v1/head"),
      get("/v1/head?x=1"),
      get("/v1/nope"),
      { method: "POST", target: "/v1/head" },
      // Targets the URL parser reads (the review of #1226): a backslash, an IPv6 host, more slashes, a malformed host.
      get("/v1\\head"),
      get("//[::1]/v1/head"),
      get("///indexer/v1/head"),
      get("//%zz/v1/head"),
      // Credentials are not the host (the second review of #1226).
      get("//%C3%A9@xn--a/v1/head"),
      get("//user:%FF@xn--a/v1/head"),
    ],
  },
  {
    about: "Served: the head, the parameters refused, the unknown routes, the methods, the targets the URL parser reads.",
    scenario: "follow.json",
    server: OPEN,
    requests: [
      get("/v1/head"),
      get("/v1/head?"),
      get("/v1/head?&"),
      get("/v1/head?x=1"),
      get("/v1/head?x=1&x=2"),
      get("/v1/head?=1"),
      get("/v1/head?x=%ZZ"),
      get("/v1/head?%E2%82%AC=1"),
      get("/v1/head?a+b=1"),
      get("/v1/head?%22=1"),
      ...["/", "/head", "/v2/head", "/v1", "/v1/", "/v1/nope", "/v1/head/", "/v1/head/x", "/V1/head", "/v1/tournaments/", "/v1/tournaments/1/x"].map((t) => get(t)),
      get("/v1/../v1/head"),
      get("/v1/./head"),
      get("/v1/%2e%2E/v1/head"),
      get("/v1/head/.."),
      get("//indexer/v1/head"),
      get("//indexer:8787/v1/head"),
      get("//x:y"),
      get("/v1\\head"),
      get("/v1\\head?x=1"),
      get("//[::1]/v1/head"),
      get("//[::1]:8787/v1/head"),
      get("//[zz]/v1/head"),
      get("///indexer/v1/head"),
      get("////indexer/v1/../v1/head"),
      get("/\\indexer/v1/head"),
      get("/\\/indexer/v1/head"),
      get("//%zz/v1/head"),
      get("//a%20b/v1/head"),
      get("//user:pw@indexer/v1/head"),
      get("//indexer:99999/v1/head"),
      get("//1.2.3.4.5/v1/head"),
      get("//0x7f.1/v1/head"),
      get("//xn--a/v1/head"),
      get("//%78n--/v1/head"),
      get("//xn--%C3%A9/v1/head"),
      get("//%C3%A9@xn--a/v1/head"),
      get("//user:%FF@xn--a/v1/head"),
      get("//a@b@xn--a:8787/v1/head"),
      get("//xn--a@xn--%C3%A9/v1/head"),
      get("/v1/%68ead"),
      get("/v1/head%3Fx=1"),
      get("http://indexer/v1/head"),
      { method: "POST", target: "/v1/head" },
      { method: "OPTIONS", target: "/v1/head", headers: { origin: ORIGIN } },
      { method: "DELETE", target: "/v1/nope" },
      get("/v1/head", { origin: ORIGIN }),
      get("/v1/head", { origin: "http://evil.example" }),
      get("/v1/nope", { origin: ORIGIN }),
    ],
  },
  {
    about: "No origin allowed: none is echoed.",
    scenario: "follow.json",
    server: { origins: [], rate: 0, burst: 20 },
    requests: [get("/v1/head", { origin: ORIGIN })],
  },
  {
    about: "Halted: 503 with the reason.",
    scenario: "halt-unknown.json",
    server: OPEN,
    requests: [get("/v1/head"), get("/v1/nope"), get("/v1/head?x=1")],
  },
  {
    about:
      "The rate limit (1 a second, a burst of 3, all sent within a second): the burst, then 429 with Retry-After; " +
      "X-Forwarded-For from this loopback peer names the client; a method other than GET takes a token too.",
    scenario: "follow.json",
    server: { origins: [ORIGIN], rate: 1, burst: 3 },
    requests: [
      get("/v1/head", { origin: ORIGIN }),
      get("/v1/nope"),
      { method: "POST", target: "/v1/head" },
      get("/v1/head", { origin: ORIGIN }),
      get("/v1/head"),
      get("/v1/head", { "x-forwarded-for": "203.0.113.1" }),
      get("/v1/head", { "x-forwarded-for": "198.51.100.7, 203.0.113.2" }),
      get("/v1/head", { "x-forwarded-for": "nonsense" }),
    ],
  },
];

const pad = (id: string) => `0x${id.padStart(64, "0")}`;
/** The scenario's players: A and B play, C is attacked and renamed, R refers, Z is unknown. */
const PA = pad("a1");
const PB = pad("b2");
const PC = pad("c3");
const PR = pad("d4");
const PZ = pad("f9");
const player = (id: string, rest = "") => get(`/v1/players/${id}${rest}`);

/** The player's routes (the second part of #1226): `/v1/players/{id}` and its sub-routes, valid, edge and invalid. */
const PLAYERS: Group[] = [
  {
    about: "A fresh indexer, loading: a player route is 503, a bad one 400 or 404.",
    scenario: null,
    server: OPEN,
    requests: [player(PA), player("0xa1"), player(PA, "/quests?day=x"), player(PA, "/nope")],
  },
  {
    about: "A player, its stats and unsettled games, its name on chain; the id's forms.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      player(PA),
      player(PB),
      player(PC),
      player(PZ),
      player(PA),
      player(pad("A1")),
      player("0xa1"),
      player(`0x${"g".repeat(64)}`),
      player(`0x08${"0".repeat(61)}1`),
      player(`0x${"f".repeat(64)}`),
      player(PA, "?x=1"),
      player(PA, "/"),
      player(""),
      get("/v1/players"),
      player(PA, "/nope"),
      player(PA, "/quests/x"),
      player("%30x" + PA.slice(2)),
    ],
  },
  {
    about: "Quests, achievements, claims: the day of the served block by default, a day given, the days refused.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      player(PA, "/quests"),
      player(PA, "/quests?day=11"),
      player(PA, "/quests?day=12"),
      player(PB, "/quests?day=11"),
      player(PA, "/quests?day=0"),
      player(PA, "/quests?day=104249991373"),
      player(PA, "/quests?day=104249991374"),
      player(PA, "/quests?day=01"),
      player(PA, "/quests?day=-1"),
      player(PA, "/quests?day="),
      player(PA, "/quests?day=1&day=2"),
      player(PA, "/quests?limit=1"),
      player(PA, "/achievements"),
      player(PB, "/achievements"),
      player(PZ, "/achievements"),
      player(PA, "/achievements?day=1"),
      player(PA, "/claims"),
      player(PA, "/claims?day=11"),
      player(PA, "/claims?day=3"),
      player(PB, "/claims?day=11"),
      player(PA, "/claims?day=x"),
    ],
  },
  {
    about: "Cobbles, skins, packs, referrals and the Vault's claims; the cursors.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      player(PA, "/cobbles"),
      player(PB, "/cobbles"),
      player(PZ, "/cobbles"),
      player(PA, "/cobbles?x=1"),
      player(PA, "/skins"),
      player(PB, "/skins"),
      player(PA, "/packs"),
      player(PA, "/packs?limit=1"),
      player(PA, "/packs?limit=1&before=8:2:1"),
      player(PA, "/packs?before=5:2:1"),
      player(PA, "/packs?before=0:0:0"),
      player(PB, "/packs"),
      player(PA, "/packs?limit=0"),
      player(PA, "/packs?limit=101"),
      player(PA, "/packs?limit=100"),
      player(PA, "/packs?before=5:2"),
      player(PA, "/packs?before=05:2:1"),
      player(PR, "/referrals"),
      player(PB, "/referrals"),
      player(PA, "/referrals"),
      player(PA, "/vault/claims"),
      player(PA, "/vault/claims?limit=1"),
      player(PA, "/vault/claims?limit=1&before=8:0:0"),
      player(PB, "/vault/claims"),
      player(PA, "/vault/claims?before=x"),
      player(PA, "/vault"),
      player(PA, "/vault/nope"),
    ],
  },
  {
    about: "Games, attacks and defences, one attack, a tournament's entry.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      player(PA, "/games"),
      player(PB, "/games"),
      player(PZ, "/games"),
      player(PA, "/games?contract=challenge"),
      player(PA, "/games?contract=tutorial"),
      player(PA, "/games?limit=1"),
      player(PA, "/games?limit=1&before=1040000:challenge:4"),
      player(PA, "/games?before=1008000:challenge:3&contract=challenge"),
      player(PA, "/games?before=1008000:challenge:4294967296"),
      player(PA, "/games?before=1008000:challenge:0"),
      player(PA, "/games?before=x"),
      player(PA, "/attacks"),
      player(PB, "/attacks"),
      player(PA, "/defences"),
      player(PB, "/defences"),
      player(PA, "/attacks?limit=1"),
      player(PA, "/defences?limit=1&before=1"),
      player(PA, "/attacks/1"),
      player(PA, "/attacks/2"),
      player(PA, "/attacks/3"),
      player(PC, "/attacks/1"),
      player(PA, "/attacks/x"),
      player(PA, "/attacks/4294967296"),
      player(PA, "/attacks/1?x=1"),
      player(PA, "/attacks/1/x"),
      player(PA, "/attacks/"),
      player(PA, "/tournaments/11"),
      player(PB, "/tournaments/11"),
      player(PA, "/tournaments/12"),
      player(PZ, "/tournaments/11"),
      player(PA, "/tournaments/0"),
      player(PA, "/tournaments/x"),
      player(PA, "/tournaments/104249991374"),
      player(PA, "/tournaments"),
    ],
  },
  {
    about: "Halted: a player route is 503 with the reason.",
    scenario: "halt-unknown.json",
    server: OPEN,
    requests: [player(PA), player(PA, "/games?limit=0")],
  },
];

/** The other routes (the third part of #1226): tournaments, leaderboards, packs, skins, definitions, names and games. */
const ROUTES: Group[] = [
  {
    about: "A fresh indexer, loading: a route is 503, a bad one 400 or 404.",
    scenario: null,
    server: OPEN,
    requests: [
      get("/v1/tournaments"),
      get("/v1/tournaments/11/leaderboard?limit=0"),
      get("/v1/names/ab"),
      get("/v1/games/challenge/1"),
      get("/v1/games/tutorial/1"),
      get("/v1/definitions/x"),
    ],
  },
  {
    about: "Tournaments: the list and its cursor, one tournament with its economy, the ids refused.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      get("/v1/tournaments"),
      get("/v1/tournaments?limit=1"),
      get("/v1/tournaments?limit=1&before=12"),
      get("/v1/tournaments?before=11"),
      get("/v1/tournaments?before=0"),
      get("/v1/tournaments?before=104249991374"),
      get("/v1/tournaments?before=x"),
      get("/v1/tournaments?limit=0"),
      get("/v1/tournaments?limit=101"),
      get("/v1/tournaments?offset=1"),
      get("/v1/tournaments/11"),
      get("/v1/tournaments/12"),
      get("/v1/tournaments/13"),
      get("/v1/tournaments/0"),
      get("/v1/tournaments/104249991373"),
      get("/v1/tournaments/104249991374"),
      get("/v1/tournaments/011"),
      get("/v1/tournaments/x"),
      get("/v1/tournaments/11?limit=1"),
      get("/v1/tournaments/"),
      get("/v1/tournaments/11/"),
      get("/v1/tournaments/x/nope"),
    ],
  },
  {
    about: "Leaderboards: the pages, the offsets, the names on chain, the parameters refused.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      get("/v1/tournaments/11/leaderboard"),
      get("/v1/tournaments/12/leaderboard"),
      get("/v1/tournaments/13/leaderboard"),
      get("/v1/tournaments/0/leaderboard"),
      get("/v1/tournaments/11/leaderboard?limit=1"),
      get("/v1/tournaments/11/leaderboard?limit=1&offset=1"),
      get("/v1/tournaments/11/leaderboard?limit=2"),
      get("/v1/tournaments/11/leaderboard?offset=5"),
      get("/v1/tournaments/11/leaderboard?offset=2147483648"),
      get("/v1/tournaments/11/leaderboard?offset=2147483649"),
      get("/v1/tournaments/11/leaderboard?offset=-1"),
      get("/v1/tournaments/11/leaderboard?limit=0"),
      get("/v1/tournaments/11/leaderboard?before=1"),
      get("/v1/tournaments/x/leaderboard"),
      get("/v1/tournaments/11/leaderboard/x"),
    ],
  },
  {
    about: "Packs, skins and the definitions.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      get("/v1/packs"),
      get("/v1/packs?x=1"),
      get("/v1/packs/1"),
      get("/v1/skins"),
      get("/v1/skins?theme=1"),
      get("/v1/skins?theme=2"),
      get("/v1/skins?theme=255"),
      get("/v1/skins?theme=0"),
      get("/v1/skins?theme=256"),
      get("/v1/skins?theme=x"),
      get("/v1/skins?theme=1&theme=2"),
      get("/v1/definitions"),
      get("/v1/definitions?day=1"),
      get("/v1/definitions/"),
    ],
  },
  {
    about: "Names: held on chain (any case, a former name, non-Latin), held by nobody, refused, percent-encoding.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      get("/v1/names/Mossy%20Mason"),
      get("/v1/names/mossy%20MASON"),
      get("/v1/names/%C3%89lodie"),
      get("/v1/names/%C3%A9LODIE"),
      get("/v1/names/%E6%9D%8E%E5%B0%8F%E9%BE%99"),
      get("/v1/names/Nobody"),
      get("/v1/names/ab"),
      get("/v1/names/Mossy%20%20Mason"),
      get("/v1/names/-Mossy"),
      get("/v1/names/abcdefghijklmnop"),
      get("/v1/names/%zz"),
      get("/v1/names/%C3"),
      get("/v1/names/a%2Fb"),
      get("/v1/names/Nobody?x=1"),
      get("/v1/names/"),
      get("/v1/names"),
      get("/v1/names/a/b"),
    ],
  },
  {
    about: "Games: one game, unknown, the contract and the id refused.",
    scenario: "player.json",
    server: OPEN,
    requests: [
      get("/v1/games/challenge/1"),
      get("/v1/games/challenge/2"),
      get("/v1/games/challenge/3"),
      get("/v1/games/challenge/4"),
      get("/v1/games/challenge/99"),
      get("/v1/games/challenge/0"),
      get("/v1/games/challenge/4294967295"),
      get("/v1/games/challenge/4294967296"),
      get("/v1/games/challenge/01"),
      get("/v1/games/challenge/"),
      get("/v1/games/tutorial/1"),
      get("/v1/games/Challenge/1"),
      get("/v1/games/challenge/1?x=1"),
      get("/v1/games/challenge"),
      get("/v1/games/challenge/1/x"),
    ],
  },
  {
    about:
      "With the names' resolver: a player with no name on chain shows its cached Cartridge username, a name on chain wins, " +
      "an unknown or nameless player is null; the name route finds a cached username.",
    scenario: "player.json",
    server: { ...OPEN, names: { [PB]: "Ada Mason", [PA]: "Not Shown", [PZ]: null } },
    requests: [
      get("/v1/tournaments/11/leaderboard"),
      get("/v1/tournaments/11/leaderboard"),
      get("/v1/tournaments/12/leaderboard"),
      player(PB),
      player(PA),
      player(PZ),
      player(PR),
      player(PB, "/tournaments/11"),
      player(PA, "/tournaments/11"),
      get("/v1/names/Ada%20Mason"),
      get("/v1/names/ada%20mason"),
      get("/v1/names/Not%20Shown"),
    ],
  },
  {
    about: "Halted: these routes are 503 with the reason.",
    scenario: "halt-unknown.json",
    server: OPEN,
    requests: [get("/v1/tournaments"), get("/v1/names/Mossy%20Mason"), get("/v1/games/challenge/1")],
  },
];

const FILES: Record<string, Group[]> = { frame: FRAME, players: PLAYERS, routes: ROUTES };

type Answer = { status: number; headers: Record<string, string>; body: string };

function send(port: number, request: Request): Promise<Answer> {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      { host: "127.0.0.1", port, method: request.method ?? "GET", path: request.target, headers: request.headers ?? {}, agent: false },
      (res) => {
        let body = "";
        res.setEncoding("utf8");
        res.on("data", (chunk) => (body += chunk));
        res.on("end", () => {
          const headers: Record<string, string> = {};
          for (const name of HEADERS) {
            const value = res.headers[name];
            if (value !== undefined) headers[name] = String(value);
          }
          resolve({ status: res.statusCode!, headers, body });
        });
      },
    );
    req.on("error", reject);
    req.end();
  });
}

async function answers(group: Group) {
  const indexer =
    group.scenario === null
      ? indexerOf(new FakeNode())
      : (await replay(JSON.parse(readFileSync(`${SCENARIOS}${group.scenario}`, "utf8")) as Scenario)).indexer;
  const cached = group.server.names;
  if (cached) indexer.store.putNames(Object.entries(cached).map(([address, name]) => ({ address, name, checked_at: Date.now() })));
  const server = serve(indexer, {
    allowedOrigins: group.server.origins,
    rateLimit: { rate: group.server.rate, burst: group.server.burst },
    // Never flushed: the names are the cache's.
    names: cached ? new NameResolver({ store: indexer.store, lookup: () => new Promise(() => {}) }) : undefined,
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const port = (server.address() as AddressInfo).port;
    const exchanges = [];
    for (const request of group.requests) exchanges.push({ request, answer: await send(port, request) });
    return { about: group.about, scenario: group.scenario, server: group.server, exchanges };
  } finally {
    server.close();
  }
}

describe("the golden answers of the read API (#1226)", () => {
  for (const [name, groups] of Object.entries(FILES)) {
    test(name, async () => {
      const recorded = { groups: [] as Awaited<ReturnType<typeof answers>>[] };
      for (const group of groups) recorded.groups.push(await answers(group));
      const file = `${DIR}${name}.json`;
      if (WRITE) writeFileSync(file, `${JSON.stringify(recorded, null, 1)}\n`);
      expect(recorded).toEqual(JSON.parse(readFileSync(file, "utf8")));
    });
  }
});
