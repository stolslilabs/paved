// The encryption vectors shared with the services' `protocol` crate (#1220): `services/fixtures/e2e.json`, read by the
// crate's `tests/e2e.rs` and `tests/epoch.rs` and by `__tests__/e2e-vectors.test.ts` here. Each private conversation's key
// from both sides, each sealed message from its fixed randomness (the franking key, then the nonce) with its associated data,
// ciphertext, commitment and `sealed` hash, and a report's proof: the signed `Message` of an envelope with its revealed text.
// Part 2: RFC 9180's vector of the HPKE suite (A.2.1, copied from the RFC), and a guild's epochs from their fixed randomness
// (the key, then each wrap's ephemeral `ikm`), each with its wraps, commitment, signed `Epoch` and a message sealed in it. Run
// `bun run generate:e2e` in `packages/game-core`; the game-core test fails while the file is out of date. The keys are
// labelled test keys (`labelledKeyPair`), printed on purpose: never a player's.

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { sha256 } from "@noble/hashes/sha256";
import { concatBytes } from "@noble/hashes/utils";
import { ec, typedData } from "starknet";
import { guildConversation, privateConversation } from "../src/social/chat";
import {
  bytesToHex,
  conversationKey,
  epochDigests,
  guildMessageKey,
  headerBytes,
  hexToBytes,
  labelledKeyPair,
  makeEpoch,
  privateVersions,
  publicOf,
  safetyCode,
  seal,
  wrapHeader,
  type GuildHeader,
  type MessagingKeyPair,
  type PrivateHeader,
} from "../src/social/e2e";
import { playerKey } from "../src/social/follow";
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

/** RFC 9180's vector of the suite (A.2.1, base mode, sequence number 0), as the RFC prints it. */
const HPKE_RFC = {
  info: "4f6465206f6e2061204772656369616e2055726e",
  ikmE: "909a9b35d3dc4713a5e72a4da274b55d3d3821a37e5d099e74a647db583a904b",
  skRm: "8057991eef8f1f1af18f4a9491d16a1ce333f695d4db8e38da75975c4478e0fb",
  pkRm: "4310ee97d88cc1f088a5576c77ab0cf5c3ac797f3d95139c6c84b5429c59662a",
  enc: "1afa08d3dec047a643885163f1180476fa7ddb54c6a8029ea33f95796bf2ac4a",
  aad: "436f756e742d30",
  pt: "4265617574792069732074727574682c20747275746820626561757479",
  ct: "1c5250d8034ec2b784ba2cfd69dbdb8af406cfe3ff938e131f0def8c8b60b4db21993c62ce81883d2dd1b51a28",
};

/** A guild's epochs: the first for A and B, the second after A's new key and C's joining. The creator signs (A's account). */
const GUILD_ID = 7;
const EPOCHS = [
  { epoch: 1, creator: "a1", at: 1796112000, members: ["a1", "b1"] },
  { epoch: 2, creator: "a2", at: 1796115600, members: ["a2", "b1", "c1"] },
];

/** 32-byte draws of fixed randomness for a seed, each recorded. */
function recorded(seed: string): { random: (length: number) => Uint8Array; drawn: string[] } {
  const drawn: string[] = [];
  return { drawn, random: (length) => {
    if (length !== 32) throw new Error("e2e-vectors: an epoch draws 32 bytes at a time");
    const out = sha256(`paved/e2e-vector/${seed}/${drawn.length}`);
    drawn.push(hex(out));
    return out;
  } };
}

function epochs() {
  const conversation = guildConversation(GUILD_ID);
  return EPOCHS.map(({ epoch, creator, at, members }) => {
    const { random, drawn } = recorded(`epoch-${epoch}`);
    const { record, key } = makeEpoch({ conversation, epoch, creator: KEYS[creator]!.player, at, members: members.map((m) => ({ player: KEYS[m]!.player, key: publicOf(KEYS[m]!.pair) })) }, random);
    const ikm = new Map(members.map((m, i) => [playerKey(KEYS[m]!.player), drawn[i + 1]!] as const));
    const byAddress = [...members].sort((a, b) => (BigInt(KEYS[a]!.player) < BigInt(KEYS[b]!.player) ? -1 : 1));
    const wraps = byAddress.map((name) => {
      const player = playerKey(KEYS[name]!.player);
      const w = record.wraps[player]!;
      return { member: name, player, version: w.version, publicKey: w.publicKey, ikm: ikm.get(player)!, associatedData: new TextDecoder().decode(wrapHeader(conversation, epoch, player, w.version)), enc: w.enc, ciphertext: w.ciphertext };
    });
    const digests = epochDigests(record);
    const signer = signers.find((k) => k.address === KEYS[creator]!.player)!;
    const message = { guild: String(GUILD_ID), number: String(epoch), block: "1234567", members: u256(digests.members), wraps: u256(digests.wraps), key_commitment: u256(record.keyCommitment), creator: signer.address, at: String(at) };
    const messageHash = typedData.getMessageHash(data("Epoch", "SN_SEPOLIA", message), signer.address);
    const signature = ec.starkCurve.sign(messageHash, signer.privateKey);
    const messageKey = guildMessageKey(key, conversation, epoch);
    const header: GuildHeader = { conversation, sender: KEYS[members[1]!]!.player, epoch, at: at + 30, counter: epoch };
    const text = `epoch ${epoch}: gg 🎲`;
    const frankingKey = hex(stream(`epoch-${epoch}`)(32));
    const sealed = seal(messageKey, header, text, stream(`epoch-${epoch}`));
    return {
      guild: GUILD_ID,
      conversation,
      epoch,
      creator,
      at,
      key: hex(key),
      keyCommitment: record.keyCommitment,
      messageKey: hex(messageKey),
      wraps,
      digests,
      signed: { publicKey: signer.publicKey, chainId: "SN_SEPOLIA", message, messageHash, signature: { r: `0x${signature.r.toString(16)}`, s: `0x${signature.s.toString(16)}` } },
      envelope: { header, text, frankingKey, associatedData: new TextDecoder().decode(headerBytes(header)), nonce: sealed.nonce, ciphertext: sealed.ciphertext, commitment: sealed.commitment },
    };
  });
}

export function vectors() {
  const all = envelopes();
  return {
    about:
      "End-to-end encryption vectors of Paved's private conversations, franking, guild epochs and safety codes (#1220, #1221, messaging-encryption.md 2.3, 5, 6 and 8). " +
      "Generated by packages/game-core/scripts/e2e-vectors.ts with game-core's social/e2e.ts; read by services/protocol's tests and " +
      "game-core's e2e-vectors test. Bytes are hexadecimal. The keys are labelled test keys: never a player's.",
    keys: Object.fromEntries(
      Object.entries(KEYS).map(([name, { player, pair: p }]) => [name, { player, version: p.version, secretKey: hex(p.secretKey), publicKey: hex(p.publicKey) }]),
    ),
    smallOrder: SMALL_ORDER,
    conversations: conversations(),
    envelopes: all,
    reports: [report(all[1]!), report(all[3]!)],
    hpke: HPKE_RFC,
    epochs: epochs(),
    // The safety codes (#1221): each pair of keys, both ways, the same code.
    safety: [["a1", "b1"], ["b1", "a1"], ["a1", "a2"], ["c1", "b1"]].map(([a, b]) => ({ a, b, code: safetyCode(KEYS[a!]!.pair.publicKey, KEYS[b!]!.pair.publicKey) })),
  };
}

if (import.meta.main) writeFileSync(E2E_TARGET, `${JSON.stringify(vectors(), null, 2)}\n`);
