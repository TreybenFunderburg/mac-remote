import XCTest
import Network
import CryptoKit
@testable import CWBMacHostKit

/// End to end over loopback: pinned TLS 1.3, the key challenge, and a
/// control channel getting helloOK, the catalog and a status snapshot.
final class ServerTests: XCTestCase {
    var tmp: URL!
    var server: HostServer!
    var pairing: PairingStore!
    var port: UInt16 = 0

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cwbr-server-\(UUID().uuidString)")
        let paths = HostPaths(support: tmp.appendingPathComponent("support"), logs: tmp.appendingPathComponent("logs"))
        pairing = try PairingStore(dir: paths.support)
        var cfg = HostConfig()
        port = UInt16.random(in: 40000...49000)
        cfg.port = port
        HostLog.enabled = false
        server = HostServer(config: cfg, pairing: pairing, paths: paths, dryActions: true)
        let ready = expectation(description: "listening")
        server.onState = { if case .listening = $0 { ready.fulfill() } }
        server.start()
        wait(for: [ready], timeout: 10)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    final class Client {
        let conn: NWConnection
        var buffer = Data()
        var frames: [(UInt8, Data)] = []
        let lock = NSLock()

        init(port: UInt16, pin: Data, pinOK: @escaping (Bool) -> Void = { _ in }) {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            let q = DispatchQueue(label: "test.client")
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
                let t = sec_trust_copy_ref(trust).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(t) as? [SecCertificate] ?? []
                let raw = chain.first.flatMap(SecCertificateCopyKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? }
                let ok = raw.map { Data(SHA256.hash(data: PairingStore.p256SpkiHeader + $0)) == pin } ?? false
                pinOK(ok)
                complete(ok)
            }, q)
            conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls))
            conn.start(queue: q)
            receive()
        }

        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, err in
                guard let self else { return }
                if let d {
                    self.lock.lock()
                    self.buffer.append(d)
                    self.frames += HostServer.drain(&self.buffer)
                    self.lock.unlock()
                }
                if !done && err == nil { self.receive() }
            }
        }

        func send(_ type: MessageType, _ p: Data) { conn.send(content: Framing.encode(type, p), completion: .idempotent) }

        func wait(for type: MessageType, timeout: TimeInterval = 10) -> Data? {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                lock.lock()
                if let i = frames.firstIndex(where: { $0.0 == type.rawValue }) {
                    let f = frames.remove(at: i)
                    lock.unlock()
                    return f.1
                }
                lock.unlock()
                usleep(20_000)
            }
            return nil
        }
    }

    func hello(_ challenge: Data, key: Data, caps: UInt32) -> Data {
        let nonce = challenge.subdata(in: (challenge.startIndex + 1)..<(challenge.startIndex + 33))
        var m = Data("mrw2".utf8); m.append(nonce); m.append(pairing.pin)
        return Data([2]) + Data(HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: key))) + Data.from(u32: caps)
    }

    func testControlChannelGetsHelloCatalogAndStatus() throws {
        let c = Client(port: port, pin: pairing.pin)
        let challenge = try XCTUnwrap(c.wait(for: .authChallenge))
        XCTAssertEqual(challenge.count, 33)
        c.send(.hello, hello(challenge, key: pairing.key, caps: ClientCaps.control))
        let ok = try XCTUnwrap(c.wait(for: .helloOK))
        let info = try JSONDecoder().decode(HostInfo.self, from: ok)
        XCTAssertEqual(info.os, "macos")
        XCTAssertEqual(info.protocolVersion, 2)
        XCTAssertEqual(info.channel, "control")
        XCTAssertEqual(Set(info.features ?? []), ["actions", "status", "sessions"])
        XCTAssertNotNil(c.wait(for: .actionCatalog))
        c.send(.statusSubscribe, PowerWire.subscribe(true).dropFirst(5))
        let status = try XCTUnwrap(c.wait(for: .statusSnapshot))
        XCTAssertNotNil(PowerWire.decode(StatusSnapshotWire.self, status)?.pc)
        XCTAssertNotNil(c.wait(for: .sessionList))
        XCTAssertNotNil(c.wait(for: .ping, timeout: 3), "a ping every second")
        // A control channel starts no video.
        XCTAssertNil(c.wait(for: .videoConfig, timeout: 1))
        c.conn.cancel()
    }

    func testWrongKeyIsRejected() throws {
        let c = Client(port: port, pin: pairing.pin)
        let challenge = try XCTUnwrap(c.wait(for: .authChallenge))
        c.send(.hello, hello(challenge, key: Data(repeating: 9, count: 32), caps: ClientCaps.control))
        let fail = try XCTUnwrap(c.wait(for: .helloFail))
        XCTAssertEqual(String(decoding: fail, as: UTF8.self), "auth-failed")
        XCTAssertNil(c.wait(for: .helloOK, timeout: 1))
        c.conn.cancel()
    }

    func testAWrongPinNeverConnects() throws {
        var pinSeen: Bool?
        let c = Client(port: port, pin: Data(repeating: 1, count: 32)) { pinSeen = $0 }
        XCTAssertNil(c.wait(for: .authChallenge, timeout: 3))
        XCTAssertEqual(pinSeen, false)
        c.conn.cancel()
    }
}
