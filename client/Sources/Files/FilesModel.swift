import Photos
import SwiftUI
import UIKit

/// One upload or download, kept on disk so it resumes after the app or the
/// connection goes away.
struct Transfer: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case download, upload }
    enum State: String, Codable { case queued, running, waiting, done, failed }

    /// For uploads also the PC's staging token, so a retry resumes there.
    var id: String
    var kind: Kind
    var name: String
    /// Download: the file on the PC. Upload: the folder it goes into.
    var root: String?
    var path: String?
    /// Upload: "folder", "inbox" or "clipboard".
    var dest: String = "folder"
    /// Send to Claude: the session to tell (nil = start a new session).
    var sessionId: String?
    var sessionName: String?
    var newSession = false
    var overwrite = false
    var have: Int64 = 0
    var total: Int64 = 0
    var state: State = .queued
    var error: String?
    /// What happened, in words ("Saved to Downloads", "Sent to claude-x").
    var result: String?
    /// Download: the PC's size and time when it started (resume only if unchanged).
    var remote: FilesClient.Remote?
    /// Where the finished file is on the phone (download) or the PC (upload, WSL path when it has one).
    var finalPath: String?
    /// Send to Claude whose message could not be typed yet (the session was waiting).
    var pendingMessage: String?

    var fraction: Double { total > 0 ? min(1, Double(have) / Double(total)) : (state == .done ? 1 : 0) }
    var isActive: Bool { state == .queued || state == .running }
}

/// A file opened for a look.
struct FilePreview: Identifiable, Equatable {
    var id: String { url.path }
    var url: URL
    var name: String
    var kind: FileKind
    /// Text files: only the first part was fetched.
    var partial: Bool = false
}

struct ShareFile: Identifiable { var id: String { url.path }; var url: URL }

/// The Files tab: browsing the PC's allowed folders, transfers both ways,
/// Send to Claude, clipboard and screenshots. All PC access goes through
/// `FilesClient` on the transfer channel.
@MainActor
final class FilesModel: ObservableObject {
    // Browsing
    @Published private(set) var roots: [FileRootItem] = []
    @Published private(set) var root: FileRootItem?
    @Published private(set) var path: String = ""
    @Published private(set) var entries: [FileEntry] = []
    @Published var sort: FileSort = FileSort(rawValue: UserDefaults.standard.string(forKey: "filesSort") ?? "") ?? .name {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "filesSort") }
    }
    @Published var ascending = true
    @Published var showHidden = false
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    // Search (by name, under the current folder)
    @Published var query = ""
    @Published private(set) var results: [FileEntry] = []
    @Published private(set) var searching = false
    @Published private(set) var searchedFor = ""
    // Thumbnails by root|path|mtime
    @Published private(set) var thumbs: [String: UIImage] = [:]
    // Transfers
    @Published private(set) var transfers: [Transfer] = []
    @Published var notice: String?
    @Published var preview: FilePreview?
    @Published var share: ShareFile?
    @Published private(set) var busyOp: String?

    private(set) var client: FilesClient?
    weak var store: PitWallStore?
    var gate: ConfirmGate?
    var pairingKey: () -> Data? = { nil }
    /// Tests: the confirm key without Face ID.
    var keyOverride: Data?
    /// The host has the Files feature (and a pairing that can open the channel).
    @Published private(set) var available = false

    let dirs: FilesDirs
    private var thumbsAsked: Set<String> = []
    private var searchTask: Task<Void, Never>?
    private var runner: Task<Void, Never>?

    init(dirs: FilesDirs = .standard) {
        self.dirs = dirs
        transfers = dirs.loadJobs()
        // Anything that was running when the app stopped resumes when asked.
        for i in transfers.indices where transfers[i].state == .running { transfers[i].state = .queued }
    }

    func attach(_ client: FilesClient, available: Bool) {
        self.client = client
        self.available = available
    }

    func setAvailable(_ on: Bool) {
        available = on
        if on { kick() }
    }

    func connectionLost() {
        client?.connectionLost()
    }

    var visible: [FileEntry] {
        sort.sorted(showHidden ? entries : entries.filter { !$0.isHidden }, ascending: ascending)
    }

    var crumbs: [(name: String, path: String)] {
        guard let root else { return [] }
        var out: [(name: String, path: String)] = [(root.label, "")]
        var acc = ""
        for part in path.split(separator: "/") {
            acc = acc.isEmpty ? String(part) : acc + "/" + part
            out.append((String(part), acc))
        }
        return out
    }

    // MARK: Browse

    func loadRoots() async {
        guard let client else { return }
        do {
            let r = try await client.call("roots")
            let list = (r["roots"].flatMap { try? JSONDecoder().decode([FileRootItem].self, from: JSONEncoder().encode($0)) }) ?? []
            roots = list
            error = nil
            if root == nil || !list.contains(where: { $0.id == root?.id }) { root = list.first; path = "" }
            await reload()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func open(root r: FileRootItem) async {
        root = r
        path = ""
        clearSearch()
        await reload()
    }

    func open(folder: String) async {
        path = folder
        clearSearch()
        await reload()
    }

    func up() async {
        guard !path.isEmpty else { return }
        await open(folder: path.split(separator: "/").dropLast().joined(separator: "/"))
    }

    func reload() async {
        guard let client, let root else { return }
        loading = true
        defer { loading = false }
        let asked = (root.id, path)
        do {
            let r = try await client.call("list", ["root": .string(root.id), "path": .string(path)])
            guard asked == (self.root?.id ?? "", self.path) else { return }
            let wire = (r["entries"].flatMap { try? JSONDecoder().decode(Lossy<FileEntryWire>.self, from: JSONEncoder().encode($0)) })?.items ?? []
            entries = wire.map { FileEntry($0, parent: path) }
            error = nil
        } catch {
            guard asked == (self.root?.id ?? "", self.path) else { return }
            entries = []
            self.error = error.localizedDescription
        }
    }

    // MARK: Search

    private var searchId: String?

    func search() {
        let q = query.trimmingCharacters(in: .whitespaces)
        clearSearch()
        guard let client, let root, !q.isEmpty else { return }
        let id = UUID().uuidString
        searchId = id
        searching = true
        searchedFor = q
        let base = path
        searchTask = Task { [weak self] in
            do {
                _ = try await client.search(root: root.id, path: base, query: q, id: id) { batch in
                    guard self?.searchId == id else { return }
                    self?.results.append(contentsOf: batch)
                }
            } catch {
                if self?.searchId == id { self?.notice = error.localizedDescription }
            }
            if self?.searchId == id { self?.searching = false }
        }
    }

    /// Stops a running search (the PC stops walking) and clears the results.
    func clearSearch() {
        if let id = searchId, searching, let client {
            Task { _ = try? await client.call("cancel", ["target": .string(id)], timeout: 5) }
        }
        searchId = nil
        searchTask = nil
        results = []
        searching = false
        searchedFor = ""
    }

    // MARK: Thumbnails

    func thumbKey(_ e: FileEntry) -> String { "\(root?.id ?? "")|\(e.path)|\(Int64(e.modified.timeIntervalSince1970))" }

    func thumbnail(for e: FileEntry) {
        guard e.kind == .image, e.canOpen, let client, let root else { return }
        let key = thumbKey(e)
        guard thumbs[key] == nil, !thumbsAsked.contains(key) else { return }
        thumbsAsked.insert(key)
        if let cached = dirs.cachedThumb(key) { thumbs[key] = cached; return }
        Task {
            guard let r = try? await client.call("thumb", ["root": .string(root.id), "path": .string(e.path), "px": .number(240)]),
                  let b64 = r["jpeg"]?.string, let data = Data(base64Encoded: b64), let img = UIImage(data: data) else { return }
            thumbs[key] = img
            dirs.cacheThumb(key, data)
        }
    }

    // MARK: Folder changes

    func makeFolder(named name: String) async {
        guard let client, let root else { return }
        do {
            try await client.call("mkdir", ["root": .string(root.id), "path": .string(path), "name": .string(name)])
            Haptics.success()
            await reload()
        } catch { fail(error) }
    }

    func rename(_ e: FileEntry, to name: String) async {
        guard let client, let root, name != e.name else { return }
        do {
            try await client.call("rename", ["root": .string(root.id), "path": .string(e.path), "name": .string(name)])
            Haptics.success()
            await reload()
        } catch { fail(error) }
    }

    /// To the Recycle Bin (WSL: its trash), after Face ID.
    func delete(_ e: FileEntry) async {
        guard let client, let root else { return }
        let id = UUID().uuidString
        let canon = ["root": root.id, "path": e.path]
        do {
            let r = try await confirmed(id: id, action: FilesWire.deleteAction, canonical: canon) { proof in
                var p: [String: JSONValue] = ["root": .string(root.id), "path": .string(e.path)]
                if let proof { p["nonce"] = .string(proof.nonce); p["proof"] = .string(proof.proof) }
                return try await client.call("delete", p, id: id)
            }
            notice = "\(e.name) moved to the \(r["movedTo"]?.string ?? "Recycle Bin")"
            Haptics.success()
            entries.removeAll { $0.path == e.path }
            results.removeAll { $0.path == e.path }
        } catch { fail(error) }
    }

    /// Runs `op` once; when the PC asks for Face ID, proves it and runs it again
    /// with the proof (same request id, as the proof covers it).
    func confirmed(id: String, action: String, canonical: [String: String],
                   _ op: ((nonce: String, proof: String)?) async throws -> JSONValue) async throws -> JSONValue {
        do {
            return try await op(nil)
        } catch FilesFailure.needsConfirm(let nonce, let summary, let asked) {
            guard asked == action, let n = Data(hex: nonce), n.count == 32 else { throw FilesFailure.host("the PC asked to confirm something else") }
            let key = try await confirmKey(id: id, reason: summary)
            let proof = ConfirmProof.proof(confirmKey: key, nonce: n, id: id, action: action, params: canonical)
            return try await op((nonce, proof.hexString))
        }
    }

    private func confirmKey(id: String, reason: String) async throws -> Data {
        if let keyOverride { return keyOverride }
        guard let gate, let pk = pairingKey() else { throw FilesFailure.host("this connection can't make the Face ID proof") }
        guard await gate.authenticate(reason: reason, requestId: id), let ctx = ConfirmAuthorizations.take(id) else {
            throw FilesFailure.host("Face ID didn't confirm. Nothing was changed.")
        }
        let key: Data? = await withCheckedContinuation { k in
            DispatchQueue.global(qos: .userInitiated).async {
                k.resume(returning: ConfirmKeyStore.load(pairingKey: pk, context: ctx, reason: reason))
            }
        }
        guard let key else { throw FilesFailure.host("couldn't read the Face ID key. Nothing was changed.") }
        return key
    }

    private func fail(_ error: Error) {
        notice = error.localizedDescription
        Haptics.error()
    }

    // MARK: Open (preview) and download to the phone

    /// Fetches the file into the preview cache and shows it (Quick Look, or
    /// the code view for text). Big text files: only the first part.
    func openFile(_ e: FileEntry) async {
        guard let client, let root, e.canOpen else {
            if e.isLocked { notice = "This holds sign-in keys or tokens, so the phone can't open it" }
            return
        }
        let url = dirs.previewURL(root: root.id, path: e.path)
        let limit: Int64? = e.kind.isTextual || e.kind == .other ? CodeView.previewBytes : nil
        busyOp = e.name
        defer { busyOp = nil }
        do {
            let known = dirs.previewRemote(url)
            let remote = try await client.download(root: root.id, path: e.path, to: url.appendingPathExtension("part"), known: known,
                                                   limit: limit, progress: { _, _ in })
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            try fm.moveItem(at: url.appendingPathExtension("part"), to: url)
            dirs.setPreviewRemote(url, remote)
            let partial = (limit ?? .max) < remote.size
            if partial || (e.kind == .other && Self.looksLikeText(url)) {
                preview = FilePreview(url: url, name: e.name, kind: .text, partial: partial)
            } else {
                preview = FilePreview(url: url, name: e.name, kind: e.kind)
            }
        } catch { fail(error) }
    }

    nonisolated static func looksLikeText(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url), let d = try? h.read(upToCount: 4096) else { return false }
        try? h.close()
        if d.isEmpty { return true }
        return !d.contains(0) && String(data: d, encoding: .utf8) != nil
    }

    /// Saves a copy in the app's "From PC" folder (Files app: On My iPhone >
    /// CWB Remote) and offers the share sheet when it's done.
    func download(_ e: FileEntry) {
        guard let root, !e.isDir, e.canOpen else { return }
        enqueue(Transfer(id: UUID().uuidString, kind: .download, name: e.name, root: root.id, path: e.path, total: e.size))
    }

    // MARK: Upload

    /// Copies `file` into the app's staging folder (so the transfer outlives a
    /// picker's temporary access and can resume) and queues it.
    @discardableResult
    func upload(file: URL, name: String? = nil, to dest: FilesClient.Destination, overwrite: Bool = false,
                session: (id: String, name: String)? = nil, newSession: Bool = false, move: Bool = false) -> Transfer? {
        let token = FilesWire.newToken()
        let fname = Outbox.safeName(name ?? file.lastPathComponent)
        do {
            try dirs.stage(file, token: token, name: fname, move: move)
        } catch {
            notice = "Couldn't read \(fname): \(error.localizedDescription)"
            return nil
        }
        var t = Transfer(id: token, kind: .upload, name: fname)
        t.total = dirs.stagedSize(token: token, name: fname)
        t.overwrite = overwrite
        switch dest {
        case .folder(let r, let p): t.root = r; t.path = p; t.dest = "folder"
        case .inbox(let s): t.dest = "inbox"; t.sessionName = s
        case .clipboard: t.dest = "clipboard"
        }
        t.sessionId = session?.id
        t.newSession = newSession
        enqueue(t)
        return t
    }

    /// Upload into the folder being browsed.
    func uploadHere(_ file: URL, name: String? = nil, move: Bool = false) {
        guard let root else { notice = "Pick a folder first"; return }
        upload(file: file, name: name, to: .folder(root: root.id, path: path), move: move)
    }

    /// Send to Claude: the file goes to the session's inbox folder on the PC,
    /// then the session is told where it is (or a new session starts with it).
    func sendToClaude(_ file: URL, name: String? = nil, session: AgentSession?, move: Bool = false) {
        if let s = session {
            upload(file: file, name: name, to: .inbox(session: s.name), session: (s.id, s.name), move: move)
        } else {
            upload(file: file, name: name, to: .inbox(session: nil), newSession: true, move: move)
        }
    }

    func retry(_ t: Transfer) {
        guard let i = transfers.firstIndex(where: { $0.id == t.id }) else { return }
        transfers[i].state = .queued
        transfers[i].error = nil
        save()
        kick()
    }

    func remove(_ t: Transfer) {
        transfers.removeAll { $0.id == t.id }
        if t.kind == .upload {
            dirs.unstage(token: t.id)
            if t.state != .done, let client { Task { _ = try? await client.call("uploadCancel", ["up": .string(t.id)], timeout: 10) } }
        } else if t.state != .done {
            try? FileManager.default.removeItem(at: dirs.partURL(t.id))
        }
        save()
    }

    func clearFinished() {
        for t in transfers where t.state == .done { remove(t) }
    }

    private func enqueue(_ t: Transfer) {
        transfers.insert(t, at: 0)
        save()
        kick()
    }

    private func save() { dirs.saveJobs(transfers) }

    private func update(_ id: String, _ change: (inout Transfer) -> Void) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[i])
    }

    /// Runs queued transfers one after another (each streams with its own
    /// window, so one at a time already fills the link).
    func kick() {
        guard runner == nil, available, client != nil else { return }
        runner = Task { [weak self] in
            var stalled = false
            while let self, let next = self.transfers.last(where: { $0.state == .queued }) {
                await self.run(next)
                // The channel dropped: try again shortly (while the PC is connected).
                if self.transfers.first(where: { $0.id == next.id })?.state == .waiting { stalled = true; break }
            }
            self?.runner = nil
            if stalled {
                try? await Task.sleep(for: .seconds(5))
                if self?.available == true { self?.resumeWaiting() }
            }
        }
    }

    /// Waits for the queue (tests).
    func drain() async { await runner?.value }

    var hasActive: Bool { transfers.contains { $0.isActive } }

    private func run(_ t: Transfer) async {
        guard let client else { return }
        update(t.id) { $0.state = .running; $0.error = nil }
        do {
            switch t.kind {
            case .download: try await runDownload(t, client)
            case .upload: try await runUpload(t, client)
            }
        } catch FilesFailure.needsConfirm {
            update(t.id) { $0.state = .failed; $0.error = "Needs Face ID" }
        } catch let e as FilesFailure where e == .notConnected || e == .timedOut {
            // Resumes on reconnect from where it stopped.
            update(t.id) { $0.state = .waiting; $0.error = e.localizedDescription }
            save()
            return
        } catch {
            update(t.id) { $0.state = .failed; $0.error = error.localizedDescription }
        }
        save()
    }

    func resumeWaiting() {
        for i in transfers.indices where transfers[i].state == .waiting { transfers[i].state = .queued }
        save()
        kick()
    }

    private func runDownload(_ t: Transfer, _ client: FilesClient) async throws {
        guard let root = t.root, let path = t.path else { return }
        let part = dirs.partURL(t.id)
        var lastSave = Date()
        let remote = try await client.download(root: root, path: path, to: part, known: t.remote, opened: { [weak self] r in
            self?.update(t.id) { $0.total = r.size; if $0.remote != r { $0.have = 0 }; $0.remote = r }
            self?.save()
        }, progress: { [weak self] have, total in
            self?.update(t.id) { $0.have = have; $0.total = total }
            if Date().timeIntervalSince(lastSave) > 2 { lastSave = Date(); self?.save() }
        })
        let dest = try dirs.keep(part, name: t.name)
        update(t.id) {
            $0.state = .done; $0.have = remote.size; $0.finalPath = dest.path
            $0.result = "Saved to From PC"
        }
        Haptics.success()
    }

    private func runUpload(_ t: Transfer, _ client: FilesClient) async throws {
        let file = dirs.stagedURL(token: t.id, name: t.name)
        let dest: FilesClient.Destination
        switch t.dest {
        case "inbox": dest = .inbox(session: t.sessionName)
        case "clipboard": dest = .clipboard
        default: dest = .folder(root: t.root ?? "", path: t.path ?? "")
        }
        var lastSave = Date()
        let (_, warning) = try await client.upload(file: file, name: t.name, token: t.id, to: dest) { [weak self] have, total in
            self?.update(t.id) { $0.have = have; $0.total = total }
            if Date().timeIntervalSince(lastSave) > 2 { lastSave = Date(); self?.save() }
        }
        let sha = try await FilesClient.sha256(of: file)
        let id = UUID().uuidString
        var r: JSONValue
        do {
            r = try await client.finishUpload(token: t.id, sha256: sha, overwrite: t.overwrite, id: id)
        } catch FilesFailure.needsConfirm(let nonce, let summary, let action) where t.overwrite {
            let canon = ["root": t.root ?? "", "path": [t.path ?? "", t.name].filter { !$0.isEmpty }.joined(separator: "/"), "up": t.id]
            r = try await confirmed(id: id, action: FilesWire.overwriteAction, canonical: canon) { proof in
                guard let proof else { throw FilesFailure.needsConfirm(nonce: nonce, summary: summary, action: action) }
                return try await client.finishUpload(token: t.id, sha256: sha, overwrite: true, id: id, proof: proof)
            }
        }
        dirs.unstage(token: t.id)
        let pcPath = r["wslPath"]?.string ?? r["path"]?.string
        update(t.id) {
            $0.state = .done; $0.have = $0.total; $0.finalPath = pcPath
            switch t.dest {
            case "clipboard": $0.result = "On the PC's clipboard"
            case "inbox": $0.result = "In the inbox folder"
            default: $0.result = r["replaced"]?.bool == true ? "Replaced on the PC" : "Saved as \(r["name"]?.string ?? t.name)"
            }
            if let warning { $0.result! += " · \(warning)" }
        }
        if t.dest == "inbox", let message = r["message"]?.string { tell(t.id, message) }
        if t.dest == "folder", let root = t.root, root == self.root?.id, (t.path ?? "") == path { await reload() }
        Haptics.success()
    }

    /// Types "Look at this file: <path>" into the session (the same safe path
    /// as a reply: never into a session waiting on a prompt), or starts a new
    /// session with it.
    func tell(_ transferId: String, _ message: String) {
        guard let t = transfers.first(where: { $0.id == transferId }), let store else { return }
        if t.newSession {
            store.send(.runAction(requestId: UUID().uuidString, actionId: "claude.new", params: ["prompt": .string(message)], confirm: false))
            update(transferId) { $0.result = "New Claude session started with it"; $0.pendingMessage = nil }
        } else if let sid = t.sessionId, let s = store.sessions.first(where: { $0.id == sid }) {
            if s.isWaiting {
                update(transferId) {
                    $0.result = "On the PC. \(s.name) is waiting on a prompt, so nothing was typed: answer it, then tap Tell"
                    $0.pendingMessage = message
                }
            } else {
                store.send(.reply(sessionId: sid, text: message))
                update(transferId) { $0.result = "Sent to \(s.name)"; $0.pendingMessage = nil }
            }
        } else {
            update(transferId) { $0.result = "On the PC. That session has closed"; $0.pendingMessage = message }
        }
        save()
    }

    /// A file already on the PC: tell a session where it is (no copy), or
    /// start a new session with it.
    func tellClaude(about e: FileEntry, session: AgentSession?) async {
        guard let client, let root, let store else { return }
        do {
            let r = try await client.call("locate", ["root": .string(root.id), "path": .string(e.path)])
            guard let message = r["message"]?.string else { throw FilesFailure.host("the PC gave no path") }
            if let s = session {
                guard !s.isWaiting else {
                    notice = "\(s.name) is waiting on a prompt. Answer it first, then send the file"
                    return
                }
                store.send(.reply(sessionId: s.id, text: message))
                notice = "Told \(s.name) about \(e.name)"
            } else {
                store.send(.runAction(requestId: UUID().uuidString, actionId: "claude.new", params: ["prompt": .string(message)], confirm: false))
                notice = "Starting a Claude session with \(e.name)"
            }
            Haptics.success()
        } catch { fail(error) }
    }

    // MARK: Clipboard and screenshots

    /// The phone's clipboard to the PC: a picture goes as an image, text as text.
    func sendClipboard(textFallback: () -> Void) {
        let pb = UIPasteboard.general
        if pb.hasImages, let img = pb.image, let png = img.pngData() {
            let tmp = dirs.temp.appendingPathComponent("clipboard.png")
            do {
                try png.write(to: tmp)
                upload(file: tmp, name: "clipboard.png", to: .clipboard, move: true)
                notice = "Sending the picture to the PC's clipboard"
            } catch { fail(error) }
        } else {
            textFallback()
        }
    }

    /// The PC's clipboard onto the phone's (text or a picture).
    func getClipboard() async {
        guard let client else { return }
        busyOp = "Clipboard"
        defer { busyOp = nil }
        do {
            let r = try await client.call("clipboardGet")
            if let text = r["text"]?.string {
                UIPasteboard.general.string = text
                notice = "Copied the PC's clipboard text"
            } else if r["image"]?.bool == true, let dl = r["dl"]?.string, let size = r["size"]?.double {
                let url = dirs.temp.appendingPathComponent("pc-clipboard.png")
                defer { try? FileManager.default.removeItem(at: url) }
                _ = try await client.pull(dl: dl, remote: .init(size: Int64(size), mtime: 0), to: url, known: nil) { _, _ in }
                _ = try? await client.call("close", ["dl": .string(dl)], timeout: 10)
                guard let img = UIImage(contentsOfFile: url.path) else { throw FilesFailure.host("the picture didn't open") }
                UIPasteboard.general.image = img
                notice = "Copied the PC's clipboard picture"
            } else {
                notice = "The PC's clipboard is empty"
            }
            Haptics.success()
        } catch { fail(error) }
    }

    /// One tap: the PC's whole screen, full resolution, into Photos.
    func screenshotToPhotos() async {
        guard let client else { notice = "The PC isn't connected"; return }
        busyOp = "Screenshot"
        defer { busyOp = nil }
        do {
            let r = try await client.call("screenshot", timeout: 30)
            guard let dl = r["dl"]?.string, let size = r["size"]?.double else { throw FilesFailure.host("no picture came back") }
            let url = dirs.temp.appendingPathComponent(r["name"]?.string.map(Outbox.safeName) ?? "PC screenshot.png")
            defer { try? FileManager.default.removeItem(at: url) }
            _ = try await client.pull(dl: dl, remote: .init(size: Int64(size), mtime: 0), to: url, known: nil) { _, _ in }
            _ = try? await client.call("close", ["dl": .string(dl)], timeout: 10)
            try await Self.saveToPhotos(url)
            notice = "PC screenshot saved to Photos"
            Haptics.success()
        } catch { fail(error) }
    }

    nonisolated static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw FilesFailure.host("Photos access is off. Turn on Settings > CWB Remote > Photos > Add Photos Only")
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
        }
    }

    #if DEBUG
    /// Made-up transfers in every state, for screenshots.
    func debugTransfers() {
        var a = Transfer(id: "d1", kind: .download, name: "installer.zip", root: "downloads", path: "installer.zip")
        a.total = 148_220_311; a.have = 61_003_776; a.state = .running
        var b = Transfer(id: "u1", kind: .upload, name: "IMG_2041.HEIC", dest: "inbox", sessionId: "s1", sessionName: "site")
        b.total = 3_480_112; b.have = b.total; b.state = .done; b.result = "Sent to site"
        var c = Transfer(id: "u2", kind: .upload, name: "wash-video.mov", root: "downloads", path: "")
        c.total = 912_004_118; c.have = 402_653_184; c.state = .waiting
        var d = Transfer(id: "d2", kind: .download, name: "quarterly-report.pdf", root: "downloads", path: "quarterly-report.pdf")
        d.total = 2_481_220; d.have = d.total; d.state = .done; d.result = "Saved to From PC"; d.finalPath = "/tmp/quarterly-report.pdf"
        transfers = [a, b, c, d]
    }
    #endif

    // MARK: Share Extension outbox

    /// Sends what the Share Extension left in the App Group (once connected).
    func processOutbox(_ outbox: Outbox? = Outbox.shared) {
        guard let outbox else { return }
        outbox.sweep()
        for item in outbox.pending() {
            let file = outbox.fileURL(item)
            switch item.target {
            case .pc:
                if let file {
                    upload(file: file, name: item.fileName, to: .folder(root: "downloads", path: ""), move: true)
                } else if let text = item.text {
                    sendTextAsFile(text, to: .folder(root: "downloads", path: ""), session: nil, newSession: false)
                }
            case .session(let id, let name):
                if let file {
                    upload(file: file, name: item.fileName, to: .inbox(session: name), session: (id, name), move: true)
                } else if let text = item.text {
                    sendText(text, sessionId: id, name: name)
                }
            case .newSession:
                if let file {
                    upload(file: file, name: item.fileName, to: .inbox(session: nil), newSession: true, move: true)
                } else if let text = item.text {
                    store?.send(.runAction(requestId: UUID().uuidString, actionId: "claude.new",
                                           params: ["prompt": .string(String(text.prefix(4000)))], confirm: false))
                }
            }
            outbox.remove(item)
        }
    }

    /// Short single-line text is typed into the session; anything longer
    /// goes as a .txt file in its inbox (one typed line can't hold it).
    func sendText(_ text: String, sessionId: String, name: String) {
        let oneLine = !text.contains(where: \.isNewline) && text.count <= 500
        if oneLine, let store, let s = store.sessions.first(where: { $0.id == sessionId }), !s.isWaiting {
            store.send(.reply(sessionId: sessionId, text: text))
            notice = "Sent to \(name)"
        } else {
            sendTextAsFile(text, to: .inbox(session: name), session: (sessionId, name), newSession: false)
        }
    }

    private func sendTextAsFile(_ text: String, to dest: FilesClient.Destination, session: (id: String, name: String)?, newSession: Bool) {
        let url = dirs.temp.appendingPathComponent("shared-text.txt")
        do {
            try Data(text.utf8).write(to: url)
            upload(file: url, name: "shared-text.txt", to: dest, session: session, newSession: newSession, move: true)
        } catch { fail(error) }
    }

    /// The sessions the Share Extension can offer.
    func saveSessionSnapshot(_ sessions: [AgentSession], outbox: Outbox? = Outbox.shared) {
        guard let outbox else { return }
        let claude = sessions.filter { $0.tool == .claude }
        outbox.saveSnapshot(SessionSnapshot(sessions: claude.map { .init(id: $0.id, name: $0.name, status: $0.status.rawValue) }, saved: Date()))
    }
}

/// The app's folders for transfers.
struct FilesDirs {
    let base: URL          // Application Support/Transfers
    let documents: URL     // Documents/From PC (shown in the Files app)
    let caches: URL        // Caches/Files (previews, thumbnails)
    let temp: URL

    static let standard: FilesDirs = {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return FilesDirs(base: support.appendingPathComponent("Transfers", isDirectory: true),
                         documents: docs.appendingPathComponent("From PC", isDirectory: true),
                         caches: caches.appendingPathComponent("Files", isDirectory: true),
                         temp: fm.temporaryDirectory.appendingPathComponent("files", isDirectory: true))
    }()

    init(base: URL, documents: URL, caches: URL, temp: URL) {
        self.base = base; self.documents = documents; self.caches = caches; self.temp = temp
        for d in [base, documents, caches, caches.appendingPathComponent("thumbs"), caches.appendingPathComponent("preview"), temp] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    private var fm: FileManager { .default }
    private var jobsURL: URL { base.appendingPathComponent("jobs.json") }

    func loadJobs() -> [Transfer] {
        (try? Data(contentsOf: jobsURL)).flatMap { try? JSONDecoder().decode([Transfer].self, from: $0) } ?? []
    }

    func saveJobs(_ jobs: [Transfer]) {
        try? JSONEncoder().encode(jobs).write(to: jobsURL, options: .atomic)
    }

    func stagedURL(token: String, name: String) -> URL {
        base.appendingPathComponent("up-" + token, isDirectory: true).appendingPathComponent(name)
    }

    func stage(_ file: URL, token: String, name: String, move: Bool) throws {
        let dest = stagedURL(token: token, name: name)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        if move { try fm.moveItem(at: file, to: dest) } else { try fm.copyItem(at: file, to: dest) }
    }

    func stagedSize(token: String, name: String) -> Int64 {
        ((try? fm.attributesOfItem(atPath: stagedURL(token: token, name: name).path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    func unstage(token: String) {
        try? fm.removeItem(at: base.appendingPathComponent("up-" + token, isDirectory: true))
    }

    func partURL(_ id: String) -> URL { base.appendingPathComponent("dl-" + id + ".part") }

    /// Moves a finished download into From PC, never over an existing file.
    func keep(_ part: URL, name: String) throws -> URL {
        let safe = Outbox.safeName(name)
        var dest = documents.appendingPathComponent(safe)
        var n = 2
        let stem = (safe as NSString).deletingPathExtension, ext = (safe as NSString).pathExtension
        while fm.fileExists(atPath: dest.path) {
            dest = documents.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            n += 1
        }
        try fm.moveItem(at: part, to: dest)
        return dest
    }

    func previewURL(root: String, path: String) -> URL {
        let dir = caches.appendingPathComponent("preview", isDirectory: true)
            .appendingPathComponent(String((root + "|" + path).stableHash, radix: 36), isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(Outbox.safeName((path as NSString).lastPathComponent))
    }

    func previewRemote(_ url: URL) -> FilesClient.Remote? {
        (try? Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent(".remote"))).flatMap { try? JSONDecoder().decode(FilesClient.Remote.self, from: $0) }
    }

    func setPreviewRemote(_ url: URL, _ r: FilesClient.Remote) {
        try? JSONEncoder().encode(r).write(to: url.deletingLastPathComponent().appendingPathComponent(".remote"))
    }

    private func thumbURL(_ key: String) -> URL {
        caches.appendingPathComponent("thumbs", isDirectory: true).appendingPathComponent(String(key.stableHash, radix: 36) + ".jpg")
    }

    func cachedThumb(_ key: String) -> UIImage? { UIImage(contentsOfFile: thumbURL(key).path) }
    func cacheThumb(_ key: String, _ data: Data) { try? data.write(to: thumbURL(key)) }
}

extension String {
    /// FNV-1a: the same across launches (Swift's hashValue is not).
    var stableHash: UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return h
    }
}
