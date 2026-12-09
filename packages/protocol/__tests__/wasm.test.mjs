// The committed WASM of the protocol crate (#1221 part 1) against the shared vectors (`services/fixtures/e2e.json`, written by
// game-core's `e2e.ts`): it loads under Node, derives the keys, opens every envelope and epoch, seals what opens again, and
// refuses a changed envelope and short randomness. `protocol.test.ts` holds the typed wrapper (`src/index.ts`) against `e2e.ts`.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import * as wasm from "../wasm/protocol.js";

wasm.initSync({ module: readFileSync(new URL("../wasm/protocol_bg.wasm", import.meta.url)) });
const f = JSON.parse(readFileSync(new URL("../../../services/fixtures/e2e.json", import.meta.url), "utf8"));
const bytes = (hex) => Uint8Array.from(hex.match(/../g) ?? [], (b) => parseInt(b, 16));
const hex = (b) => Buffer.from(b).toString("hex");
const args = (h) => [h.conversation, h.sender, [h.at, h.counter, ...("epoch" in h ? [h.epoch] : h.versions)], h.replyTo];
const open = (key, e) => wasm.open(key, ...args(e.header), bytes(e.nonce), bytes(e.ciphertext), bytes(e.commitment));

test("the keys and every conversation's key", () => {
  for (const k of Object.values(f.keys)) assert.equal(hex(wasm.publicKey(bytes(k.secretKey))), k.publicKey);
  for (const c of f.conversations) {
    const [mine, theirs] = [f.keys[c.mine], f.keys[c.theirs]];
    assert.equal(wasm.mineFirst(c.conversation, c.me), c.conversation.split(":")[1] === c.me);
    assert.equal(hex(wasm.conversationKey(c.conversation, c.me, bytes(mine.secretKey), mine.version, bytes(theirs.publicKey), theirs.version)), c.key);
  }
});

test("every envelope opens, and seals again to what opens", () => {
  const key = bytes(f.conversations[0].key);
  for (const e of f.envelopes) {
    const out = open(key, e);
    assert.deepEqual([hex(out.subarray(0, 32)), Buffer.from(out.subarray(32)).toString("utf8")], [e.frankingKey, e.text]);
    assert.equal(wasm.checkCommitment(e.text, bytes(e.frankingKey), e.header.conversation, e.header.sender, e.header.at, bytes(e.commitment)), true);
    const sealed = wasm.seal(key, ...args(e.header), e.text, new Uint8Array(56).fill(7));
    const again = { ...e, nonce: hex(sealed.subarray(0, 24)), commitment: hex(sealed.subarray(24, 56)), ciphertext: hex(sealed.subarray(56)) };
    assert.equal(Buffer.from(open(key, again).subarray(32)).toString("utf8"), e.text);
    const flipped = bytes(e.ciphertext);
    flipped[0] ^= 1;
    assert.throws(() => open(key, { ...e, ciphertext: hex(flipped) }), /Unreadable/);
  }
  assert.throws(() => wasm.seal(key, ...args(f.envelopes[0].header), "x", new Uint8Array(55)), /Size/);
});

test("every epoch opens for each member, with its commitment and message key", () => {
  for (const e of f.epochs) {
    for (const w of e.wraps) {
      const k = f.keys[w.member];
      const key = wasm.openEpochKey(bytes(w.enc), bytes(w.ciphertext), e.conversation, e.epoch, w.player, bytes(k.secretKey), w.version, bytes(e.keyCommitment));
      assert.equal(hex(key), e.key);
    }
    assert.equal(hex(wasm.epochKeyCommitment(bytes(e.key), e.conversation, e.epoch)), e.keyCommitment);
    assert.equal(hex(wasm.guildMessageKey(bytes(e.key), e.conversation, e.epoch)), e.messageKey);
    assert.equal(Buffer.from(open(bytes(e.messageKey), e.envelope).subarray(32)).toString("utf8"), e.envelope.text);
    const w = e.wraps[0];
    const wrapped = wasm.wrapKey(bytes(e.key), e.conversation, e.epoch, w.player, bytes(w.publicKey), w.version, bytes(w.ikm));
    assert.equal(hex(wrapped), w.enc + w.ciphertext);
  }
});
