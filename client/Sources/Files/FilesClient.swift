import CryptoKit
import Foundation

/// Where Files messages go: the transfer channel to the PC, or a fake host
/// (tests and DEBUG screenshots).
@MainActor
protocol FilesTransport: AnyObject {
    var onMessage: ((UInt8, Data) -> Void)? { get set }
    /// Connects if needed; throws if the PC can't be reached.
    func ensureReady() async throws
    func send(_ type: UInt8, _ payload: Data)
}

enum FilesFailure: LocalizedError, Equatable {
    /// The host's own words ("not found", "links are not followed" ...).
    case host(String)
    /// The host wants Face ID first.
    case needsConfirm(nonce: String, summary: String, action: String)
    case notConnected
    case cancelled
    case timedOut

    var errorDescription: String? {
        switch self {
        case .host(let s): return s.prefix(1).uppercased() + s.dropFirst()
        case .needsConfirm(_, let summary, _): return summary
        case .notConnected: return "The PC isn't connected"
        case .cancelled: return "Cancelled"
        case .timedOut: return "The PC didn't answer"
        }
    }
}

/// The request/reply layer and the two streaming loops (download pull,
/// upload push) on top of a transport. Never holds a whole file: downloads
/// are written piece by piece at their offsets, uploads read piece by piece.
/// Both resume: a download from its partial file (if the PC's copy is
/// unchanged), an upload from what the PC says it already stored.
@MainActor
final class FilesClient {
    let transport: FilesTransport
    private var replies: [String: CheckedContinuation<FilesReply, Error>] = [:]
    private var searchItems: [String: ([FileEntryWire]) -> Void] = [:]
    private var chunkSinks: [String: (DownloadChunkHeader, Data) -> Void] = [:]
    private var ackSinks: [String: (UploadAck) -> Void] = [:]
    /// Marks the fake chunk/ack connectionLost sends to stop a loop.
    static let lost = "\u{0}connection lost"
    /// Seconds a request may wait for its reply (search has none).
    var timeout: TimeInterval = 60

    init(transport: FilesTransport) {
        self.transport = transport
        transport.onMessage = { [weak self] t, p in self?.ingest(t, p) }
    }

    // MARK: Incoming

    func ingest(_ type: UInt8, _ payload: Data) {
        switch type {
        case MessageType.filesReply.rawValue:
            guard let r = try? JSONDecoder().decode(FilesReply.self, from: payload), let id = r.id,
                  let k = replies.removeValue(forKey: id) else { return }
            k.resume(returning: r)
        case MessageType.filesData.rawValue:
            guard let (h, data) = FilesWire.decodeChunk(payload),
                  let header = try? JSONDecoder().decode(DownloadChunkHeader.self, from: h), let dl = header.dl else { return }
            chunkSinks[dl]?(header, data)
        case MessageType.filesProgress.rawValue:
            guard let a = try? JSONDecoder().decode(UploadAck.self, from: payload) else { return }
            if let id = a.id, a.op == "search" { searchItems[id]?(a.items?.items ?? []); return }
            if let up = a.up { ackSinks[up]?(a) }
        default:
            break
        }
    }

    /// The connection dropped: everything waiting fails, so callers can resume.
    func connectionLost() {
        let waiting = replies
        replies = [:]
        for (_, k) in waiting { k.resume(throwing: FilesFailure.notConnected) }
        for (_, sink) in chunkSinks { sink(DownloadChunkHeader(dl: nil, offset: nil, eof: nil, error: Self.lost), Data()) }
        for (_, sink) in ackSinks { sink(UploadAck(up: nil, have: nil, error: Self.lost)) }
    }

    // MARK: Requests

    /// Sends {id, op, ...} and waits for the reply. A needsConfirm reply
    /// throws `.needsConfirm`; a refusal throws `.host(message)`.
    @discardableResult
    func call(_ op: String, _ params: [String: JSONValue] = [:], id: String = UUID().uuidString,
              timeout: TimeInterval? = nil) async throws -> JSONValue {
        try await transport.ensureReady()
        var body = params
        body["id"] = .string(id)
        body["op"] = .string(op)
        let limit = timeout ?? self.timeout
        let reply: FilesReply = try await withCheckedThrowingContinuation { k in
            replies[id] = k
            transport.send(MessageType.filesRequest.rawValue, FilesWire.request(body))
            if limit > 0 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(limit))
                    self?.replies.removeValue(forKey: id)?.resume(throwing: FilesFailure.timedOut)
                }
            }
        }
        if reply.needsConfirm == true, let nonce = reply.nonce {
            throw FilesFailure.needsConfirm(nonce: nonce, summary: reply.summary ?? op, action: reply.action ?? op)
        }
        guard reply.ok else { throw FilesFailure.host(reply.error ?? "refused") }
        return reply.result ?? .null
    }

    /// Search: matches arrive in batches through `items` until the reply.
    func search(root: String, path: String, query: String, all: Bool = false, id: String,
                items: @escaping ([FileEntry]) -> Void) async throws -> Int {
        searchItems[id] = { batch in items(batch.map { FileEntry($0, parent: path) }) }
        defer { searchItems[id] = nil }
        let r = try await call("search", ["root": .string(root), "path": .string(path), "query": .string(query), "all": .bool(all)],
                               id: id, timeout: 0)
        return r["count"]?.int ?? 0
    }

    // MARK: Download

    struct Remote: Equatable, Codable {
        var size: Int64
        var mtime: Int64
    }

    /// Downloads root/path into `part`, resuming from its current length if
    /// `known` matches the PC's size and mtime (else from 0). Returns the
    /// remote's size and mtime; `part` then holds the whole file.
    /// `limit`: stop after this many bytes (previews of big text files).
    func download(root: String, path: String, to part: URL, known: Remote?, limit: Int64? = nil,
                  opened: ((Remote) -> Void)? = nil, progress: @escaping (Int64, Int64) -> Void) async throws -> Remote {
        let r = try await call("download", ["root": .string(root), "path": .string(path)])
        guard let dl = r["dl"]?.string, let size = r["size"]?.double.map({ Int64($0) }) else { throw FilesFailure.host("bad download reply") }
        let remote = Remote(size: size, mtime: Int64(r["mtime"]?.double ?? 0))
        opened?(remote)
        defer { Task { try? await self.call("close", ["dl": .string(dl)], timeout: 10) } }
        return try await pull(dl: dl, remote: remote, to: part, known: known, limit: limit, progress: progress)
    }

    /// The pull loop for an open download id (screenshots and clipboard
    /// pictures arrive as one too).
    func pull(dl: String, remote: Remote, to part: URL, known: Remote?, limit: Int64? = nil,
              progress: @escaping (Int64, Int64) -> Void) async throws -> Remote {
        let fm = FileManager.default
        if !fm.fileExists(atPath: part.path) || known != remote { fm.createFile(atPath: part.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        var have = Int64((try? fm.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value ?? 0)
        if have > remote.size { try handle.truncate(atOffset: 0); have = 0 }
        let end = min(remote.size, limit ?? remote.size)
        progress(have, remote.size)
        if have >= end { return remote }

        var next = have
        var outstanding = 0
        var failure: Error?
        var finished = false
        var waiter: CheckedContinuation<Void, Never>?
        func wake() { let w = waiter; waiter = nil; w?.resume() }
        func ask() {
            while outstanding < FilesWire.window && next < end {
                let n = min(Int64(FilesWire.piece), end - next)
                transport.send(MessageType.filesRead.rawValue, FilesWire.request(
                    ["dl": .string(dl), "offset": .number(Double(next)), "length": .number(Double(n))]))
                next += n
                outstanding += 1
            }
        }
        chunkSinks[dl] = { header, data in
            if let e = header.error { failure = e == Self.lost ? FilesFailure.notConnected : FilesFailure.host(e); wake(); return }
            guard let off = header.offset else { return }
            outstanding -= 1
            do {
                try handle.seek(toOffset: UInt64(off))
                try handle.write(contentsOf: data)
            } catch { failure = error; wake(); return }
            // Pieces come back in the order asked; `have` is the contiguous prefix.
            if off == have { have += Int64(data.count) }
            progress(have, remote.size)
            if have >= end || (header.eof == true && have >= remote.size) { finished = true; wake(); return }
            if data.isEmpty && header.eof != true { failure = FilesFailure.host("the PC sent an empty piece"); wake(); return }
            ask()
        }
        defer { chunkSinks[dl] = nil }
        ask()
        while !finished && failure == nil {
            if Task.isCancelled { throw FilesFailure.cancelled }
            await withCheckedContinuation { k in
                if finished || failure != nil { k.resume() } else { waiter = k }
            }
        }
        if let failure { throw failure }
        try handle.synchronize()
        return remote
    }

    // MARK: Upload

    enum Destination: Equatable {
        case folder(root: String, path: String)
        /// Send to Claude: the PC picks the session's inbox folder.
        case inbox(session: String?)
        case clipboard

        var params: [String: JSONValue] {
            switch self {
            case .folder(let root, let path): return ["dest": .string("folder"), "root": .string(root), "path": .string(path)]
            case .inbox(let s): return s.map { ["dest": .string("inbox"), "session": .string($0)] } ?? ["dest": .string("inbox")]
            case .clipboard: return ["dest": .string("clipboard")]
            }
        }
    }

    /// Streams `file` to the PC under `token` (stable across retries, so a
    /// new attempt resumes where the PC's staged copy ends). Returns when the
    /// PC holds every byte; call `finishUpload` next.
    func upload(file: URL, name: String, token: String, to dest: Destination,
                progress: @escaping (Int64, Int64) -> Void) async throws -> (have: Int64, warning: String?) {
        let size = Int64((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0)
        var params = dest.params
        params["up"] = .string(token)
        params["name"] = .string(name)
        params["size"] = .number(Double(size))
        let begin = try await call("uploadBegin", params)
        var acked = Int64(begin["have"]?.double ?? 0)
        let warning = begin["warning"]?.string
        progress(acked, size)
        if acked >= size { return (acked, warning) }

        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var sent = acked
        var resync: Int64 = -1
        var failure: Error?
        var waiter: CheckedContinuation<Void, Never>?
        func wake() { let w = waiter; waiter = nil; w?.resume() }
        func push() {
            while sent < size && sent - acked < Int64(FilesWire.window * FilesWire.piece) {
                let n = Int(min(Int64(FilesWire.piece), size - sent))
                do {
                    try reader.seek(toOffset: UInt64(sent))
                    guard let data = try reader.read(upToCount: n), data.count == n else { throw FilesFailure.host("the file on the phone changed") }
                    transport.send(MessageType.filesUpload.rawValue, FilesWire.encodeChunk(UploadChunkHeader(up: token, offset: sent), data))
                    sent += Int64(n)
                } catch { failure = error; wake(); return }
            }
        }
        ackSinks[token] = { ack in
            if let have = ack.have {
                if ack.error == "out of order" {
                    // Resend from where the PC is, once: the other chunks already
                    // in flight come back "out of order" with the same `have`.
                    guard have != resync else { return }
                    resync = have
                    acked = have
                    sent = have
                } else {
                    acked = max(acked, have)
                }
                progress(acked, size)
            }
            if let e = ack.error, e != "out of order" { failure = e == Self.lost ? FilesFailure.notConnected : FilesFailure.host(e); wake(); return }
            if acked >= size { wake(); return }
            push()
        }
        defer { ackSinks[token] = nil }
        push()
        while acked < size && failure == nil {
            if Task.isCancelled { throw FilesFailure.cancelled }
            await withCheckedContinuation { k in
                if acked >= size || failure != nil { k.resume() } else { waiter = k }
            }
        }
        if let failure { throw failure }
        return (acked, warning)
    }

    /// Checks the PC's copy against the phone's SHA-256 and puts it in place.
    /// `overwrite` replaces a same-named file (the PC asks for Face ID first:
    /// `.needsConfirm`, then call again with `proof`).
    func finishUpload(token: String, sha256: String?, overwrite: Bool = false, id: String = UUID().uuidString,
                      proof: (nonce: String, proof: String)? = nil) async throws -> JSONValue {
        var p: [String: JSONValue] = ["up": .string(token)]
        if let sha256 { p["sha256"] = .string(sha256) }
        if overwrite { p["overwrite"] = .bool(true) }
        if let proof { p["nonce"] = .string(proof.nonce); p["proof"] = .string(proof.proof) }
        return try await call("uploadFinish", p, id: id, timeout: 600)
    }

    /// SHA-256 of a file, read 1 MiB at a time off the main thread.
    nonisolated static func sha256(of url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            var hasher = SHA256()
            while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { hasher.update(data: d) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}
