// The protocol crate from Swift against the shared vectors (#1222): services/fixtures/typed-data.json (starknet.js's
// hashes and signatures) and services/fixtures/e2e.json (game-core's e2e.ts): the same checks as the crate's
// tests/vectors.rs and the WASM's wasm.test.mjs.
import Foundation
import PavedProtocol
import XCTest

private typealias Object = [String: Any]

/// services/fixtures, from this file's place in services/swift/Tests/PavedProtocolTests.
private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("fixtures")

private func fixture(_ name: String) throws -> Object {
    let data = try Data(contentsOf: fixtures.appendingPathComponent(name))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
}

private func object(_ value: Any?) -> Object { value as! Object }
private func list(_ value: Any?) -> [Any] { value as! [Any] }
private func text(_ value: Any?) -> String { value as! String }
private func number(_ value: Any?) -> UInt64 { (value as! NSNumber).uint64Value }

private func bytes(_ value: Any?) -> Data {
    let hex = Array(text(value).utf8)
    return Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(String(decoding: hex[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
}

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

private func header(_ value: Any?) -> Header {
    let h = object(value)
    let scope: Scope
    if let epoch = h["epoch"] {
        scope = .guild(epoch: number(epoch))
    } else {
        let versions = list(h["versions"])
        scope = .`private`(first: number(versions[0]), second: number(versions[1]))
    }
    return Header(
        conversation: text(h["conversation"]), sender: text(h["sender"]), scope: scope,
        at: number(h["at"]), counter: number(h["counter"]), replyTo: h["replyTo"] as? String)
}

private func sealed(_ value: Any?) -> SealedMessage {
    let e = object(value)
    return SealedMessage(nonce: bytes(e["nonce"]), commitment: bytes(e["commitment"]), ciphertext: bytes(e["ciphertext"]))
}

final class VectorsTests: XCTestCase {
    func testEveryTypedDataVectorHashesAndVerifies() throws {
        let f = try fixture("typed-data.json")
        let keys = list(f["keys"])
        let vectors = list(f["vectors"])
        XCTAssertEqual(vectors.count, 18)
        for (i, value) in vectors.enumerated() {
            let v = object(value)
            let key = object(keys[Int(number(v["key"]))])
            let data = object(v["typedData"])
            let json = try JSONSerialization.data(withJSONObject: data["message"]!)
            let message = String(decoding: json, as: UTF8.self)
            let chain = text(object(data["domain"])["chainId"])
            let hashes = try typedHashes(
                primaryType: text(data["primaryType"]), message: message, chainId: chain, signer: text(key["address"]))
            XCTAssertEqual(hashes.domainHash, text(v["domainHash"]), "vector \(i)")
            XCTAssertEqual(hashes.structHash, text(v["structHash"]), "vector \(i)")
            XCTAssertEqual(hashes.messageHash, text(v["messageHash"]), "vector \(i)")
            let signature = object(v["signature"])
            let (r, s) = (text(signature["r"]), text(signature["s"]))
            XCTAssertTrue(try verify(publicKey: text(key["publicKey"]), hash: hashes.messageHash, r: r, s: s), "vector \(i)")
            XCTAssertFalse(try verify(publicKey: text(key["publicKey"]), hash: text(v["domainHash"]), r: r, s: s), "vector \(i)")
        }
        for value in list(f["edgeSignatures"]) {
            let edge = object(value)
            let valid = try verify(
                publicKey: text(edge["publicKey"]), hash: text(edge["hash"]), r: text(edge["r"]), s: text(edge["s"]))
            XCTAssertEqual(valid, edge["valid"] as? Bool, text(edge["about"]))
        }
        XCTAssertThrowsError(try typedHashes(primaryType: "Nope", message: "{}", chainId: "SN_SEPOLIA", signer: "0x1")) {
            XCTAssertEqual($0 as? ProtocolError, .MessageType)
        }
    }

    func testEveryKeyAndConversationKey() throws {
        let f = try fixture("e2e.json")
        let keys = object(f["keys"])
        for value in keys.values {
            let k = object(value)
            XCTAssertEqual(hex(try publicKey(secret: bytes(k["secretKey"]))), text(k["publicKey"]))
        }
        for value in list(f["conversations"]) {
            let c = object(value)
            let (mine, theirs) = (object(keys[text(c["mine"])]), object(keys[text(c["theirs"])]))
            let conversation = text(c["conversation"])
            let first = conversation.split(separator: ":")[1] == Substring(text(c["me"]))
            XCTAssertEqual(try mineFirst(conversation: conversation, me: text(c["me"])), first)
            let key = try conversationKey(
                conversation: conversation, me: text(c["me"]), secret: bytes(mine["secretKey"]),
                version: number(mine["version"]), theirs: bytes(theirs["publicKey"]), theirVersion: number(theirs["version"]))
            XCTAssertEqual(hex(key), text(c["key"]))
        }
        for value in list(f["safety"]) {
            let s = object(value)
            let (a, b) = (object(keys[text(s["a"])]), object(keys[text(s["b"])]))
            XCTAssertEqual(try safetyCode(a: bytes(a["publicKey"]), b: bytes(b["publicKey"])), text(s["code"]))
        }
    }

    func testEveryEnvelopeOpensAndSealsAgain() throws {
        let f = try fixture("e2e.json")
        let key = bytes(object(list(f["conversations"])[0])["key"])
        for value in list(f["envelopes"]) {
            let e = object(value)
            let h = object(e["header"])
            let opened = try PavedProtocol.open(key: key, header: header(h), sealed: sealed(e))
            XCTAssertEqual(hex(opened.frankingKey), text(e["frankingKey"]))
            XCTAssertEqual(opened.text, text(e["text"]))
            XCTAssertTrue(try checkCommitment(
                text: text(e["text"]), frankingKey: bytes(e["frankingKey"]), conversation: text(h["conversation"]),
                sender: text(h["sender"]), at: number(h["at"]), expected: bytes(e["commitment"])))
            let again = try seal(key: key, header: header(h), text: text(e["text"]), random: Data(repeating: 7, count: 56))
            XCTAssertEqual(try PavedProtocol.open(key: key, header: header(h), sealed: again).text, text(e["text"]))
            var flipped = sealed(e)
            flipped.ciphertext[0] ^= 1
            XCTAssertThrowsError(try PavedProtocol.open(key: key, header: header(h), sealed: flipped)) {
                XCTAssertEqual($0 as? ProtocolError, .Unreadable)
            }
        }
        let first = header(object(list(f["envelopes"])[0])["header"])
        XCTAssertThrowsError(try seal(key: key, header: first, text: "x", random: Data(repeating: 7, count: 55))) {
            XCTAssertEqual($0 as? ProtocolError, .Size)
        }
    }

    func testEveryEpochOpensForEachMember() throws {
        let f = try fixture("e2e.json")
        let keys = object(f["keys"])
        for value in list(f["epochs"]) {
            let e = object(value)
            let (conversation, epoch) = (text(e["conversation"]), number(e["epoch"]))
            for wrapValue in list(e["wraps"]) {
                let w = object(wrapValue)
                let member = object(keys[text(w["member"])])
                let key = try openEpochKey(
                    wrapped: WrappedKey(enc: bytes(w["enc"]), ciphertext: bytes(w["ciphertext"])),
                    conversation: conversation, epoch: epoch, member: text(w["player"]), secret: bytes(member["secretKey"]),
                    version: number(w["version"]), commitment: bytes(e["keyCommitment"]))
                XCTAssertEqual(hex(key), text(e["key"]))
            }
            let epochKey = bytes(e["key"])
            XCTAssertEqual(
                hex(try epochKeyCommitment(epochKey: epochKey, conversation: conversation, epoch: epoch)),
                text(e["keyCommitment"]))
            let messageKey = try guildMessageKey(epochKey: epochKey, conversation: conversation, epoch: epoch)
            XCTAssertEqual(hex(messageKey), text(e["messageKey"]))
            let envelope = object(e["envelope"])
            let opened = try PavedProtocol.open(key: messageKey, header: header(envelope["header"]), sealed: sealed(envelope))
            XCTAssertEqual(opened.text, text(envelope["text"]))
            let w = object(list(e["wraps"])[0])
            let wrapped = try wrapKey(
                epochKey: epochKey, conversation: conversation, epoch: epoch, member: text(w["player"]),
                recipient: bytes(w["publicKey"]), version: number(w["version"]), random: bytes(w["ikm"]))
            XCTAssertEqual(hex(wrapped.enc) + hex(wrapped.ciphertext), text(w["enc"]) + text(w["ciphertext"]))
        }
    }
}
