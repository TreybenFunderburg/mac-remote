import CryptoKit
import XCTest
@testable import MacRemote

/// Files tab: chunk framing, chunked download and upload with resume (against
/// the in-memory PC), Face ID for delete and overwrite, Send to Claude's
/// safe-send rule, the Share Extension outbox, sorting and code coloring.
@MainActor
final class FilesTests: XCTestCase {
    private var tmp: URL!
    private var host: MockFilesHost!
    private var client: FilesClient!

    override func setUp() {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("files-tests-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        host = MockFilesHost()
        host.rootList = [FileRootItem(id: "a", label: "A", kind: "windows", wslPath: nil),
                         FileRootItem(id: "wsl-home", label: "WSL home", kind: "wsl", wslPath: "/home/demo")]
        let dir = MockFilesHost.Node(data: Data(), isDir: true, mtime: Date())
        host.files = ["a": ["": dir, "sub": dir], "wsl-home": ["": dir]]
        client = FilesClient(transport: host)
        client.timeout = 5
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func bytes(_ n: Int, seed: UInt8 = 3) -> Data {
        Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31) &+ seed })
    }

    private func put(_ path: String, _ data: Data, root: String = "a") {
        host.files[root]?[path] = MockFilesHost.Node(data: data, isDir: false, mtime: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func model() -> FilesModel {
        let dirs = FilesDirs(base: tmp.appendingPathComponent("t"), documents: tmp.appendingPathComponent("docs"),
                             caches: tmp.appendingPathComponent("c"), temp: tmp.appendingPathComponent("tmp"))
        let m = FilesModel(dirs: dirs)
        m.attach(client, available: true)
        m.keyOverride = host.confirmKey
        return m
    }

    // MARK: Framing

    func testChunkRoundTrip() throws {
        let data = bytes(1000)
        let enc = FilesWire.encodeChunk(UploadChunkHeader(up: "ab", offset: 512), data)
        let (h, d) = try XCTUnwrap(FilesWire.decodeChunk(enc))
        XCTAssertEqual(try JSONDecoder().decode(UploadChunkHeader.self, from: h), UploadChunkHeader(up: "ab", offset: 512))
        XCTAssertEqual(d, data)
        XCTAssertNil(FilesWire.decodeChunk(Data([0, 0])))
        XCTAssertNil(FilesWire.decodeChunk(Data([0, 0, 0, 99, 1, 2])))          // header longer than the payload
        XCTAssertNil(FilesWire.decodeChunk(Data([0, 0, 0x20, 0, 1])))           // header over 4 KiB
        XCTAssertEqual(FilesWire.newToken().count, 32)
    }

    func testProtocolIdsAreInTheFilesRange() {
        let ids: [MessageType] = [.filesRequest, .filesUpload, .filesRead, .filesReply, .filesData, .filesProgress]
        XCTAssertEqual(ids.map(\.rawValue), [0x78, 0x79, 0x7A, 0x7C, 0x7D, 0x7E])
        XCTAssertFalse(ids.contains { ControlWireID.isControl($0.rawValue) }, "files messages stay off the Pit Wall route")
    }

    // MARK: Download

    func testDownloadStreamsInPiecesAndResumes() async throws {
        let big = bytes(2 * 1024 * 1024 + 300_001)
        put("sub/big.bin", big)
        let part = tmp.appendingPathComponent("big.part")
        var seen: [Int64] = []
        let remote = try await client.download(root: "a", path: "sub/big.bin", to: part, known: nil) { have, _ in seen.append(have) }
        XCTAssertEqual(try Data(contentsOf: part), big)
        XCTAssertEqual(remote.size, Int64(big.count))
        let reads = host.sentTypes.filter { $0 == MessageType.filesRead.rawValue }.count
        XCTAssertEqual(reads, 5, "2.3 MB in 512 KiB pieces")
        XCTAssertEqual(seen.last, Int64(big.count))

        // Resume: keep the first 1 MiB of the part file; only the rest is asked for.
        let h = try FileHandle(forWritingTo: part)
        try h.truncate(atOffset: 1024 * 1024)
        try h.close()
        let before = host.sentTypes.filter { $0 == MessageType.filesRead.rawValue }.count
        _ = try await client.download(root: "a", path: "sub/big.bin", to: part, known: remote) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: part), big)
        XCTAssertEqual(host.sentTypes.filter { $0 == MessageType.filesRead.rawValue }.count - before, 3, "only the missing 1.3 MB")

        // The PC's copy changed: start over instead of mixing two versions.
        let h2 = try FileHandle(forWritingTo: part)
        try h2.truncate(atOffset: 1024 * 1024)
        try h2.close()
        let changed = bytes(2 * 1024 * 1024 + 300_001, seed: 9)
        put("sub/big.bin", changed)
        host.files["a"]?["sub/big.bin"]?.mtime = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await client.download(root: "a", path: "sub/big.bin", to: part, known: remote) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: part), changed)
    }

    func testDownloadRefusalsComeBackInWords() async {
        do {
            _ = try await client.download(root: "a", path: "../outside", to: tmp.appendingPathComponent("x"), known: nil) { _, _ in }
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? FilesFailure, .host("bad path"))
        }
    }

    // MARK: Upload

    func testUploadResumesAfterADroppedConnection() async throws {
        let payload = bytes(1536 * 1024 + 77)
        let file = tmp.appendingPathComponent("up.bin")
        try payload.write(to: file)
        let token = FilesWire.newToken()
        host.dropUploadAfter = 1024 * 1024
        let lost = Task { @MainActor in
            // The channel notices the drop.
            while !self.host.dropped { try? await Task.sleep(for: .milliseconds(10)) }
            self.client.connectionLost()
        }
        do {
            _ = try await client.upload(file: file, name: "up.bin", token: token, to: .folder(root: "a", path: "sub")) { _, _ in }
            XCTFail("expected the drop")
        } catch {
            XCTAssertEqual(error as? FilesFailure, .notConnected)
        }
        _ = await lost.value
        // Back: the same token picks up at 1 MiB.
        host.dropped = false
        host.dropUploadAfter = nil
        var first: Int64 = -1
        _ = try await client.upload(file: file, name: "up.bin", token: token, to: .folder(root: "a", path: "sub")) { have, _ in
            if first < 0 { first = have }
        }
        XCTAssertEqual(first, 1024 * 1024, "resumed where the PC's staged copy ended")
        let sha = try await FilesClient.sha256(of: file)
        XCTAssertEqual(sha, SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined())
        let r = try await client.finishUpload(token: token, sha256: sha)
        XCTAssertEqual(r["path"]?.string, "sub/up.bin")
        XCTAssertEqual(host.files["a"]?["sub/up.bin"]?.data, payload)
    }

    func testUploadKeepsBothAndChecksTheChecksum() async throws {
        put("sub/a.txt", Data("old".utf8))
        let file = tmp.appendingPathComponent("a.txt")
        try Data("new".utf8).write(to: file)
        let t1 = FilesWire.newToken()
        _ = try await client.upload(file: file, name: "a.txt", token: t1, to: .folder(root: "a", path: "sub")) { _, _ in }
        do {
            _ = try await client.finishUpload(token: t1, sha256: String(repeating: "0", count: 64))
            XCTFail("a wrong checksum must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("checksum"))
        }
        let t2 = FilesWire.newToken()
        _ = try await client.upload(file: file, name: "a.txt", token: t2, to: .folder(root: "a", path: "sub")) { _, _ in }
        let r = try await client.finishUpload(token: t2, sha256: try await FilesClient.sha256(of: file))
        XCTAssertEqual(r["name"]?.string, "a (2).txt")
        XCTAssertEqual(host.files["a"]?["sub/a.txt"]?.data, Data("old".utf8), "the original is untouched")
    }

    // MARK: Face ID

    func testDeleteNeedsAProof() async throws {
        put("sub/gone.txt", Data("x".utf8))
        let m = model()
        await m.open(root: FileRootItem(id: "a", label: "A", kind: "windows", wslPath: nil))
        let e = FileEntry(name: "gone.txt", path: "sub/gone.txt", isDir: false, size: 1, modified: Date())
        m.keyOverride = Data(repeating: 1, count: 32)     // the wrong key
        await m.delete(e)
        XCTAssertNotNil(host.files["a"]?["sub/gone.txt"], "a bad proof deletes nothing")
        m.keyOverride = host.confirmKey
        await m.delete(e)
        XCTAssertNil(host.files["a"]?["sub/gone.txt"])
    }

    func testOverwriteNeedsAProof() async throws {
        put("sub/a.txt", Data("old".utf8))
        let m = model()
        let file = tmp.appendingPathComponent("a.txt")
        try Data("new".utf8).write(to: file)
        m.keyOverride = Data(repeating: 1, count: 32)
        m.upload(file: file, name: "a.txt", to: .folder(root: "a", path: "sub"), overwrite: true)
        await m.drain()
        XCTAssertEqual(m.transfers.first?.state, .failed)
        XCTAssertEqual(host.files["a"]?["sub/a.txt"]?.data, Data("old".utf8))
        m.keyOverride = host.confirmKey
        m.upload(file: file, name: "a.txt", to: .folder(root: "a", path: "sub"), overwrite: true)
        await m.drain()
        XCTAssertEqual(m.transfers.first?.state, .done, m.transfers.first?.error ?? "")
        XCTAssertEqual(host.files["a"]?["sub/a.txt"]?.data, Data("new".utf8))
    }

    // MARK: Send to Claude (safe send)

    private final class FakeSource: PitWallSource {
        var onEvent: ((PitWallEvent) -> Void)?
        var isAvailable = true
        var isConnected = true
        var sent: [PitWallRequest] = []
        func send(_ request: PitWallRequest) { sent.append(request) }
    }

    private func session(_ id: String, _ status: SessionStatus) -> AgentSession {
        AgentSession(id: id, name: "claude " + id, tool: .claude, accountId: nil, cwd: nil, status: status, statusSince: nil,
                     waiting: nil, lastLine: nil, tab: nil, ref: "1:\(id)")
    }

    func testSendToClaudeTypesOnlyIntoASessionThatIsNotWaiting() async throws {
        let store = PitWallStore()
        let src = FakeSource()
        store.attach(src)
        store.apply(.sessions([session("busy1", .busy), session("wait1", .waiting)]))
        let m = model()
        m.store = store
        let pic = tmp.appendingPathComponent("Screen Shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: pic)

        m.sendToClaude(pic, session: store.sessions.first { $0.id == "busy1" })
        await m.drain()
        let done = try XCTUnwrap(m.transfers.first)
        XCTAssertEqual(done.state, .done, done.error ?? "")
        XCTAssertNotNil(host.files["wsl-home"]?["cwb-inbox/claude-busy1/20261223-141502-Screen-Shot.png"], "lands in the session's inbox")
        XCTAssertEqual(src.sent.last, .reply(sessionId: "busy1", text: "Look at this file: /home/demo/cwb-inbox/claude-busy1/20261223-141502-Screen-Shot.png"))

        src.sent = []
        try Data([1, 2, 3]).write(to: pic)
        m.sendToClaude(pic, session: store.sessions.first { $0.id == "wait1" })
        await m.drain()
        let held = try XCTUnwrap(m.transfers.first)
        XCTAssertEqual(held.state, .done)
        XCTAssertTrue(src.sent.isEmpty, "never typed into a session waiting on a prompt")
        XCTAssertNotNil(held.pendingMessage)

        // Answered: Tell sends it.
        store.apply(.sessions([session("busy1", .busy), session("wait1", .idle)]))
        m.tell(held.id, held.pendingMessage ?? "")
        XCTAssertEqual(src.sent.count, 1)
        if case .reply(let sid, let text) = src.sent[0] { XCTAssertEqual(sid, "wait1"); XCTAssertTrue(text.hasPrefix("Look at this file: ")) }
        else { XCTFail("expected a reply") }
    }

    func testNewSessionStartsWithTheFile() async throws {
        let store = PitWallStore()
        let src = FakeSource()
        store.attach(src)
        let m = model()
        m.store = store
        let f = tmp.appendingPathComponent("notes.txt")
        try Data("hi".utf8).write(to: f)
        m.sendToClaude(f, session: nil)
        await m.drain()
        guard case .runAction(_, let action, let params, let confirm) = try XCTUnwrap(src.sent.last) else { return XCTFail("no action") }
        XCTAssertEqual(action, "claude.new")
        XCTAssertFalse(confirm)
        XCTAssertEqual(params["prompt"]?.string, "Look at this file: /home/demo/cwb-inbox/new-session/20261223-141502-notes.txt")
    }

    // MARK: Share Extension outbox

    func testOutboxHandsItemsToTheApp() throws {
        let box = Outbox(base: tmp.appendingPathComponent("Outbox"))
        let f = tmp.appendingPathComponent("photo.jpg")
        try Data([1, 2, 3]).write(to: f)
        let a = try box.add(file: f, name: "photo.jpg", text: nil, target: .session(id: "s1", name: "claude x"), now: Date(timeIntervalSince1970: 10))
        let b = try box.add(file: nil, name: nil, text: "https://example.com", target: .pc, now: Date(timeIntervalSince1970: 20))
        // An unfinished copy (no item.json) is ignored.
        try FileManager.default.createDirectory(at: box.base.appendingPathComponent("half"), withIntermediateDirectories: true)
        XCTAssertEqual(box.pending().map(\.id), [a.id, b.id])
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(box.fileURL(a))), Data([1, 2, 3]))
        XCTAssertNil(box.fileURL(b))
        box.remove(a)
        XCTAssertEqual(box.pending().map(\.id), [b.id])
        box.saveSnapshot(SessionSnapshot(sessions: [.init(id: "s1", name: "claude x", status: "busy")], saved: Date()))
        XCTAssertEqual(box.loadSnapshot()?.sessions.first?.name, "claude x")
    }

    func testSafeNames() {
        XCTAssertEqual(Outbox.safeName("../../etc/passwd"), "-..-etc-passwd")
        XCTAssertEqual(Outbox.safeName("a\u{0}b:c*?.png"), "abc.png")
        XCTAssertEqual(Outbox.safeName(" . "), "file")
        XCTAssertEqual(Outbox.safeName(String(repeating: "a", count: 300) + ".jpg").count, 154)
    }

    func testOutboxItemsBecomeTransfers() async throws {
        let box = Outbox(base: tmp.appendingPathComponent("Outbox2"))
        let f = tmp.appendingPathComponent("doc.pdf")
        try Data("%PDF".utf8).write(to: f)
        try box.add(file: f, name: "doc.pdf", text: nil, target: .pc)
        host.files["downloads"] = ["": MockFilesHost.Node(data: Data(), isDir: true, mtime: Date())]
        let m = model()
        m.processOutbox(box)
        await m.drain()
        XCTAssertTrue(box.pending().isEmpty)
        XCTAssertEqual(host.files["downloads"]?["doc.pdf"]?.data, Data("%PDF".utf8))
    }

    // MARK: Browsing helpers

    func testSortKeepsFoldersFirst() {
        let d = Date(timeIntervalSince1970: 1000)
        let list = [
            FileEntry(name: "b.txt", path: "b.txt", isDir: false, size: 10, modified: d),
            FileEntry(name: "Z", path: "Z", isDir: true, size: 0, modified: d),
            FileEntry(name: "a10.txt", path: "a10.txt", isDir: false, size: 99, modified: d + 5),
            FileEntry(name: "a9.txt", path: "a9.txt", isDir: false, size: 5, modified: d - 5),
        ]
        XCTAssertEqual(FileSort.name.sorted(list).map(\.name), ["Z", "a9.txt", "a10.txt", "b.txt"])
        XCTAssertEqual(FileSort.date.sorted(list).map(\.name), ["Z", "a10.txt", "b.txt", "a9.txt"])
        XCTAssertEqual(FileSort.size.sorted(list).map(\.name), ["Z", "a10.txt", "b.txt", "a9.txt"])
        XCTAssertEqual(FileSort.name.sorted(list, ascending: false).map(\.name), ["Z", "b.txt", "a10.txt", "a9.txt"])
    }

    func testListAndSearchThroughTheModel() async {
        put("sub/needle.txt", Data())
        put("Needle2.md", Data())
        let m = model()
        await m.loadRoots()
        XCTAssertEqual(m.roots.map(\.id), ["a", "wsl-home"])
        XCTAssertEqual(m.entries.map(\.name).sorted(), ["Needle2.md", "sub"])
        m.query = "needle"
        m.search()
        for _ in 0..<100 where m.searching { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Set(m.results.map(\.path)), ["sub/needle.txt", "Needle2.md"])
    }

    func testKinds() {
        XCTAssertEqual(FileKind(ext: "heic"), .image)
        XCTAssertEqual(FileKind(ext: "swift"), .code)
        XCTAssertEqual(FileKind(ext: "log"), .text)
        XCTAssertEqual(FileKind(ext: "pdf"), .pdf)
        XCTAssertEqual(FileKind(ext: "exe"), .other)
    }

    func testHighlighter() {
        let hl = Highlighter(lang: .swift)
        let (t, open) = hl.tokens("let x = \"hi\" // note", inComment: false)
        XCTAssertFalse(open)
        XCTAssertEqual(t.first, .init(text: "let", kind: .keyword))
        XCTAssertTrue(t.contains(.init(text: "\"hi\"", kind: .string)))
        XCTAssertEqual(t.last, .init(text: "// note", kind: .comment))
        let (_, o1) = hl.tokens("a /* start", inComment: false)
        XCTAssertTrue(o1)
        let (t2, o2) = hl.tokens("still */ return 42", inComment: true)
        XCTAssertFalse(o2)
        XCTAssertEqual(t2.first, .init(text: "still */", kind: .comment))
        XCTAssertTrue(t2.contains(.init(text: "return", kind: .keyword)))
        XCTAssertTrue(t2.contains(.init(text: "42", kind: .number)))
        let py = Highlighter(lang: .python).tokens("def f(): # x", inComment: false).0
        XCTAssertEqual(py.first, .init(text: "def", kind: .keyword))
        XCTAssertEqual(py.last?.kind, .comment)
        XCTAssertEqual(Highlighter(lang: nil).tokens("plain", inComment: false).0, [.init(text: "plain", kind: .plain)])
    }
}
