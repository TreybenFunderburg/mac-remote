import Foundation

// Files (0x78-0x7F): the phone's side of host-win/Shared/FilesProtocol.cs.
// Requests are JSON {id, op, ...}; chunks are
// [u32 big-endian header length][header JSON][raw bytes]. Paths are a root id
// plus a relative "/"-separated path, never an absolute path.

enum FilesWire {
    /// What the host accepts per chunk.
    static let maxChunk = 1024 * 1024
    /// What the phone asks for / sends per chunk.
    static let piece = 512 * 1024
    /// Chunks in flight per transfer (reads outstanding, or upload bytes not yet acknowledged).
    static let window = 4

    static let deleteAction = "files.delete"
    static let overwriteAction = "files.overwrite"

    static func encodeChunk<H: Encodable>(_ header: H, _ data: Data) -> Data {
        let h = (try? JSONEncoder().encode(header)) ?? Data("{}".utf8)
        var out = Data(capacity: 4 + h.count + data.count)
        out.append(Data.from(u32: UInt32(h.count)))
        out.append(h)
        out.append(data)
        return out
    }

    /// (header JSON, data) or nil for a malformed chunk.
    static func decodeChunk(_ payload: Data) -> (header: Data, data: Data)? {
        guard payload.count >= 4 else { return nil }
        let len = Int(payload.u32(0))
        guard len > 0, len <= 4096, 4 + len <= payload.count else { return nil }
        let s = payload.startIndex
        return (payload.subdata(in: (s + 4)..<(s + 4 + len)), payload.subdata(in: (s + 4 + len)..<payload.endIndex))
    }

    static func newToken() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    static func request(_ body: [String: JSONValue]) -> Data {
        (try? JSONEncoder().encode(JSONValue.object(body))) ?? Data()
    }
}

struct UploadChunkHeader: Codable, Equatable { var up: String; var offset: Int64 }

struct DownloadChunkHeader: Decodable {
    var dl: String?
    var offset: Int64?
    var eof: Bool?
    var error: String?
}

struct UploadAck: Decodable {
    var up: String?
    var have: Int64?
    var error: String?
    /// Search progress shares the message type.
    var id: String?
    var op: String?
    var items: Lossy<FileEntryWire>?
}

struct FilesReply: Decodable {
    var id: String?
    var op: String?
    var ok: Bool
    var result: JSONValue?
    var error: String?
    var needsConfirm: Bool?
    var nonce: String?
    var summary: String?
    var action: String?

    enum CodingKeys: String, CodingKey { case id, op, ok, result, error, needsConfirm, nonce, summary, action }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.soft(.id); op = c.soft(.op); ok = c.soft(.ok, false); result = c.soft(.result); error = c.soft(.error)
        needsConfirm = c.soft(.needsConfirm); nonce = c.soft(.nonce); summary = c.soft(.summary); action = c.soft(.action)
    }
    init(id: String?, op: String?, ok: Bool, result: JSONValue? = nil, error: String? = nil) {
        self.id = id; self.op = op; self.ok = ok; self.result = result; self.error = error
    }
}

struct FileEntryWire: Decodable {
    var name: String
    var path: String?
    var dir: Bool
    var size: Int64
    var mtime: Int64
    var link: Bool
    var locked: Bool
    var hidden: Bool
    enum CodingKeys: String, CodingKey { case name, path, dir, size, mtime, link, locked, hidden }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        path = c.soft(.path); dir = c.soft(.dir, false); size = c.soft(.size, 0); mtime = c.soft(.mtime, 0)
        link = c.soft(.link, false); locked = c.soft(.locked, false); hidden = c.soft(.hidden, false)
    }
}

/// One folder the PC lets the phone browse.
struct FileRootItem: Identifiable, Hashable, Codable {
    var id: String
    var label: String
    /// "windows" or "wsl".
    var kind: String
    var wslPath: String?

    var symbol: String {
        switch id {
        case "downloads": return "arrow.down.circle"
        case "desktop": return "menubar.dock.rectangle"
        case "documents": return "doc.text"
        case "wsl-home": return "terminal"
        default: return kind == "wsl" ? "folder.badge.gearshape" : "folder"
        }
    }
}

struct FileEntry: Identifiable, Hashable {
    var name: String
    /// Relative path from the root (search results and the current folder's children).
    var path: String
    var isDir: Bool
    var size: Int64
    var modified: Date
    var isLink: Bool
    var isLocked: Bool
    var isHidden: Bool
    var id: String { path }

    init(name: String, path: String, isDir: Bool, size: Int64, modified: Date, isLink: Bool = false,
         isLocked: Bool = false, isHidden: Bool = false) {
        self.name = name; self.path = path; self.isDir = isDir; self.size = size; self.modified = modified
        self.isLink = isLink; self.isLocked = isLocked; self.isHidden = isHidden
    }

    init(_ w: FileEntryWire, parent: String) {
        let p = w.path ?? (parent.isEmpty ? w.name : parent + "/" + w.name)
        self.init(name: w.name, path: p, isDir: w.dir, size: w.size, modified: Date(timeIntervalSince1970: Double(w.mtime) / 1000),
                  isLink: w.link, isLocked: w.locked, isHidden: w.hidden)
    }

    var ext: String { (name as NSString).pathExtension.lowercased() }
    var kind: FileKind { isDir ? .folder : FileKind(ext: ext) }
    /// Opening it is pointless or refused.
    var canOpen: Bool { !isLocked && !isLink }
}

enum FileKind: String {
    case folder, image, pdf, code, text, video, audio, archive, other

    init(ext: String) {
        switch ext {
        case "jpg", "jpeg", "jpe", "png", "gif", "bmp", "tif", "tiff", "heic", "heif", "webp", "ico", "dng": self = .image
        case "pdf": self = .pdf
        case _ where CodeLanguage(ext: ext) != nil: self = .code
        case "txt", "log", "md", "markdown", "csv", "tsv", "ini", "cfg", "conf", "env", "rtf", "srt": self = .text
        case "mp4", "mov", "m4v", "avi", "mkv", "webm": self = .video
        case "mp3", "m4a", "wav", "aac", "flac", "ogg": self = .audio
        case "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz": self = .archive
        default: self = .other
        }
    }

    var symbol: String {
        switch self {
        case .folder: return "folder.fill"
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .text: return "doc.plaintext"
        case .video: return "film"
        case .audio: return "waveform"
        case .archive: return "archivebox"
        case .other: return "doc"
        }
    }

    /// Shown in the read-only code/text viewer rather than Quick Look.
    var isTextual: Bool { self == .code || self == .text }
}

enum FileSort: String, CaseIterable, Identifiable {
    case name, date, size, kind
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    /// Folders first, then by the key; name breaks ties.
    func sorted(_ list: [FileEntry], ascending: Bool = true) -> [FileEntry] {
        list.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            let byName = a.name.localizedStandardCompare(b.name)
            var order: ComparisonResult
            switch self {
            case .name: order = byName
            case .date: order = a.modified == b.modified ? byName : (a.modified > b.modified ? .orderedAscending : .orderedDescending)
            case .size: order = a.size == b.size ? byName : (a.size > b.size ? .orderedAscending : .orderedDescending)
            case .kind:
                let k = a.ext.compare(b.ext)
                order = k == .orderedSame ? byName : k
            }
            if !ascending { order = order == .orderedAscending ? .orderedDescending : (order == .orderedDescending ? .orderedAscending : .orderedSame) }
            return order == .orderedAscending
        }
    }
}

extension Int64 {
    /// "1.4 MB" style, for file rows and progress.
    var byteText: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}
