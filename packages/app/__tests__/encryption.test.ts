import { afterEach, describe, expect, it, vi } from "vitest";

// The chat's encryption (#1221, `src/data/encryption.ts`): the home's chat badge loads it, but never before the home's first
// paint. The browser's paint reports are played by hand: jsdom has none.

const loadProtocol = vi.fn(async () => ({ seal: () => null }));
vi.mock("@paved/protocol", () => ({ loadProtocol }));

/** A `PerformanceObserver` that reports paints, the first contentful one when the test says so. */
function paintingBrowser() {
  const observers: ((list: { getEntriesByName: (name: string) => unknown[] }) => void)[] = [];
  let painted = false;
  vi.stubGlobal(
    "PerformanceObserver",
    Object.assign(
      class {
        constructor(readonly callback: (list: { getEntriesByName: (name: string) => unknown[] }) => void) {
          observers.push(callback);
        }
        observe() {}
        disconnect() {}
      },
      { supportedEntryTypes: ["paint"] },
    ),
  );
  vi.spyOn(performance, "getEntriesByName").mockImplementation((name: string) => (painted && name === "first-contentful-paint" ? [{} as PerformanceEntry] : []));
  return {
    paint() {
      painted = true;
      for (const o of observers) o({ getEntriesByName: (name) => (name === "first-contentful-paint" ? [{}] : []) });
    },
  };
}

const fresh = async () => {
  vi.resetModules();
  return import("../src/data/encryption");
};

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  vi.useRealTimers();
  loadProtocol.mockClear();
});

describe("the encryption's load (#1221)", () => {
  it("waits for the first paint before it fetches anything, then loads once", async () => {
    const browser = paintingBrowser();
    const { encryption, loadEncryption } = await fresh();
    const first = loadEncryption();
    const second = loadEncryption();
    await new Promise((r) => setTimeout(r, 20));
    expect(loadProtocol).not.toHaveBeenCalled();
    expect(() => encryption()).toThrow(/not loaded yet/);
    browser.paint();
    await expect(first).resolves.toBe(await second);
    expect(loadProtocol).toHaveBeenCalledTimes(1);
    expect(encryption()).toBe(await first);
  });

  it("loads at once when the page has painted already", async () => {
    const browser = paintingBrowser();
    browser.paint();
    const { loadEncryption } = await fresh();
    await loadEncryption();
    expect(loadProtocol).toHaveBeenCalledTimes(1);
  });

  it("goes on after a while with no paint (a tab opened in the background)", async () => {
    paintingBrowser();
    vi.useFakeTimers();
    const { FIRST_PAINT_WAIT_MS, loadEncryption } = await fresh();
    const loading = loadEncryption();
    await vi.advanceTimersByTimeAsync(FIRST_PAINT_WAIT_MS - 1);
    expect(loadProtocol).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(1);
    await loading;
    expect(loadProtocol).toHaveBeenCalledTimes(1);
  });
});
