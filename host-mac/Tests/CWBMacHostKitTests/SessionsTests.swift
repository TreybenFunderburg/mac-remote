import XCTest
@testable import CWBMacHostKit

final class SessionsTests: XCTestCase {
    var root: URL!
    let sid = "0b5c2a9e-1111-4222-8333-944455556666"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cwbr-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/-Users-x-proj"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func writeRecord(status: String, waitingFor: String? = nil, tmux: String? = nil) throws {
        var rec: [String: Any] = ["pid": 4242, "procStart": "991", "sessionId": sid, "cwd": "/Users/x/proj", "name": "proj",
                                  "status": status, "statusUpdatedAt": 1_700_000_000_000, "startedAt": 1, "peerToken": "SECRET"]
        if let waitingFor { rec["waitingFor"] = waitingFor }
        if let tmux { rec["tmux"] = tmux }
        try JSONSerialization.data(withJSONObject: rec).write(to: root.appendingPathComponent("sessions/4242.json"))
    }

    func writeTranscript(_ entries: [[String: Any]]) throws {
        let lines = try entries.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: root.appendingPathComponent("projects/-Users-x-proj/\(sid).jsonl"),
                                                         atomically: true, encoding: .utf8)
    }

    func make() -> MacSessions {
        let s = MacSessions(roots: [.init(label: "Claude 1", path: root.path)], tmuxPath: nil)
        s.isLive = { $0 == 4242 }
        return s
    }

    func testListDropsTheTokenAndReadsTheTranscript() throws {
        try writeRecord(status: "waiting", waitingFor: "permission prompt")
        try writeTranscript([
            ["type": "user", "message": ["content": "please run it"]],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "Running the build"],
                                                          ["type": "tool_use", "id": "t1", "name": "Bash",
                                                           "input": ["command": "make test"]]]]],
        ])
        let list = make().list()
        XCTAssertEqual(list.count, 1)
        let v = list[0]
        XCTAssertNil(v["peerToken"])
        XCTAssertEqual(v["ref"] as? String, "4242:991")
        XCTAssertEqual(v["status"] as? String, "waiting")
        XCTAssertEqual(v["account"] as? String, "Claude 1")
        XCTAssertEqual((v["lastLine"] as? [String: String])?["text"], "Running the build")
        XCTAssertEqual((v["pending"] as? [String: Any])?["preview"] as? String, "make test")
        XCTAssertEqual(v["tmux"] as? Bool, false)
        // The client decodes it.
        let wire = try XCTUnwrap(PowerWire.decode(SessionListWire.self, PowerTools.json(["wsl": "up", "claude": list, "codex": []])))
        XCTAssertEqual(wire.claude.first?.pending?.preview, "make test")
    }

    func testDeadProcessesAreLeftOut() throws {
        try writeRecord(status: "idle")
        let s = make()
        s.isLive = { _ in false }
        XCTAssertEqual(s.list().count, 0)
    }

    func testAnswersGoThroughTmuxWithTheScreensOptions() throws {
        try writeRecord(status: "waiting", waitingFor: "permission prompt", tmux: "/private/tmp/tmux-501/default,1,0 %7")
        try writeTranscript([["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t1", "name": "Bash",
                                                                            "input": ["command": "ls"]]]]]])
        let s = make()
        var sent: [[String]] = []
        s.runTmux = { _, args in
            if args.first == "display-message" { return .init(status: 0, stdout: "4000\n", stderr: "") }
            if args.first == "capture-pane" {
                return .init(status: 0, stdout: "Do you want to proceed?\n❯ 1. Yes\n  2. Yes, and don't ask again\n  3. No\n", stderr: "")
            }
            sent.append(args)
            return .init(status: 0, stdout: "", stderr: "")
        }
        let r = try s.answer(ref: "4242:991", statusAt: 1_700_000_000_000, choice: "always", option: nil, text: nil)
        XCTAssertEqual(r["route"] as? String, "tmux")
        XCTAssertEqual(sent, [["send-keys", "-t", "%7", "2"]])
        XCTAssertThrowsError(try s.answer(ref: "4242:991", statusAt: 5, choice: "yes", option: nil, text: nil),
                             "a changed prompt is refused")
        XCTAssertThrowsError(try s.answer(ref: "1:1", statusAt: nil, choice: "yes", option: nil, text: nil))
    }

    func testNotInTmuxIsRefusedPlainly() throws {
        try writeRecord(status: "waiting", waitingFor: "permission prompt")
        XCTAssertThrowsError(try make().answer(ref: "4242:991", statusAt: nil, choice: "yes", option: nil, text: nil)) { e in
            XCTAssertTrue("\(e)".contains("tmux"))
        }
    }

    func testTypeRefusesShellAndWaiting() throws {
        try writeRecord(status: "idle", tmux: "x %3")
        let s = make()
        var sent: [[String]] = []
        s.runTmux = { _, args in
            if args.first == "display-message" { return .init(status: 0, stdout: "1\n", stderr: "") }
            sent.append(args); return .init(status: 0, stdout: "", stderr: "")
        }
        XCTAssertThrowsError(try s.type(ref: "4242:991", text: "!ls", enter: true))
        XCTAssertThrowsError(try s.type(ref: "4242:991", text: "a\nb", enter: true))
        _ = try s.type(ref: "4242:991", text: "-v please", enter: true)
        XCTAssertEqual(sent, [["send-keys", "-t", "%3", "-l", "--", "-v please"], ["send-keys", "-t", "%3", "Enter"]])
    }

    func testTail() throws {
        try writeRecord(status: "idle")
        try writeTranscript([
            ["type": "user", "message": ["content": "one"]],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "two"]]]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "x", "name": "Read", "input": ["file_path": "/a"]]]]],
        ])
        let r = try make().tail(ref: "4242:991", n: 2)
        let lines = r["lines"] as? [[String: String]]
        XCTAssertEqual(lines?.map { $0["text"] ?? "" }, ["two", "[Read] /a"])
    }

    func testParseScreen() {
        let (opts, q) = MacSessions.parseScreen("╭──╮\n│ Pick a color │\n  1. Red\n❯ 2. Blue\n  3. Type something.\n")
        XCTAssertEqual(opts, [1: "Red", 2: "Blue", 3: "Type something."])
        XCTAssertEqual(q, "Pick a color")
    }

    func testDrainAndKeyMapping() {
        var buf = Framing.encode(.text, Data("hi".utf8)) + Framing.encode(.pong, Data(count: 8))
        let frames = HostServer.drain(&buf)
        XCTAssertEqual(frames.map(\.0), [MessageType.text.rawValue, MessageType.pong.rawValue])
        var huge = Data([0x7F, 0, 0, 0, 0x15])
        XCTAssertEqual(HostServer.drain(&huge).last?.0, 0xFF)
        XCTAssertEqual(HostServer.macModifiers(16), 1)
        XCTAssertEqual(HostServer.macModifiers(8 | 2), 10)
        XCTAssertEqual(HostServer.macKeyCode(0xF0), 55)
        XCTAssertEqual(HostServer.macKeyCode(36), 36)
    }
}
