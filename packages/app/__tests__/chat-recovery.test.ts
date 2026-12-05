import { describe, expect, it, vi } from "vitest";
import { MockLedger, type MockChatSource } from "../src/data/mock/ledger";
import { mockSocial } from "../src/data/mock/overlay";
import type { GuildSource, SocialSource } from "../src/data/social-source";
import { memoryStore } from "./data-fakes";

// The chat's encryption whose first load fails (#1221, review): a subscription made then has no timer, and must hear again once
// a later read loads it, not only after a write or a remount.

const network = vi.hoisted(() => ({ fails: 1 }));
vi.mock("../src/data/encryption", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/data/encryption")>();
  return { ...actual, loadEncryption: () => (network.fails-- > 0 ? Promise.reject(new Error("the WebAssembly's fetch failed")) : actual.loadEncryption()) };
});

const ME = "0xabc001";

describe("a chat subscription made while the encryption's load fails (#1221)", () => {
  it("is woken by the next read that loads it", async () => {
    const store = memoryStore();
    const ledger = new MockLedger({ store: () => store, seller: "0x3", latencyMs: 0, now: () => 1_793_448_000 });
    const chat = (mockSocial(ledger) as SocialSource & GuildSource).chat as MockChatSource;
    const subscribers = (ledger as unknown as { chatSubscribers: Set<{ timer: unknown; dormant?: boolean }> }).chatSubscribers;
    const stop = chat.subscribe(ME, "world", () => {});
    await vi.waitFor(() => expect([...subscribers][0]!.dormant).toBe(true));
    expect([...subscribers][0]!.timer).toBeNull();
    await chat.overview(ME);
    expect([...subscribers][0]).toMatchObject({ dormant: false, timer: expect.anything() });
    stop();
  });
});
