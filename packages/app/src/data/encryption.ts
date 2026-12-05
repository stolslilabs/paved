// The end-to-end encryption of the chat (#997, #1221): the one place of the app that chooses its code. Today the services'
// `protocol` crate built to WebAssembly (`@paved/protocol`), the same code the social service runs; the mock's chat calls it,
// and so will the service's source. Game-core's `social/e2e.ts` is no longer imported by the app: it stays the fixtures'
// generator and the reference that the tests check this module against.
//
// The module is a chunk of its own with its `.wasm` beside it, fetched the first time the chat is read or a guild written
// (`loadEncryption`): the Chat and Guild pages, and the home's chat badge (`routes/social-count.tsx`), whose overview needs the
// keys in the mock. So the home does load it, but never in its first load and never before its first paint (`afterFirstPaint`).
// The pages that play never load it. A badge with no key is #1221's part 4. Once loaded, `encryption()` answers it at once:
// the mock's reads and writes stay synchronous inside, as its rules are.

import type { Protocol } from "@paved/protocol";

export type Encryption = Protocol;
export type { Envelope, EpochMember, EpochRecord, MessagingKeyPair, PublicMessagingKey } from "@paved/protocol";

let loaded: Encryption | null = null;
let loading: Promise<Encryption> | null = null;

/** Past this, the load goes on without a paint (a tab opened in the background paints nothing until it is shown). */
export const FIRST_PAINT_WAIT_MS = 5_000;

/**
 * Resolves once the page has painted its first content (`first-contentful-paint`), or after `FIRST_PAINT_WAIT_MS`; at once
 * where the browser does not report paints (the tests, an old browser): the encryption's fetch never competes with the
 * home's first paint.
 */
export function afterFirstPaint(): Promise<void> {
  if (typeof PerformanceObserver === "undefined" || !PerformanceObserver.supportedEntryTypes?.includes("paint")) return Promise.resolve();
  if (performance.getEntriesByName("first-contentful-paint").length > 0) return Promise.resolve();
  return new Promise((resolve) => {
    const done = () => {
      observer.disconnect();
      clearTimeout(timer);
      resolve();
    };
    const observer = new PerformanceObserver((list) => {
      if (list.getEntriesByName("first-contentful-paint").length > 0) done();
    });
    const timer = setTimeout(done, FIRST_PAINT_WAIT_MS);
    observer.observe({ type: "paint", buffered: true });
  });
}

/**
 * Loads the encryption once, after the first paint (a second call answers the same promise; a failed load is tried again at
 * the next call).
 */
export function loadEncryption(): Promise<Encryption> {
  loading ??= afterFirstPaint()
    .then(() => import("@paved/protocol"))
    .then((m) => m.loadProtocol())
    .then((p) => (loaded = p));
  loading.catch(() => (loading = null));
  return loading;
}

/** The encryption, once `loadEncryption` resolved. A call before is a bug of the caller: it throws. */
export function encryption(): Encryption {
  if (!loaded) throw new Error("encryption: not loaded yet (await loadEncryption() first)");
  return loaded;
}

/** Bytes as lowercase hexadecimal, as the envelopes and the stored keys hold them. */
export function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (const b of bytes) out += b.toString(16).padStart(2, "0");
  return out;
}

/** Hexadecimal as bytes; throws on an odd length or a character that is not hexadecimal. */
export function hexToBytes(hex: string): Uint8Array {
  if (hex.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(hex)) throw new Error("encryption: not hexadecimal");
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16);
  return out;
}
