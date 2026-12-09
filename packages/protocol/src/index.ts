// The services' `protocol` crate in the web client (#1221): its WebAssembly (`services/crates/protocol-wasm`, built into
// `wasm/` by `scripts/build-wasm.sh` and committed) behind the shapes of game-core's `social/e2e.ts`, so that a caller of one can call the
// other: the same key pairs, envelopes (hexadecimal), epochs and refusals (`open` and `openEpoch` answer null, the others
// throw). The same random bytes, drawn in the same order, give the same envelope and epoch as `e2e.ts`.
//
// Loaded once by `loadProtocol()`: in a browser the module is fetched beside this chunk (`new URL(.., import.meta.url)`, a
// self-hosted asset); under Node (the tests) it is read from the file.

import { playerKey } from "@paved/game-core";
import type { Committed, Envelope, EnvelopeHeader, EpochMember, EpochRecord, KeyWrap, MessagingKeyPair, OpenedMessage, PublicMessagingKey, RandomBytes } from "@paved/game-core/e2e";
import init, * as wasm from "../wasm/protocol.js";

// The shapes, for a caller that types against this package alone (the app imports no `e2e.ts`).
export type { Committed, Envelope, EnvelopeHeader, EpochMember, EpochRecord, KeyWrap, MessagingKeyPair, OpenedMessage, PublicMessagingKey, RandomBytes };

const KEY = 32;
const NONCE = 24;

const defaultRandom: RandomBytes = (length) => crypto.getRandomValues(new Uint8Array(length));
// `ignoreBOM`: a leading U+FEFF is part of the text the commitment covers, never stripped.
const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (const b of bytes) out += b.toString(16).padStart(2, "0");
  return out;
}

export function hexToBytes(hex: string): Uint8Array {
  if (hex.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(hex)) throw new Error("protocol: not hexadecimal");
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16);
  return out;
}

const attempt = <T>(run: () => T): T | null => {
  try {
    return run();
  } catch {
    return null;
  }
};

function keyPairOf(secretKey: Uint8Array, version: number): MessagingKeyPair {
  if (secretKey.length !== KEY) throw new Error("e2e: a secret key is 32 bytes");
  if (!Number.isSafeInteger(version) || version < 1) throw new Error("e2e: a key's version is a whole number from 1");
  return { version, secretKey: Uint8Array.from(secretKey), publicKey: wasm.publicKey(secretKey) };
}

const publicOf = (pair: MessagingKeyPair): PublicMessagingKey => ({ version: pair.version, publicKey: Uint8Array.from(pair.publicKey) });

function privateVersions(conversation: string, me: string, mine: number, theirs: number): [number, number] {
  return wasm.mineFirst(conversation, me) ? [mine, theirs] : [theirs, mine];
}

/** A header's arguments: its time and counter, then a private one's two versions or a guild's epoch. */
const headerArgs = (h: EnvelopeHeader) =>
  [h.conversation, h.sender, Float64Array.from([h.at, h.counter, ...("epoch" in h ? [h.epoch] : h.versions)]), h.replyTo] as const;

function seal(key: Uint8Array, header: EnvelopeHeader, message: string, random: RandomBytes = defaultRandom): Envelope {
  const [franking, nonce] = [random(KEY), random(NONCE)];
  // Too few random bytes must refuse, never seal with zeros (a repeated nonce).
  if (franking.length !== KEY || nonce.length !== NONCE) throw new Error("e2e: the random source gave the wrong length");
  const drawn = new Uint8Array(KEY + NONCE);
  drawn.set(franking);
  drawn.set(nonce, KEY);
  const out = wasm.seal(key, ...headerArgs(header), message, drawn);
  return { header: { ...header }, nonce: bytesToHex(out.subarray(0, NONCE)), ciphertext: bytesToHex(out.subarray(NONCE + KEY)), commitment: bytesToHex(out.subarray(NONCE, NONCE + KEY)) };
}

function open(key: Uint8Array, envelope: Envelope): OpenedMessage | null {
  return attempt(() => {
    const out = wasm.open(key, ...headerArgs(envelope.header), hexToBytes(envelope.nonce), hexToBytes(envelope.ciphertext), hexToBytes(envelope.commitment));
    return { text: utf8.decode(out.subarray(KEY)), frankingKey: bytesToHex(out.subarray(0, KEY)) };
  });
}

function checkCommitment(revealed: Committed & { frankingKey: string }, expected: string): boolean {
  return attempt(() => wasm.checkCommitment(revealed.text, hexToBytes(revealed.frankingKey), revealed.conversation, revealed.sender, revealed.at, hexToBytes(expected))) ?? false;
}

function wrapKey(key: Uint8Array, conversation: string, epoch: number, member: string, recipient: PublicMessagingKey, random: RandomBytes = defaultRandom): KeyWrap {
  const out = wasm.wrapKey(key, conversation, epoch, member, recipient.publicKey, recipient.version, random(KEY));
  return { version: recipient.version, publicKey: bytesToHex(recipient.publicKey), enc: bytesToHex(out.subarray(0, KEY)), ciphertext: bytesToHex(out.subarray(KEY)) };
}

function makeEpoch(
  params: { conversation: string; epoch: number; creator: string; at: number; members: readonly EpochMember[] },
  random: RandomBytes = defaultRandom,
): { record: EpochRecord; key: Uint8Array } {
  if (!Number.isSafeInteger(params.epoch) || params.epoch < 1) throw new Error("e2e: an epoch's number is a whole number from 1");
  const key = random(KEY);
  const keyCommitment = bytesToHex(wasm.epochKeyCommitment(key, params.conversation, params.epoch));
  const wraps: Record<string, KeyWrap> = {};
  for (const m of params.members) wraps[playerKey(m.player)] = wrapKey(key, params.conversation, params.epoch, m.player, m.key, random);
  const record: EpochRecord = { conversation: params.conversation, epoch: params.epoch, creator: playerKey(params.creator), at: params.at, members: Object.keys(wraps).sort(), wraps, keyCommitment };
  return { record, key };
}

function openEpoch(record: EpochRecord, player: string, ring: readonly MessagingKeyPair[]): Uint8Array | null {
  const wrap = record.wraps[playerKey(player)];
  const mine = wrap && ring.find((k) => k.version === wrap.version);
  if (!wrap || !mine || bytesToHex(mine.publicKey) !== wrap.publicKey) return null;
  return attempt(() =>
    wasm.openEpochKey(hexToBytes(wrap.enc), hexToBytes(wrap.ciphertext), record.conversation, record.epoch, player, mine.secretKey, wrap.version, hexToBytes(record.keyCommitment)),
  );
}

const protocol = {
  keyPairOf,
  newKeyPair: (version = 1, random: RandomBytes = defaultRandom): MessagingKeyPair => keyPairOf(random(KEY), version),
  /** A pair derived from a label, the same on every device: for a fixture or the mock's players, never for a real player. */
  labelledKeyPair: (label: string, version = 1): MessagingKeyPair => keyPairOf(wasm.labelledSecret(label, version), version),
  publicOf,
  privateVersions,
  conversationKey: (conversation: string, me: string, mine: MessagingKeyPair, theirs: PublicMessagingKey): Uint8Array =>
    wasm.conversationKey(conversation, me, mine.secretKey, mine.version, theirs.publicKey, theirs.version),
  seal,
  open,
  checkCommitment,
  guildMessageKey: (epochKey: Uint8Array, conversation: string, epoch: number): Uint8Array => wasm.guildMessageKey(epochKey, conversation, epoch),
  epochKeyCommitment: (epochKey: Uint8Array, conversation: string, epoch: number): Uint8Array => wasm.epochKeyCommitment(epochKey, conversation, epoch),
  wrapKey,
  makeEpoch,
  openEpoch,
  safetyCode: (a: Uint8Array, b: Uint8Array): string => wasm.safetyCode(a, b),
};

/** The protocol's functions, once its module is loaded. */
export type Protocol = typeof protocol;

let loading: Promise<Protocol> | null = null;

/** Loads the module once (a second call answers the same promise) and answers the functions. */
export function loadProtocol(): Promise<Protocol> {
  loading ??= (async () => {
    const url = new URL("../wasm/protocol_bg.wasm", import.meta.url);
    if (url.protocol === "file:") {
      // Node: no fetch of a file URL. The name in a variable, so that a bundler leaves it alone.
      const fs = "node:fs/promises";
      const { readFile } = (await import(/* @vite-ignore */ fs)) as { readFile: (path: URL) => Promise<Uint8Array> };
      await init({ module_or_path: await readFile(url) });
    } else {
      await init({ module_or_path: url });
    }
    return protocol;
  })();
  loading.catch(() => (loading = null));
  return loading;
}
