// The encryption vectors shared with the services' `protocol` crate (#1220, part 1): `services/fixtures/e2e.json`, read by
// the crate's `tests/e2e.rs` and by `__tests__/e2e-vectors.test.ts` here. Each private conversation's key from both sides,
// each sealed message from its fixed randomness (the franking key, then the nonce) with its associated data, ciphertext,
// commitment and `sealed` hash, and a report's proof: the signed `Message` of an envelope with its revealed text. Run
// `bun run generate:e2e` in `packages/game-core`; the game-core test fails while the file is out of date. The keys are
// labelled test keys (`labelledKeyPair`), printed on purpose: never a player's.

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { sha256 } from "@noble/hashes/sha256";
import { concatBytes } from "@noble/hashes/utils";
import { ec, typedData } from "starknet";
import { privateConversation } from "../src/social/chat";
import { bytesToHex, conversationKey, headerBytes, hexToBytes, labelledKeyPair, privateVersions, seal, type MessagingKeyPair, type PrivateHeader } from "../src/social/e2e";
import { data, keys as signers } from "./typed-data-vectors";

const HERE = dirname(fileURLToPath(import.meta.url));
export const E2E_TARGET = resolve(HERE, "../../../services/fixtures/e2e.json");

const [A, B] = [signers[0]!.address, signers[1]!.address];
/** A third player, who opens nothing of A and B's. */
const C = "0x3c";
const pair = (label: string, version: number) => labelledKeyPair(label, version);
const KEYS: Record<string, { player: string; pair: MessagingKeyPair }> = {
  a1: { player: A, pair: pair("a", 1) },
  a2: { player: A, pair: pair("a", 2) },
  b1: { player: B, pair: pair("b", 1) },
  c1: { player: C, pair: pair("c", 1) },
};

/** Public keys of small order (RFC 7748 6.1's all-zero secret): zero, one, and a point of order 8. */
const SMALL_ORDER = [
  "0000000000000000000000000000000000000000000000000000000000000000",
  "0100000000000000000000000000000000000000000000000000000000000000",
  "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
];

/** The conversations: `me` with key `mine` derives the key with the other's public key `theirs`. */
const CONVERSATIONS: [string, string][] = [
  ["a1", "b1"],
  ["b1", "a1"],
  ["a2", "b1"],
  ["c1", "a1"],
];

/** The texts sealed: empty, short, accented and emoji, JSON escapes, and the longest a chat message is (200 code points of 4 bytes). */
const TEXTS = ["", "gg", "café, dé 🎲 — ok", 'a "quote", a \\ and a\nnew line\t\u0001', "🎲".repeat(200)];

/** 32 + 24 bytes of fixed randomness per seed: the franking key, then the nonce, as `seal` draws them. */
function stream(seed: string): (length: number) => Uint8Array {
  const bytes = new Uint8Array([...sha256(`paved/e2e-vector/${seed}/0`), ...sha256(`paved/e2e-vector/${seed}/1`)]);
  let at = 0;
  return (length) => bytes.slice(at, (at += length));
}

const hex = (b: Uint8Array) => bytesToHex(b);
const u256 = (h: string) => ({ low: `0x${BigInt(`0x${h.slice(32)}`).toString(16)}`, high: `0x${BigInt(`0x${h.slice(0, 32)}`).toString(16)}` });

function conversations() {
  return CONVERSATIONS.map(([mine, theirs]) => {
    const me = KEYS[mine]!;
    const other = KEYS[theirs]!;
    const id = privateConversation(me.player, other.player);
    return { conversation: id, me: me.player, mine, theirs, versions: privateVersions(id, me.player, me.pair.version, other.pair.version), key: hex(conversationKey(id, me.player, me.pair, other.pair)) };
  });
}

function envelopes() {
  const [a, b] = [KEYS.a1!, KEYS.b1!];
  const conversation = privateConversation(a.player, b.player);
  const key = conversationKey(conversation, a.player, a.pair, b.pair);
  return TEXTS.map((text, i) => {
    const sender = i % 2 === 0 ? a : b;
    const header: PrivateHeader = {
      conversation,
      sender: sender.player,
      versions: privateVersions(conversation, sender.player, 1, 1),
      at: 1796112000 + i * 61,
      counter: i + 1,
      ...(i === 3 ? { replyTo: 'msg-"7"\\' } : {}),
    };
    const random = stream(String(i));
    const frankingKey = hex(random(32));
    const nonce = hex(random(24));
    const sealed = seal(key, header, text, stream(String(i)));
    return {
      header: { ...header, versions: [...header.versions] },
      text,
      frankingKey,
      associatedData: new TextDecoder().decode(headerBytes(header)),
      nonce: sealed.nonce,
      ciphertext: sealed.ciphertext,
      commitment: sealed.commitment,
      sealed: hex(sha256(concatBytes(hexToBytes(sealed.nonce), hexToBytes(sealed.ciphertext)))),
    };
  });
}

/** A report of envelope `index`: its signed `Message` (A's or B's test account, on Sepolia) and the revealed text and key. */
function report(env: ReturnType<typeof envelopes>[number]) {
  const signer = signers.find((s) => s.address === env.header.sender)!;
  const message = {
    conversation: env.header.conversation,
    sender: env.header.sender,
    epoch: "0",
    sender_version: "1",
    reader_version: "1",
    at: String(env.header.at),
    counter: String(env.header.counter),
    sealed: u256(env.sealed),
    commitment: u256(env.commitment),
  };
  const messageHash = typedData.getMessageHash(data("Message", "SN_SEPOLIA", message), signer.address);
  const signature = ec.starkCurve.sign(messageHash, signer.privateKey);
  return {
    publicKey: signer.publicKey,
    chainId: "SN_SEPOLIA",
    message,
    messageHash,
    signature: { r: `0x${signature.r.toString(16)}`, s: `0x${signature.s.toString(16)}` },
    revealed: { text: env.text, frankingKey: env.frankingKey },
  };
}

export function vectors() {
  const all = envelopes();
  return {
    about:
      "End-to-end encryption vectors of Paved's private conversations and franking (#1220 part 1, messaging-encryption.md 5 and 8). " +
      "Generated by packages/game-core/scripts/e2e-vectors.ts with game-core's social/e2e.ts; read by services/protocol's tests and " +
      "game-core's e2e-vectors test. Bytes are hexadecimal. The keys are labelled test keys: never a player's.",
    keys: Object.fromEntries(
      Object.entries(KEYS).map(([name, { player, pair: p }]) => [name, { player, version: p.version, secretKey: hex(p.secretKey), publicKey: hex(p.publicKey) }]),
    ),
    smallOrder: SMALL_ORDER,
    conversations: conversations(),
    envelopes: all,
    reports: [report(all[1]!), report(all[3]!)],
  };
}

if (import.meta.main) writeFileSync(E2E_TARGET, `${JSON.stringify(vectors(), null, 2)}\n`);
