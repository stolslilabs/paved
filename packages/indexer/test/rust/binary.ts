// The checks the devnet harness (spawn.ts) holds the production Rust binary to, against the node it follows. Tests run on
// a seeded store; the store fill is I3b.

export type Head = { status?: string; reason?: string; head?: { number: number; hash: string } | null; behind?: number };

/** The `/v1/head` answer on `port`, or null when nothing answers there. */
export async function head(port: number): Promise<Head | null> {
  try {
    return (await (await fetch(`http://127.0.0.1:${port}/v1/head`)).json()) as Head;
  } catch {
    return null;
  }
}

export async function rpc(url: string, method: string, params: unknown = []): Promise<unknown> {
  const answer = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  return ((await answer.json()) as { result: unknown }).result;
}

const hashAt = async (url: string, number: number) =>
  BigInt(((await rpc(url, "starknet_getBlockWithTxHashes", { block_id: { block_number: number } })) as { block_hash: string }).block_hash);

/** The node's tip: its number and the hash of that block. */
export type Tip = { number: number; hash: bigint };

export async function nodeTip(url: string): Promise<Tip> {
  const number = (await rpc(url, "starknet_blockNumber")) as number;
  return { number, hash: await hashAt(url, number) };
}

/**
 * The head the binary on `port` serves now: a `problem` (halted), or a `mismatch` when it serves a block that is not the
 * node's (checked twice). A mismatch is a fault only when it lasts: a block the node replaced is served until the
 * binary's next check finds it, as the TypeScript indexer does. Nothing served yet is neither.
 */
export async function sample(url: string, port: number): Promise<{ served?: number; problem?: string; mismatch?: string }> {
  const rust = await head(port);
  if (rust?.status === "halted") return { problem: `halted: ${rust.reason}` };
  if (!rust?.head) return {};
  if ((await hashAt(url, rust.head.number)) === BigInt(rust.head.hash)) return { served: rust.head.number };
  const again = (await head(port))?.head;
  if (again?.number === rust.head.number && (await hashAt(url, again.number)) !== BigInt(again.hash)) {
    return { mismatch: `block ${again.number}: served ${again.hash}, not the node's` };
  }
  return { served: rust.head.number };
}

/**
 * At a stop: null once the binary on `port` serves the node's tip of now (status ok, the node's hash), else the problem,
 * after `ceiling` ms or as soon as `alive()` turns false. A node already stopped (a test's teardown stops it with the
 * indexer) leaves `known`, the last tip seen while it ran, as the target.
 */
export async function reachesTip(
  url: string,
  port: number,
  ceiling: number,
  alive: () => boolean,
  known: Tip | null = null,
): Promise<string | null> {
  const target = await nodeTip(url).catch(() => known);
  if (!target) return "the node is gone and no tip was seen";
  const deadline = Date.now() + ceiling;
  for (;;) {
    if (!alive()) return `exited before reaching block ${target.number}`;
    const last = await head(port);
    if (last?.status === "halted") return `halted: ${last.reason}`;
    const served = last?.head;
    if (last?.status === "ok" && served && served.number >= target.number) {
      const hash =
        served.number === target.number ? target.hash : await hashAt(url, served.number).catch(() => null);
      if (hash === BigInt(served.hash)) return null;
    }
    if (Date.now() > deadline) {
      return `did not reach block ${target.number} within ${ceiling} ms (serving ${served ? served.number : "nothing"}${last ? "" : ", not answering"})`;
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
}
