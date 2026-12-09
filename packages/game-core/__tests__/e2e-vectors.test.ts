// The encryption vectors shared with the services' `protocol` crate (#1220, part 1): `services/fixtures/e2e.json`. The Rust
// tests seal every vector to the same bytes and open it; here, the file is current with its generator, and game-core's own
// code derives each conversation's key from both sides, opens each envelope, refuses a small-order key, and checks each
// report's signature (starknet.js) and franking proof; HPKE's base mode against RFC 9180's vector of the suite (part 2); and
// (part 3) each epoch's wraps made to the same bytes and opened by each member only, its commitment, digests and signature,
// and a guild message.

import { readFileSync } from "node:fs";
import { ec, typedData } from "starknet";
import { describe, expect, it } from "vitest";
import {
  bytesToHex,
  checkCommitment,
  conversationKey,
  epochDigests,
  epochKeyCommitment,
  guildMessageKey,
  hexToBytes,
  hpkeOpenBase,
  hpkeSealBase,
  keyPairOf,
  open,
  openEpoch,
  privateVersions,
  publicOf,
  seal,
  wrapKey,
  type EpochRecord,
  type Envelope,
  type GuildHeader,
  type PrivateHeader,
} from "../src/social/e2e";
import { E2E_TARGET, vectors } from "../scripts/e2e-vectors";
import { data, keys as signers, starknetVerifies } from "../scripts/typed-data-vectors";

const fixture = JSON.parse(readFileSync(E2E_TARGET, "utf8")) as ReturnType<typeof vectors>;
type Key = (typeof fixture.keys)[string];
const pair = (k: Key) => keyPairOf(hexToBytes(k.secretKey), k.version);

describe("the e2e vectors", () => {
  it("are current with their generator (run `bun run generate:e2e` in packages/game-core)", () => {
    expect(fixture).toEqual(JSON.parse(JSON.stringify(vectors())));
  });

  it("derive each conversation's key from both sides, and refuse a small-order key", () => {
    expect(fixture.conversations.length).toBe(4);
    for (const c of fixture.conversations) {
      const [mine, theirs] = [fixture.keys[c.mine]!, fixture.keys[c.theirs]!];
      expect(Buffer.from(conversationKey(c.conversation, mine.player, pair(mine), publicOf(pair(theirs)))).toString("hex")).toBe(c.key);
      expect(Buffer.from(conversationKey(c.conversation, theirs.player, pair(theirs), publicOf(pair(mine)))).toString("hex")).toBe(c.key);
      expect(privateVersions(c.conversation, mine.player, mine.version, theirs.version)).toEqual(c.versions);
    }
    const [a, c] = [fixture.keys.a1!, fixture.keys.c1!];
    for (const small of fixture.smallOrder) {
      expect(() => conversationKey(fixture.conversations[0]!.conversation, a.player, pair(a), { version: 1, publicKey: hexToBytes(small) })).toThrow();
    }
    expect(() => conversationKey(fixture.conversations[0]!.conversation, c.player, pair(c), publicOf(pair(a)))).toThrow();
  });

  it("open each envelope sealed by the crate's scheme, and nothing once a byte changes", () => {
    const key = hexToBytes(fixture.conversations[0]!.key);
    for (const e of fixture.envelopes) {
      const header = e.header as PrivateHeader;
      const envelope: Envelope = { header, nonce: e.nonce, ciphertext: e.ciphertext, commitment: e.commitment };
      expect(open(key, envelope)).toEqual({ text: e.text, frankingKey: e.frankingKey });
      expect(open(key, { ...envelope, header: { ...header, counter: header.counter + 1 } })).toBeNull();
      expect(open(key, { ...envelope, commitment: `${e.commitment.slice(0, -2)}00` })).toBeNull();
    }
  });

  it("prove each report: the sender's signature, and the revealed text against the signed commitment", () => {
    for (const r of fixture.reports) {
      const hash = typedData.getMessageHash(data("Message", r.chainId, r.message), r.message.sender);
      expect(hash).toBe(r.messageHash);
      const signer = signers.find((k) => k.publicKey === r.publicKey)!;
      expect(starknetVerifies(hash, r.signature.r, r.signature.s, ec.starkCurve.getPublicKey(signer.privateKey, false))).toBe(true);
      const { low, high } = r.message.commitment;
      const commitment = BigInt(high).toString(16).padStart(32, "0") + BigInt(low).toString(16).padStart(32, "0");
      const revealed = { ...r.revealed, conversation: r.message.conversation, sender: r.message.sender, at: Number(r.message.at) };
      expect(checkCommitment(revealed, commitment)).toBe(true);
      expect(checkCommitment({ ...revealed, text: `${revealed.text} ` }, commitment)).toBe(false);
    }
  });

  it("seal HPKE's base mode as RFC 9180 does for the suite (A.2.1), and open it", () => {
    const v = fixture.hpke;
    const [pk, info, aad, pt] = [v.pkRm, v.info, v.aad, v.pt].map(hexToBytes) as [Uint8Array, Uint8Array, Uint8Array, Uint8Array];
    const sealed = hpkeSealBase(pk, info, aad, pt, () => hexToBytes(v.ikmE));
    expect(bytesToHex(sealed.enc)).toBe(v.enc);
    expect(bytesToHex(sealed.ciphertext)).toBe(v.ct);
    expect(bytesToHex(hpkeOpenBase(sealed.enc, hexToBytes(v.skRm), info, aad, sealed.ciphertext))).toBe(v.pt);
    expect(() => hpkeOpenBase(sealed.enc, hexToBytes(v.skRm), info, new Uint8Array(0), sealed.ciphertext)).toThrow();
    expect(() => hpkeOpenBase(sealed.enc, hexToBytes(v.skRm), new Uint8Array(0), aad, sealed.ciphertext)).toThrow();
    expect(() => hpkeSealBase(new Uint8Array(32), info, aad, pt, () => new Uint8Array(32).fill(1))).toThrow();
  });

  it("wrap each epoch to the crate's bytes, open it for each member only, and commit to its key", () => {
    expect(fixture.epochs.length).toBe(2);
    for (const e of fixture.epochs) {
      const key = hexToBytes(e.key);
      expect(bytesToHex(epochKeyCommitment(key, e.conversation, e.epoch))).toBe(e.keyCommitment);
      expect(bytesToHex(guildMessageKey(key, e.conversation, e.epoch))).toBe(e.messageKey);
      const record: EpochRecord = { conversation: e.conversation, epoch: e.epoch, creator: e.signed.message.creator, at: e.at, members: e.wraps.map((w) => w.player).sort(), wraps: {}, keyCommitment: e.keyCommitment };
      for (const w of e.wraps) {
        const k = fixture.keys[w.member]!;
        const made = wrapKey(key, e.conversation, e.epoch, w.player, publicOf(pair(k)), () => hexToBytes(w.ikm));
        expect(made).toEqual({ version: w.version, publicKey: w.publicKey, enc: w.enc, ciphertext: w.ciphertext });
        record.wraps[w.player] = made;
      }
      expect(epochDigests(record)).toEqual(e.digests);
      for (const [name, k] of Object.entries(fixture.keys)) {
        const covered = e.wraps.some((w) => w.member === name);
        const opened = openEpoch(record, k.player, [pair(k)]);
        expect(opened && bytesToHex(opened)).toBe(covered ? e.key : null);
      }
      const first = e.wraps[0]!;
      expect(openEpoch({ ...record, keyCommitment: "00".repeat(32) }, first.player, [pair(fixture.keys[first.member]!)])).toBeNull();

      const s = e.signed;
      const hash = typedData.getMessageHash(data("Epoch", s.chainId, s.message), s.message.creator);
      expect(hash).toBe(s.messageHash);
      const signer = signers.find((k) => k.publicKey === s.publicKey)!;
      expect(starknetVerifies(hash, s.signature.r, s.signature.s, ec.starkCurve.getPublicKey(signer.privateKey, false))).toBe(true);
    }
  });

  it("open each guild message sealed by the crate's scheme, and seal it to the same bytes", () => {
    for (const e of fixture.epochs) {
      const v = e.envelope;
      const key = hexToBytes(e.messageKey);
      const header = v.header as GuildHeader;
      const envelope: Envelope = { header, nonce: v.nonce, ciphertext: v.ciphertext, commitment: v.commitment };
      expect(open(key, envelope)).toEqual({ text: v.text, frankingKey: v.frankingKey });
      const draws = [hexToBytes(v.frankingKey), hexToBytes(v.nonce)];
      expect(seal(key, header, v.text, () => draws.shift()!)).toEqual(envelope);
      expect(open(key, { ...envelope, header: { ...header, epoch: header.epoch + 1 } })).toBeNull();
    }
  });
});
