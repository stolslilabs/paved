// The end-to-end encryption of the chat (#997, #1221): the one place of the app that chooses its code. Today the services'
// `protocol` crate built to WebAssembly (`@paved/protocol`), the same code the social service runs; the mock's chat calls it,
// and so will the service's source. Game-core's `social/e2e.ts` is no longer imported by the app: it stays the fixtures'
// generator and the reference that the tests check this module against.
//
// The module is a chunk of its own with its `.wasm` beside it, fetched the first time the chat is read or a guild written
// (`loadEncryption`): the Chat and Guild pages only. The home's chat badge needs no key (`ChatSource.badge`, read by
// `routes/social-count.tsx`), so the home never loads it, nor do the pages that play (#1221). Once loaded, `encryption()`
// answers it at once: the mock's reads and writes stay synchronous inside, as its rules are.

import type { Protocol } from "@paved/protocol";

export type Encryption = Protocol;
export type { Envelope, EpochMember, EpochRecord, MessagingKeyPair, PublicMessagingKey } from "@paved/protocol";

let loaded: Encryption | null = null;
let loading: Promise<Encryption> | null = null;

/** Loads the encryption once (a second call answers the same promise; a failed load is tried again at the next call). */
export function loadEncryption(): Promise<Encryption> {
  loading ??= import("@paved/protocol")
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
