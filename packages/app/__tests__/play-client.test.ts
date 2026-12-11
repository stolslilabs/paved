import { describe, expect, it, vi } from "vitest";

// The chain's sources of the Puzzle and the weekly events (#1329) on the app's deployment: a mode is the chain's where the deployment
// names its contracts, and its source is built once per signer, so what it keeps from its writes' receipts (the Expedition's draw of
// the day before the indexer has it) lasts between calls (`routes/sources.ts`' `lazyPlay` asks for it at each call).

const addresses: Record<string, string> = { Trial: "0x71", Voyage: "0x74", Guild: "" };

vi.mock("../src/data/chain-client", () => ({
  chainClient: () => ({ deployment: { addresses }, play: {}, now: async () => 0 }),
}));

const { playSource } = await import("../src/data/play-client");

describe("the chain's sources of the events (#1329)", () => {
  it("builds a mode's source once per signer: the same source at each call, another for another signer", () => {
    const alice = {} as never;
    const bob = {} as never;
    const first = playSource("expedition", alice);
    expect(first).not.toBeNull();
    expect(playSource("expedition", alice)).toBe(first);
    expect(playSource("expedition", bob)).not.toBe(first);
    expect(playSource("puzzle", null)).toBe(playSource("puzzle", null));
  });

  it("answers null for a mode whose contracts the deployment does not name: the mock answers it", () => {
    expect(playSource("joust", {} as never)).toBeNull();
    expect(playSource("masterpiece", null)).toBeNull();
  });
});
