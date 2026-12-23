import XCTest
import CryptoKit
@testable import CWBMacHostKit

final class PairingTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cwbr-pairing-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testCreatesKeyAndIdentityOnceAndReloadsThem() throws {
        let a = try PairingStore(dir: dir)
        XCTAssertEqual(a.key.count, 32)
        XCTAssertEqual(a.pin.count, 32)
        let b = try PairingStore(dir: dir)
        XCTAssertEqual(a.key, b.key)
        XCTAssertEqual(a.pin, b.pin)
        // Private files only.
        for name in ["pairing.key", "identity.p12"] {
            let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600, name)
        }
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        // No leftover PEM folders.
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("mk-") }
        XCTAssertEqual(left, [])
    }

    func testResetMakesANewKey() throws {
        let a = try PairingStore(dir: dir)
        try PairingStore.resetKey(dir: dir)
        let b = try PairingStore(dir: dir)
        XCTAssertNotEqual(a.key, b.key)
    }

    func testHelloVerification() throws {
        let p = try PairingStore(dir: dir)
        let nonce = Data((0..<32).map { UInt8($0) })
        func hello(key: Data, caps: UInt32?) -> Data {
            var m = Data("mrw2".utf8); m.append(nonce); m.append(p.pin)
            var out = Data([2]) + Data(HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: key)))
            if let caps { out.append(Data.from(u32: caps)) }
            return out
        }
        XCTAssertEqual(PairingStore.verifyHello(hello(key: p.key, caps: 1), key: p.key, nonce: nonce, pin: p.pin), 1)
        XCTAssertEqual(PairingStore.verifyHello(hello(key: p.key, caps: 0), key: p.key, nonce: nonce, pin: p.pin), 0)
        XCTAssertEqual(PairingStore.verifyHello(hello(key: p.key, caps: nil), key: p.key, nonce: nonce, pin: p.pin), 0)
        XCTAssertNil(PairingStore.verifyHello(hello(key: Data(repeating: 7, count: 32), caps: 0), key: p.key, nonce: nonce, pin: p.pin))
        var wrongVersion = hello(key: p.key, caps: 0); wrongVersion[0] = 1
        XCTAssertNil(PairingStore.verifyHello(wrongVersion, key: p.key, nonce: nonce, pin: p.pin))
        XCTAssertNil(PairingStore.verifyHello(Data([2, 1, 2]), key: p.key, nonce: nonce, pin: p.pin))
        XCTAssertEqual(PairingStore.challenge(nonce: nonce), Data([2]) + nonce)
    }

    func testLinkCarriesKeyPinAndOS() throws {
        let p = try PairingStore(dir: dir)
        let link = p.link(host: "mac.example.ts.net", port: 7788)
        let c = try XCTUnwrap(URLComponents(string: link))
        XCTAssertEqual(c.scheme, "mrw2")
        XCTAssertEqual(c.host, "mac.example.ts.net")
        XCTAssertEqual(c.port, 7788)
        let q = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["os"], "mac")
        XCTAssertEqual(Self.base32Decode(q["k"] ?? ""), p.key)
        XCTAssertEqual(q["pin"], p.pin.map { String(format: "%02x", $0) }.joined())
    }

    func testBase32MatchesTheClientDecoder() {
        for n in [1, 5, 31, 32] {
            let d = Data((0..<n).map { UInt8(($0 * 37 + 11) & 0xFF) })
            XCTAssertEqual(Self.base32Decode(PairingStore.base32(d)), d, "length \(n)")
        }
    }

    func testQRFileIsPrivateAndRemovedOnlyFromTheDesktop() throws {
        let p = try PairingStore(dir: dir)
        let out = dir.appendingPathComponent("CWB-Remote-test.png")
        try p.writeQR(to: out, host: "mac.example", port: 7788)
        let attrs = try FileManager.default.attributesOfItem(atPath: out.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertGreaterThan((attrs[.size] as? NSNumber)?.intValue ?? 0, 500)
        // Not on the Desktop: the host leaves it alone.
        XCTAssertFalse(p.removeWrittenQR())
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.path))
    }

    /// The client's decoder (client/Sources/WindowsHost.swift Base32.decode).
    static func base32Decode(_ text: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = Data(); var buffer = 0, bits = 0
        for ch in text.uppercased() where ch != "=" {
            guard let v = alphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | v; bits += 5
            if bits >= 8 { out.append(UInt8(truncatingIfNeeded: buffer >> (bits - 8))); bits -= 8 }
            buffer &= (1 << bits) - 1
        }
        return out
    }
}
