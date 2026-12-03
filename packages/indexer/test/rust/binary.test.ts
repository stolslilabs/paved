// The checks the devnet harness holds the Rust binary to (binary.ts), against a fake node and a fake binary.
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, test } from "vitest";
import { nodeTip, reachesTip, sample } from "./binary.ts";

const hash = (n: number) => `0x${(0xb000 + n).toString(16)}`;
let servers: Server[] = [];

async function listen(handle: (body: string) => unknown): Promise<number> {
  const server = createServer((request, response) => {
    let body = "";
    request.on("data", (chunk: Buffer) => (body += chunk.toString()));
    request.on("end", () => response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(handle(body))));
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return (server.address() as AddressInfo).port;
}

/** A node at `tip`, whose block n has hash(n). */
const node = (tip: () => number) =>
  listen((body) => {
    const { method, params } = JSON.parse(body) as { method: string; params: { block_id: { block_number: number } } };
    return { result: method === "starknet_blockNumber" ? tip() : { block_hash: hash(params.block_id.block_number) } };
  });

/** A binary serving block `at()` (its hash given by `hashOf`), or nothing listening when `at` is null. */
const binary = (at: () => number, status = "ok", hashOf = hash) =>
  listen(() => ({ status, head: { number: at(), hash: hashOf(at()) }, behind: 0 }));

afterEach(() => {
  for (const server of servers) server.close();
  servers = [];
});

describe("the binary at a stop", () => {
  test("passes once it serves the node's tip", async () => {
    let at = 8;
    const url = `http://127.0.0.1:${await node(() => 10)}`;
    const port = await binary(() => at);
    setTimeout(() => (at = 10), 150);
    expect(await reachesTip(url, port, 2_000, () => true)).toBeNull();
  });

  test("fails when it stopped following (stuck behind the node's tip)", async () => {
    const url = `http://127.0.0.1:${await node(() => 20)}`;
    const port = await binary(() => 10);
    expect(await reachesTip(url, port, 300, () => true)).toMatch(/did not reach block 20 .*serving 10/);
  });

  test("fails when it no longer answers, or exited", async () => {
    const url = `http://127.0.0.1:${await node(() => 20)}`;
    const closed = await binary(() => 20);
    servers.pop()!.close();
    expect(await reachesTip(url, closed, 300, () => true)).toMatch(/did not reach block 20 .*not answering/);
    expect(await reachesTip(url, closed, 300, () => false)).toMatch(/exited before reaching block 20/);
  });

  test("is held to the last tip seen when the node is already stopped", async () => {
    const url = `http://127.0.0.1:${await node(() => 20)}`;
    const known = await nodeTip(url);
    servers.shift()!.close();
    expect(await reachesTip(url, await binary(() => 20), 300, () => true, known)).toBeNull();
    expect(await reachesTip(url, await binary(() => 15), 300, () => true, known)).toMatch(/did not reach block 20/);
    expect(await reachesTip(url, await binary(() => 20, "ok", () => "0xdead"), 300, () => true, known)).toMatch(/did not reach/);
  });

  test("fails on a halt, and on a tip block that is not the node's", async () => {
    const url = `http://127.0.0.1:${await node(() => 20)}`;
    expect(await reachesTip(url, await binary(() => 20, "halted"), 300, () => true)).toMatch(/halted/);
    expect(await reachesTip(url, await binary(() => 20, "ok", () => "0xdead"), 300, () => true)).toMatch(/did not reach block 20/);
  });
});

describe("the binary while its indexer runs", () => {
  test("every head it serves is the node's block", async () => {
    const url = `http://127.0.0.1:${await node(() => 20)}`;
    expect(await sample(url, await binary(() => 12))).toEqual({ served: 12 });
    expect((await sample(url, await binary(() => 12, "ok", () => "0xdead"))).mismatch).toMatch(/block 12: served 0xdead/);
    expect((await sample(url, await binary(() => 12, "halted"))).problem).toMatch(/halted/);
  });
});
