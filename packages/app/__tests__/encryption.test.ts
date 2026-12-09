import { afterEach, describe, expect, it, vi } from "vitest";

// The chat's encryption (#1221, `src/data/encryption.ts`): loaded once, at the chat's first read or guild write; a failed load
// is tried again at the next call. The home never loads it: its chat badge needs no key (`home-chat-badge.test.tsx`).

const network = vi.hoisted(() => ({ fails: 0 }));
const loadProtocol = vi.fn(async () => {
  if (network.fails-- > 0) throw new Error("the WebAssembly's fetch failed");
  return { seal: () => null };
});
vi.mock("@paved/protocol", () => ({ loadProtocol }));

const fresh = async () => {
  vi.resetModules();
  return import("../src/data/encryption");
};

afterEach(() => {
  network.fails = 0;
  loadProtocol.mockClear();
});

describe("the encryption's load (#1221)", () => {
  it("loads once, and answers it at once after", async () => {
    const { encryption, loadEncryption } = await fresh();
    expect(() => encryption()).toThrow(/not loaded yet/);
    const first = loadEncryption();
    const second = loadEncryption();
    await expect(first).resolves.toBe(await second);
    expect(loadProtocol).toHaveBeenCalledTimes(1);
    expect(encryption()).toBe(await first);
  });

  it("tries a failed load again at the next call", async () => {
    network.fails = 1;
    const { loadEncryption } = await fresh();
    await expect(loadEncryption()).rejects.toThrow(/fetch failed/);
    await expect(loadEncryption()).resolves.toBeTruthy();
    expect(loadProtocol).toHaveBeenCalledTimes(2);
  });
});
