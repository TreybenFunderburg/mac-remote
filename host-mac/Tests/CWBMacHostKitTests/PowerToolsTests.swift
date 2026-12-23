import XCTest
@testable import CWBMacHostKit

final class FakePeer: PowerPeer {
    let who = "test-phone"
    var sent: [(MessageType, Data)] = []
    var typed: [String] = []
    let lock = NSLock()
    func sendRaw(_ type: MessageType, _ payload: Data) { lock.lock(); sent.append((type, payload)); lock.unlock() }
    func typeText(_ text: String, enter: Bool) { typed.append(text) }

    func updates() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return sent.filter { $0.0 == .actionUpdate }.compactMap { (try? JSONSerialization.jsonObject(with: $0.1)) as? [String: Any] }
    }
}

final class PowerToolsTests: XCTestCase {
    var tmp: URL!
    var power: PowerTools!
    let queue = DispatchQueue(label: "test.power")
    let key = Data((0..<32).map { UInt8($0 &* 7) })

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cwbr-power-\(UUID().uuidString)")
        let paths = HostPaths(support: tmp.appendingPathComponent("support"), logs: tmp.appendingPathComponent("logs"))
        power = PowerTools(config: HostConfig(), pairingKey: key, paths: paths, queue: queue, dry: true)
        power.claudeAvailable = true
        power.sessions.roots = []
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func request(_ peer: FakePeer, _ body: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: body)
        queue.sync { power.handle(peer, .actionRequest, data) }
    }

    /// Waits until an update for `id` reaches `state`.
    private func waitFor(_ peer: FakePeer, id: String, state: String, file: StaticString = #file, line: UInt = #line) -> [String: Any]? {
        for _ in 0..<200 {
            if let u = peer.updates().last(where: { $0["id"] as? String == id && $0["state"] as? String == state }) { return u }
            usleep(20_000)
        }
        XCTFail("no \(state) for \(id): \(peer.updates())", file: file, line: line)
        return nil
    }

    func testCatalogListsMacActionsAndConfiguredRefs() throws {
        let peer = FakePeer()
        queue.sync { power.attach(peer) }
        let (type, payload) = try XCTUnwrap(peer.sent.first)
        XCTAssertEqual(type, .actionCatalog)
        let catalog = try XCTUnwrap(PowerWire.decode(PowerCatalog.self, payload))
        let ids = Set(catalog.actions.map(\.id))
        for id in ["mac.lock", "mac.displaySleep", "mac.restart", "term.open", "claude.answer", "clip.pull"] {
            XCTAssertTrue(ids.contains(id), id)
        }
        XCTAssertFalse(ids.contains("pc.shutdown"))
        XCTAssertEqual(catalog.actions.first { $0.id == "mac.restart" }?.risk, "high")
        XCTAssertEqual(catalog.actions.first { $0.id == "claude.stop" }?.risk, "medium")
        XCTAssertTrue(catalog.apps.contains { $0.id == "terminal" })
        XCTAssertTrue(catalog.quickGrid.contains("mac.lock"))
    }

    func testClaudeActionsHiddenWithoutClaude() {
        power.claudeAvailable = false
        XCTAssertFalse(power.actions.contains { $0.id.hasPrefix("claude.") })
        XCTAssertTrue(power.actions.contains { $0.id == "term.open" })
    }

    func testValidation() throws {
        let send = try XCTUnwrap(MacCatalog.find("claude.send"))
        XCTAssertNotNil(MacCatalog.validate(send, ["session": .string("1:2")]).1, "text is required")
        XCTAssertNotNil(MacCatalog.validate(send, ["session": .string("1:2"), "text": .string("!rm -rf ~")]).1)
        XCTAssertNotNil(MacCatalog.validate(send, ["session": .string("1:2"), "text": .string("hi\u{1}there")]).1)
        XCTAssertNotNil(MacCatalog.validate(send, ["session": .string("1:2"), "text": .string("hi"), "bogus": .bool(true)]).1)
        XCTAssertNil(MacCatalog.validate(send, ["session": .string("1:2"), "text": .string("hello"), "enter": .bool(true)]).1)

        let answer = try XCTUnwrap(MacCatalog.find("claude.answer"))
        XCTAssertNotNil(MacCatalog.validate(answer, ["session": .string("1:2"), "statusAt": .number(5), "choice": .string("maybe")]).1)
        XCTAssertNotNil(MacCatalog.validate(answer, ["session": .string("1:2"), "statusAt": .number(1.5), "choice": .string("yes")]).1)
        XCTAssertNotNil(MacCatalog.validate(answer, ["session": .string("1:2"), "statusAt": .number(5), "choice": .string("option"),
                                                     "option": .number(10)]).1)
        XCTAssertNil(MacCatalog.validate(answer, ["session": .string("1:2"), "statusAt": .number(5), "choice": .string("yes")]).1)

        let new = try XCTUnwrap(MacCatalog.find("claude.new"))
        XCTAssertNotNil(MacCatalog.validate(new, ["dir": .string("home"), "name": .string("-rm")]).1)
        XCTAssertNotNil(MacCatalog.validate(new, ["dir": .string("home"), "name": .string("a;b")]).1)
        XCTAssertNil(MacCatalog.validate(new, ["dir": .string("home"), "name": .string("fix bug 2")]).1)
    }

    func testCanonicalParamsMatchTheClient() {
        let r = ActionRequestWire(id: "x", action: "a", params: ["s": .string("v"), "b": .bool(false), "n": .number(42)])
        XCTAssertEqual(MacCatalog.canonical(r.params), r.canonicalParams)
        XCTAssertNil(MacCatalog.canonical(["f": .number(1.5)]))
    }

    func testUnknownActionAndMediumRiskNeedConfirm() {
        let peer = FakePeer()
        request(peer, ["id": "u1", "action": "pc.shutdown", "params": [:]])
        XCTAssertEqual(peer.updates().last?["error"] as? String, "unknown action")
        request(peer, ["id": "m1", "action": "claude.stop", "params": ["session": "1:2"]])
        XCTAssertEqual(peer.updates().last?["state"] as? String, "failed")
        XCTAssertTrue((peer.updates().last?["error"] as? String ?? "").contains("confirm"))
    }

    func testRestartNeedsAValidFaceIDProof() throws {
        let peer = FakePeer()
        request(peer, ["id": "r1", "action": "mac.restart", "params": [:]])
        let needs = try XCTUnwrap(peer.updates().last)
        XCTAssertEqual(needs["state"] as? String, "needsConfirm")
        let nonceHex = try XCTUnwrap(needs["nonce"] as? String)
        let nonce = try XCTUnwrap(PowerTools.hex(nonceHex))
        XCTAssertEqual(nonce.count, 32)

        // A wrong proof is refused, and the nonce is spent.
        request(peer, ["id": "r1", "action": "mac.restart", "params": [:], "confirm": true, "nonce": nonceHex,
                       "proof": String(repeating: "00", count: 32)])
        XCTAssertEqual(peer.updates().last?["state"] as? String, "failed")
        request(peer, ["id": "r2", "action": "mac.restart", "params": [:]])
        let n2 = try XCTUnwrap(peer.updates().last?["nonce"] as? String)
        let confirmKey = ConfirmProof.deriveKey(pairingKey: key)
        let proof = ConfirmProof.proof(confirmKey: confirmKey, nonce: PowerTools.hex(n2)!, id: "r2", action: "mac.restart", params: [:])
        request(peer, ["id": "r2", "action": "mac.restart", "params": [:], "confirm": true, "nonce": n2,
                       "proof": proof.map { String(format: "%02x", $0) }.joined()])
        let done = waitFor(peer, id: "r2", state: "done")
        XCTAssertEqual(done?["result"] as? String, "dry-run: restart")
    }

    func testRetryWithTheSameIdNeverRunsTwice() {
        let peer = FakePeer()
        request(peer, ["id": "l1", "action": "mac.lock", "params": [:]])
        _ = waitFor(peer, id: "l1", state: "done")
        let before = peer.updates().count
        request(peer, ["id": "l1", "action": "mac.lock", "params": [:]])
        XCTAssertEqual(peer.updates().count, before + 1)
        XCTAssertEqual(peer.updates().last?["state"] as? String, "done")
        let audit = power.audit.tail(10)
        XCTAssertEqual(audit.filter { $0["action"] as? String == "mac.lock" }.count, 1)
    }

    func testAuditNeverStoresTypedText() throws {
        let peer = FakePeer()
        request(peer, ["id": "t1", "action": "text.send", "params": ["text": "secret words", "enter": true]])
        _ = waitFor(peer, id: "t1", state: "done")
        let raw = try String(contentsOf: power.audit.url)
        XCTAssertFalse(raw.contains("secret words"))
        XCTAssertTrue(raw.contains("12 chars"))
    }

    func testFoldersResolveOnlyInsideHome() {
        var cfg = HostConfig()
        cfg.dirs = [.init(id: "home", label: "Home", path: "~"), .init(id: "etc", label: "etc", path: "/etc"),
                    .init(id: "gone", label: "Gone", path: "~/no-such-folder-\(UUID().uuidString)")]
        XCTAssertNotNil(cfg.resolveDir(id: "home"))
        XCTAssertNil(cfg.resolveDir(id: "etc"))
        XCTAssertNil(cfg.resolveDir(id: "gone"))
        XCTAssertNil(cfg.resolveDir(id: "nope"))
        XCTAssertEqual(cfg.availableDirs.map(\.id), ["home"])
    }

    func testStatusSnapshotDecodesAsTheClientShape() throws {
        let s = MacStatus()
        _ = s.snapshot()
        let snap = try XCTUnwrap(PowerWire.decode(StatusSnapshotWire.self, PowerTools.json(s.snapshot())))
        XCTAssertNotNil(snap.pc?.name)
        XCTAssertNotNil(snap.pc?.ramTotalBytes)
        XCTAssertEqual(snap.disks.first?.drive, "Mac")
    }

    func testShellQuote() {
        XCTAssertEqual(MacSystem.shellQuote("a b"), "'a b'")
        XCTAssertEqual(MacSystem.shellQuote("it's"), "'it'\\''s'")
    }
}
