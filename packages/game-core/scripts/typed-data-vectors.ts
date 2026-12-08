// The test vectors of the services' `protocol` crate (#1219): `services/fixtures/typed-data.json`, read by the crate's
// Rust tests, by `__tests__/typed-data-vectors.test.ts` here and by `@paved/chain`'s `local-key` test. Every SNIP-12
// message of Paved (revision 1, Poseidon), its hashes as starknet.js hashes them, a signature by a fixed key, and the
// counterfactual address of each key's OpenZeppelin account. Run `bun run generate:typed-data` in `packages/game-core`;
// the game-core test fails while the file is out of date. The keys are test keys, printed here on purpose: never fund them.

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { ec, hash, typedData, type TypedData } from "starknet";
import { keyBindingTypedData, KEY_BINDING_TYPES } from "../src/social/e2e";

const HERE = dirname(fileURLToPath(import.meta.url));
export const TYPED_DATA_TARGET = resolve(HERE, "../../../services/fixtures/typed-data.json");

/** `@paved/chain`'s `LOCAL_ACCOUNT_CLASS_HASH`: the OpenZeppelin account a local key deploys (constructor `(public_key)`). */
const ACCOUNT_CLASS_HASH = "0x05b4b537eaa2399e3aa99c4e2e0208ebd6c71bc1467938cd52c798c601e43564";
const PRIVATE_KEYS = ["0x2dccce1da22003777062ee0870e9881b460a8b7eca276870f57c601f182136c", "0x5f4c8b4e2b1b93a2e7d0b1f5a9c3d4e6f708192a3b4c5d6e7f8091a2b3c4d5e"];
const CHAIN_IDS = ["SN_SEPOLIA", "0x50415645445f4c33"];

const domainType = KEY_BINDING_TYPES.StarknetDomain;

/** Each message type of Paved, under its domain. The Messaging Key's is game-core's own (`KEY_BINDING_TYPES`). */
const TYPES = {
  Login: { domain: "Paved Social", fields: [["origin", "string"], ["nonce", "felt"], ["expiry", "timestamp"]] },
  WorldMessage: {
    domain: "Paved Social",
    fields: [["conversation", "string"], ["sender", "ContractAddress"], ["text_hash", "felt"], ["reply_to", "felt"], ["at", "timestamp"], ["counter", "u128"]],
  },
  Message: {
    domain: "Paved Social",
    fields: [
      ["conversation", "string"], ["sender", "ContractAddress"], ["epoch", "u128"], ["sender_version", "u128"], ["reader_version", "u128"],
      ["at", "timestamp"], ["counter", "u128"], ["sealed", "u256"], ["commitment", "u256"],
    ],
  },
  Epoch: {
    domain: "Paved Social",
    fields: [
      ["guild", "u128"], ["number", "u128"], ["block", "u128"], ["members", "u256"], ["wraps", "u256"], ["key_commitment", "u256"],
      ["creator", "ContractAddress"], ["at", "timestamp"],
    ],
  },
  MessagingKey: { domain: "Paved Messaging Key", fields: KEY_BINDING_TYPES.MessagingKey.map((f) => [f.name, f.type]) },
  JoinRequest: { domain: "Paved Guild", fields: [["guild", "ContractAddress"], ["guild_id", "u128"], ["player", "ContractAddress"], ["nonce", "u128"], ["expiry", "timestamp"]] },
  Invitation: {
    domain: "Paved Guild",
    fields: [["guild", "ContractAddress"], ["guild_id", "u128"], ["inviter", "ContractAddress"], ["invitee", "ContractAddress"], ["nonce", "u128"], ["expiry", "timestamp"]],
  },
  Follow: { domain: "Paved Social", fields: [["follower", "ContractAddress"], ["followed", "ContractAddress"], ["at", "timestamp"]] },
  DataDeletion: { domain: "Paved Social", fields: [["account", "ContractAddress"], ["at", "timestamp"]] },
} as const;
type Primary = keyof typeof TYPES;

/**
 * The hash of a text as a player wrote it (the World message's `text_hash`): its UTF-8 bytes as a Cairo `ByteArray`
 * (31-byte words, the pending word and its length), hashed with Poseidon, as SNIP-12 revision 1 hashes a `string`.
 */
export function textHash(text: string): string {
  const bytes = new TextEncoder().encode(text);
  const words: bigint[] = [];
  const felt = (b: Uint8Array) => b.reduce((n, x) => (n << 8n) | BigInt(x), 0n);
  const full = Math.floor(bytes.length / 31);
  for (let i = 0; i < full; i++) words.push(felt(bytes.subarray(i * 31, i * 31 + 31)));
  const pending = bytes.subarray(full * 31);
  return hash.computePoseidonHashOnElements([BigInt(full), ...words, felt(pending), BigInt(pending.length)]);
}

const u256 = (n: bigint) => ({ low: `0x${(n & ((1n << 128n) - 1n)).toString(16)}`, high: `0x${(n >> 128n).toString(16)}` });
/** A 256-bit value of its own for each seed (a stand-in for a SHA-256 hash). */
const big = (seed: number) => (BigInt(hash.starknetKeccak(`paved/vector/${seed}`)) << 6n) + BigInt(seed);

export const keys = PRIVATE_KEYS.map((privateKey) => {
  const publicKey = ec.starkCurve.getStarkKey(privateKey);
  return { privateKey, publicKey, address: hash.calculateContractAddressFromHash(publicKey, ACCOUNT_CLASS_HASH, [publicKey], 0) };
});
const [A, B] = [keys[0]!.address, keys[1]!.address];
const GUILD = "0x7e1d5a3b2c4f60918273645566778899aabbccddeeff00112233445566778";
const TEXTS = ["", "gg", "a World message that is longer than thirty-one bytes", "café, dé 🎲 — ok", "x".repeat(62)];

/** Several values of each type: zeros, small values, the largest of each width, strings of every length class. */
const MESSAGES: [Primary, number, Record<string, unknown>][] = [
  ["Login", 0, { origin: "https://social.paved.gg", nonce: "0x5ee1f00d", expiry: "1796112300" }],
  ["Login", 1, { origin: "http://localhost:8787", nonce: "0x7ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", expiry: "0" }],
  ["Login", 0, { origin: "", nonce: "0x0", expiry: "18446744073709551615" }],
  ["WorldMessage", 0, { conversation: "world", sender: A, text_hash: textHash(TEXTS[1]!), reply_to: "0x0", at: "1796112000", counter: "1" }],
  ["WorldMessage", 1, { conversation: "world", sender: B, text_hash: textHash(TEXTS[3]!), reply_to: "0x3a9f", at: "1796112061", counter: "340282366920938463463374607431768211455" }],
  ["WorldMessage", 0, { conversation: "guild:4294967295:announcements", sender: A, text_hash: textHash(TEXTS[2]!), reply_to: "0x0", at: "0", counter: "0" }],
  ["Message", 0, {
    conversation: `dm:${A}:${B}`, sender: A, epoch: "0", sender_version: "1", reader_version: "3", at: "1796112000", counter: "12",
    sealed: u256(big(1)), commitment: u256(big(2)),
  }],
  ["Message", 1, {
    conversation: "guild:7", sender: B, epoch: "41", sender_version: "2", reader_version: "0", at: "1796112999", counter: "340282366920938463463374607431768211455",
    sealed: u256((1n << 256n) - 1n), commitment: u256(0n),
  }],
  ["Epoch", 1, {
    guild: "7", number: "41", block: "1234567", members: u256(big(3)), wraps: u256(big(4)), key_commitment: u256(big(5)), creator: B, at: "1796112000",
  }],
  ["Epoch", 0, { guild: "4294967295", number: "1", block: "0", members: u256(0n), wraps: u256(1n), key_commitment: u256(1n << 128n), creator: A, at: "1" }],
  ["JoinRequest", 0, { guild: GUILD, guild_id: "7", player: A, nonce: "0", expiry: "1796716800" }],
  ["JoinRequest", 1, { guild: GUILD, guild_id: "4294967295", player: B, nonce: "4294967295", expiry: "18446744073709551615" }],
  ["Invitation", 0, { guild: GUILD, guild_id: "7", inviter: A, invitee: B, nonce: "3", expiry: "1796716800" }],
  ["Invitation", 1, { guild: GUILD, guild_id: "1", inviter: B, invitee: A, nonce: "0", expiry: "0" }],
  ["Follow", 0, { follower: A, followed: B, at: "1796112000" }],
  ["Follow", 1, { follower: B, followed: A, at: "0" }],
  ["DataDeletion", 0, { account: A, at: "1796112000" }],
  ["DataDeletion", 1, { account: B, at: "18446744073709551615" }],
];

export function data(primaryType: Primary, chainId: string, message: Record<string, unknown>): TypedData {
  const t = TYPES[primaryType];
  return {
    types: { StarknetDomain: domainType, [primaryType]: t.fields.map(([name, type]) => ({ name, type })) },
    primaryType,
    domain: { name: t.domain, version: "1", chainId, revision: "1" },
    message,
  } as TypedData;
}

/** The Messaging Key's vectors come from game-core's own `keyBindingTypedData`: the client's present code. */
const BINDINGS = [
  { key: 0, binding: { account: A, key: { version: 1, publicKey: new Uint8Array(32).map((_, i) => i * 7 + 1) }, at: 1_796_112_000 } },
  { key: 1, binding: { account: B, key: { version: 65_535, publicKey: new Uint8Array(32).fill(0xff) }, at: 0 } },
];

/** Whether starknet.js verifies `{r, s}` of the full public key over `hash`; a value it refuses to read is `false`. */
export function starknetVerifies(hash: string, r: string, s: string, publicKey: string | Uint8Array): boolean {
  try {
    return ec.starkCurve.verify(new ec.starkCurve.Signature(BigInt(r), BigInt(s)), hash, publicKey);
  } catch {
    return false;
  }
}

/**
 * Signatures at the bounds, signed by private key 1 with nonce 1 (so r is the generator's x and s = hash + r mod the
 * order): an s past 2^251 but below the curve's order is valid, s at the order is not.
 */
function edgeSignatures() {
  const order = ec.starkCurve.CURVE.n;
  const publicKey = ec.starkCurve.getStarkKey("0x1");
  const full = ec.starkCurve.getPublicKey("0x1", false);
  const r = BigInt(publicKey);
  const hex = (n: bigint) => `0x${n.toString(16)}`;
  return [
    { about: "s = 2^251 + 1, below the order", s: (1n << 251n) + 1n },
    { about: "s = the curve's order", s: order },
  ].map(({ about, s }) => {
    const hash = hex((((s - r) % order) + order) % order);
    return { about, publicKey, hash, r: hex(r), s: hex(s), valid: starknetVerifies(hash, hex(r), hex(s), full) };
  });
}

export function vectors() {
  const all = [
    ...MESSAGES.map(([primaryType, key, message], i) => ({ key, typedData: data(primaryType, CHAIN_IDS[i % 2]!, message) })),
    ...BINDINGS.map(({ key, binding }, i) => ({ key, typedData: keyBindingTypedData(binding, CHAIN_IDS[i % 2]!) as unknown as TypedData })),
  ];
  const types = Object.fromEntries(
    (Object.keys(TYPES) as Primary[]).map((name) => {
      const d = all.find((v) => v.typedData.primaryType === name)!.typedData;
      return [name, { domain: TYPES[name].domain, encodedType: typedData.encodeType(d.types, name, "1" as never), typeHash: typedData.getTypeHash(d.types, name, "1" as never) }];
    }),
  );
  return {
    about:
      "SNIP-12 revision 1 vectors of Paved's signed messages (#1219). Generated by packages/game-core/scripts/typed-data-vectors.ts with starknet.js; " +
      "read by services/protocol's tests, game-core's typed-data-vectors test and @paved/chain's local-key test. A domain's version '1' is the felt 1 " +
      "(starknet.js reads a numeric short string as a number), not the Cairo literal '1' (0x31). The keys are test keys: never fund them.",
    accountClassHash: ACCOUNT_CLASS_HASH,
    keys,
    texts: TEXTS.map((text) => ({ text, hash: textHash(text) })),
    types,
    edgeSignatures: edgeSignatures(),
    vectors: all.map(({ key, typedData: d }) => {
      const signer = keys[key]!;
      const messageHash = typedData.getMessageHash(d, signer.address);
      const signature = ec.starkCurve.sign(messageHash, signer.privateKey);
      return {
        key,
        typedData: d,
        domainHash: typedData.getStructHash(d.types, "StarknetDomain", d.domain as never, "1" as never),
        structHash: typedData.getStructHash(d.types, d.primaryType, d.message, "1" as never),
        messageHash,
        signature: { r: `0x${signature.r.toString(16)}`, s: `0x${signature.s.toString(16)}` },
      };
    }),
  };
}

if (import.meta.main) writeFileSync(TYPED_DATA_TARGET, `${JSON.stringify(vectors(), null, 2)}\n`);
