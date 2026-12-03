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
  server: { origins: string[]; rate: number; burst: number };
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

const FILES: Record<string, Group[]> = { frame: FRAME };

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
  const server = serve(indexer, {
    allowedOrigins: group.server.origins,
    rateLimit: { rate: group.server.rate, burst: group.server.burst },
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
