// The WASM build of the services' `protocol` crate against game-core's `e2e.ts` (#1221): the shared vectors
// (`services/fixtures/e2e.json`) open through it; with the same random bytes both seal the same envelopes and make the same
// epochs; what one seals or wraps the other opens; and both refuse the same changes.
import { readFileSync } from "node:fs";
import { privateConversation, guildConversation } from "@paved/game-core";
import * as ts from "@paved/game-core/e2e";
import type { Envelope, GuildHeader, MessagingKeyPair, PrivateHeader } from "@paved/game-core/e2e";
import { beforeAll, describe, expect, it } from "vitest";
import { bytesToHex, hexToBytes, loadProtocol, type Protocol } from "../src/index";

const fixture = JSON.parse(readFileSync(new URL("../../../services/fixtures/e2e.json", import.meta.url), "utf8"));

let p: Protocol;
beforeAll(async () => {
  p = await loadProtocol();
});

/** A fixed stream of random bytes for a seed, the same on each call. */
function stream(seed: number): ts.RandomBytes {
  let state = seed >>> 0 || 1;
  return (length) =>
    Uint8Array.from({ length }, () => {
      state ^= state << 13;
      state ^= state >>> 17;
      state ^= state << 5;
      return (state >>> 0) & 0xff;
    });
}

const pairOf = (name: string): { player: string; pair: MessagingKeyPair } => {
  const k = fixture.keys[name];
  return { player: k.player, pair: p.keyPairOf(hexToBytes(k.secretKey), k.version) };
};

describe("the shared vectors", () => {
  it("gives every key pair's public key, and the labelled pairs of game-core", () => {
    for (const [name, k] of Object.entries<{ secretKey: string; publicKey: string; version: number }>(fixture.keys)) {
      expect(bytesToHex(pairOf(name).pair.publicKey)).toBe(k.publicKey);
      expect(bytesToHex(p.labelledKeyPair(name[0]!, k.version).secretKey)).toBe(k.secretKey);
    }
  });

  it("derives every conversation's key and opens every envelope", () => {
    for (const c of fixture.conversations) {
      const mine = pairOf(c.mine).pair;
      const theirs = pairOf(c.theirs).pair;
      expect(p.privateVersions(c.conversation, c.me, mine.version, theirs.version)).toEqual(c.versions);
      expect(bytesToHex(p.conversationKey(c.conversation, c.me, mine, p.publicOf(theirs)))).toBe(c.key);
    }
    const key = hexToBytes(fixture.conversations[0].key);
    for (const e of fixture.envelopes) {
      expect(p.open(key, e)).toEqual({ text: e.text, frankingKey: e.frankingKey });
      expect(p.checkCommitment({ ...e.header, text: e.text, frankingKey: e.frankingKey }, e.commitment)).toBe(true);
      expect(p.checkCommitment({ ...e.header, text: `${e.text}!`, frankingKey: e.frankingKey }, e.commitment)).toBe(false);
    }
  });

  it("opens every epoch for each member it covers, and its message", () => {
    for (const e of fixture.epochs) {
      const record = { conversation: e.conversation, epoch: e.epoch, creator: "0x1", at: e.at, members: [], keyCommitment: e.keyCommitment, wraps: Object.fromEntries(e.wraps.map((w: ts.KeyWrap & { player: string }) => [w.player, w])) };
      for (const w of e.wraps) expect(bytesToHex(p.openEpoch(record, w.player, [pairOf(w.member).pair])!)).toBe(e.key);
      expect(bytesToHex(p.guildMessageKey(hexToBytes(e.key), e.conversation, e.epoch))).toBe(e.messageKey);
      expect(bytesToHex(p.epochKeyCommitment(hexToBytes(e.key), e.conversation, e.epoch))).toBe(e.keyCommitment);
      expect(p.open(hexToBytes(e.messageKey), e.envelope)).toEqual({ text: e.envelope.text, frankingKey: e.envelope.frankingKey });
    }
  });

  it("gives the safety codes", () => {
    for (const s of fixture.safety) expect(p.safetyCode(pairOf(s.a).pair.publicKey, pairOf(s.b).pair.publicKey)).toBe(s.code);
  });
});

describe("against e2e.ts", () => {
  const a = () => pairOf("a1");
  const b = () => pairOf("b1");
  const c = () => pairOf("c1");
  const dm = () => privateConversation(a().player, b().player);
  const guild = guildConversation(7);

  const headers = (): (PrivateHeader | GuildHeader)[] => [
    { conversation: dm(), sender: a().player, versions: p.privateVersions(dm(), a().player, 1, 1), at: 1_796_112_000, counter: 1 },
    { conversation: dm(), sender: b().player, versions: [1, 1], at: 1_796_112_060, counter: 4, replyTo: "m12" },
    { conversation: guild, sender: c().player, epoch: 3, at: 1_796_112_120, counter: 2 },
  ];
  const texts = ["", "gg 🎲 — à demain", "x".repeat(990)];

  it("seals the same envelopes from the same random bytes, each opened by the other", () => {
    const key = p.conversationKey(dm(), a().player, a().pair, p.publicOf(b().pair));
    expect(key).toEqual(ts.conversationKey(dm(), a().player, a().pair, ts.publicOf(b().pair)));
    headers().forEach((h, i) => {
      const k = "epoch" in h ? p.guildMessageKey(key, guild, h.epoch) : key;
      expect(k).toEqual("epoch" in h ? ts.guildMessageKey(key, guild, h.epoch) : key);
      const mine = p.seal(k, h, texts[i]!, stream(i + 1));
      expect(mine).toEqual(ts.seal(k, h, texts[i]!, stream(i + 1)));
      expect(ts.open(k, p.seal(k, h, texts[i]!))?.text).toBe(texts[i]);
      expect(p.open(k, ts.seal(k, h, texts[i]!))?.text).toBe(texts[i]);
    });
  });

  it("makes the same epochs from the same random bytes, each opened by the other", () => {
    const members = [a(), b(), c()].map((m) => ({ player: m.player, key: p.publicOf(m.pair) }));
    const params = { conversation: guild, epoch: 3, creator: a().player, at: 1_796_112_000, members };
    const mine = p.makeEpoch(params, stream(9));
    expect(mine).toEqual(ts.makeEpoch(params, stream(9)));
    const fresh = p.makeEpoch(params);
    const theirs = ts.makeEpoch(params);
    for (const m of [a(), b(), c()]) {
      expect(ts.openEpoch(fresh.record, m.player, [m.pair])).toEqual(fresh.key);
      expect(p.openEpoch(theirs.record, m.player, [m.pair])).toEqual(theirs.key);
    }
  });

  it("refuses what e2e.ts refuses", () => {
    const key = p.conversationKey(dm(), a().player, a().pair, p.publicOf(b().pair));
    const sealed = p.seal(key, headers()[0]!, "hello");
    // One bit flipped: always a change, whatever the byte was.
    const flip = (hex: string, at: number) => {
      const bytes = hexToBytes(hex);
      bytes[at]! ^= 1;
      return bytesToHex(bytes);
    };
    const changed: Envelope[] = [
      { ...sealed, header: { ...sealed.header, counter: 2 } },
      { ...sealed, header: { ...sealed.header, replyTo: "m1" } },
      { ...sealed, nonce: flip(sealed.nonce, 0) },
      { ...sealed, ciphertext: flip(sealed.ciphertext, 1039) },
      { ...sealed, commitment: flip(sealed.commitment, 0) },
      { ...sealed, nonce: sealed.nonce.slice(2) },
    ];
    for (const e of changed.slice(2, 5)) expect(e).not.toEqual(sealed);
    for (const e of changed) {
      expect(p.open(key, e)).toBeNull();
      expect(ts.open(key, e)).toBeNull();
    }
    expect(p.open(new Uint8Array(32), sealed)).toBeNull();
    // A leading U+FEFF is text: it opens as sealed, and its commitment holds.
    const withBom = p.seal(key, headers()[0]!, "\uFEFFhello");
    const bom = p.open(key, withBom)!;
    expect(bom.text).toBe("\uFEFFhello");
    expect(p.checkCommitment({ ...headers()[0]!, text: bom.text, frankingKey: bom.frankingKey }, withBom.commitment)).toBe(true);
    // Too few random bytes refuse, as e2e.ts does.
    expect(() => p.seal(key, headers()[0]!, "hello", () => new Uint8Array(0))).toThrow();
    expect(() => ts.seal(key, headers()[0]!, "hello", () => new Uint8Array(0))).toThrow();
    expect(() => p.seal(key, headers()[0]!, "x".repeat(991))).toThrow();
    expect(() => p.conversationKey(dm(), c().player, c().pair, p.publicOf(b().pair))).toThrow();
    const { record } = p.makeEpoch({ conversation: guild, epoch: 1, creator: a().player, at: 0, members: [{ player: a().player, key: p.publicOf(a().pair) }] });
    expect(p.openEpoch(record, b().player, [b().pair])).toBeNull();
    expect(p.openEpoch(record, a().player, [pairOf("a2").pair])).toBeNull();
    expect(p.openEpoch({ ...record, keyCommitment: "00".repeat(32) }, a().player, [a().pair])).toBeNull();
    expect(() => p.makeEpoch({ conversation: "guild:07", epoch: 1, creator: a().player, at: 0, members: [] })).toThrow();
  });

  it("loads once", async () => {
    expect(await loadProtocol()).toBe(p);
  });
});
