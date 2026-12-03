// The SNIP-12 vectors shared with the services' `protocol` crate (#1219): `services/fixtures/typed-data.json`. The Rust
// tests hash every vector to the same values; here, the file is current with its generator, starknet.js hashes and
// verifies each vector, and game-core's own binding code (`keyBindingTypedData`, `bindingOf`) reads and writes the
// fixture's `MessagingKey`s: the web client's present code and the crate agree.

import { readFileSync } from "node:fs";
import { ec, typedData, type TypedData } from "starknet";
import { describe, expect, it } from "vitest";
import { bindingOf, keyBindingTypedData, type KeyBindingTypedData } from "../src/social/e2e";
import { TYPED_DATA_TARGET, starknetVerifies, textHash, vectors } from "../scripts/typed-data-vectors";

const fixture = JSON.parse(readFileSync(TYPED_DATA_TARGET, "utf8")) as ReturnType<typeof vectors>;

describe("the typed-data vectors", () => {
  it("are current with their generator (run `bun run generate:typed-data` in packages/game-core)", () => {
    expect(fixture).toEqual(JSON.parse(JSON.stringify(vectors())));
  });

  it("hash and verify with starknet.js, and fail on another chain or field", () => {
    expect(fixture.vectors.length).toBe(16);
    for (const v of fixture.vectors) {
      const key = fixture.keys[v.key]!;
      const data = v.typedData as TypedData;
      expect(typedData.getMessageHash(data, key.address)).toBe(v.messageHash);
      const full = ec.starkCurve.getPublicKey(key.privateKey, false);
      const signature = new ec.starkCurve.Signature(BigInt(v.signature.r), BigInt(v.signature.s));
      expect(ec.starkCurve.verify(signature, v.messageHash, full)).toBe(true);
      const other = typedData.getMessageHash({ ...data, domain: { ...data.domain, chainId: "SN_MAIN" } }, key.address);
      expect(ec.starkCurve.verify(signature, other, full)).toBe(false);
      const [field] = Object.keys(data.message);
      const changed = typedData.getMessageHash({ ...data, message: { ...data.message, [field!]: "0x2a" } }, key.address);
      expect(changed).not.toBe(v.messageHash);
    }
  });

  it("hold game-core's own key bindings, read back by `bindingOf`", () => {
    const bindings = fixture.vectors.filter((v) => v.typedData.primaryType === "MessagingKey");
    expect(bindings.length).toBe(2);
    for (const v of bindings) {
      const data = v.typedData as unknown as KeyBindingTypedData;
      const binding = bindingOf(data);
      expect(binding).not.toBeNull();
      expect(keyBindingTypedData(binding!, data.domain.chainId)).toEqual(data);
    }
  });

  it("hold an s past 2^251 below the order as valid, and s at the order as not", () => {
    expect(fixture.edgeSignatures.map((e) => e.valid)).toEqual([true, false]);
    const full = ec.starkCurve.getPublicKey("0x1", false);
    for (const e of fixture.edgeSignatures) expect(starknetVerifies(e.hash, e.r, e.s, full)).toBe(e.valid);
  });

  it("hash a text as its UTF-8 bytes", () => {
    for (const { text, hash } of fixture.texts) expect(textHash(text)).toBe(hash);
  });
});
