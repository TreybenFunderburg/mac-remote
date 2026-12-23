import Foundation

// Shared by the app and its Share Extension ("Send to PC" / "Send to Claude").
// The extension never connects to the PC and never sees the pairing key: it
// copies what was shared into the App Group's Outbox and stops. The app
// sends each item the next time it is open and connected, then deletes it.

enum AppGroup {
    /// "group." + the app's bundle ID (Info.plist CWBAppGroup, from the build
    /// setting CWB_APP_ID), the same in the app and the extension.
    static let id = Bundle.main.object(forInfoDictionaryKey: "CWBAppGroup") as? String ?? "group.com.cjmiller.macremote.client"

    /// The shared container, or nil when the App Group isn't provisioned.
    static var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }
}

/// Where a shared item goes.
enum OutboxTarget: Codable, Equatable, Hashable {
    /// The PC's Downloads folder.
    case pc
    /// A running Claude session: the file lands in its inbox folder and the
    /// session is told "Look at this file: <path>".
    case session(id: String, name: String)
    /// A new Claude session started with the file.
    case newSession

    var title: String {
        switch self {
        case .pc: return "PC Downloads"
        case .session(_, let name): return name
        case .newSession: return "New Claude session"
        }
    }
}

struct OutboxItem: Codable, Identifiable, Equatable {
    var id: String
    /// The file's name inside the item's folder (nil for a text-only item).
    var fileName: String?
    /// Shared text or a link, when no file came with it.
    var text: String?
    var target: OutboxTarget
    var created: Date
}

/// Running sessions the app last saw, so the extension can offer them.
struct SessionSnapshot: Codable, Equatable {
    struct Session: Codable, Equatable, Identifiable, Hashable {
        var id: String
        var name: String
        /// "waiting", "busy", "idle" ... (a waiting session gets the file but
        /// no typed message until it is answered).
        var status: String
    }
    var sessions: [Session]
    var saved: Date
}

/// A folder of items, one subfolder each: <id>/item.json plus the file.
struct Outbox {
    let base: URL

    init(base: URL) { self.base = base }

    /// The App Group's outbox, or nil when the group isn't there.
    static var shared: Outbox? { AppGroup.container.map { Outbox(base: $0.appendingPathComponent("Outbox", isDirectory: true)) } }

    private var fm: FileManager { .default }

    /// Copies `file` in (streamed by the file system, never read into memory).
    @discardableResult
    func add(file: URL?, name: String?, text: String?, target: OutboxTarget, now: Date = Date()) throws -> OutboxItem {
        let id = UUID().uuidString
        let dir = base.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var fileName: String?
        if let file {
            let n = Outbox.safeName(name ?? file.lastPathComponent)
            try fm.copyItem(at: file, to: dir.appendingPathComponent(n))
            fileName = n
        }
        let item = OutboxItem(id: id, fileName: fileName, text: fileName == nil ? text : nil, target: target, created: now)
        // item.json last: a folder without it is an unfinished copy and is skipped.
        try JSONEncoder().encode(item).write(to: dir.appendingPathComponent("item.json"), options: .atomic)
        return item
    }

    /// Finished items, oldest first.
    func pending() -> [OutboxItem] {
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        return dirs.compactMap { d in
            (try? Data(contentsOf: d.appendingPathComponent("item.json"))).flatMap { try? JSONDecoder().decode(OutboxItem.self, from: $0) }
        }.sorted { $0.created < $1.created }
    }

    func fileURL(_ item: OutboxItem) -> URL? {
        item.fileName.map { base.appendingPathComponent(item.id, isDirectory: true).appendingPathComponent($0) }
    }

    func remove(_ item: OutboxItem) {
        try? fm.removeItem(at: base.appendingPathComponent(item.id, isDirectory: true))
    }

    /// Unfinished copies older than a day (the extension was killed mid-copy).
    func sweep(now: Date = Date()) {
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for d in dirs where !fm.fileExists(atPath: d.appendingPathComponent("item.json").path) {
            let made = (try? d.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
            if now.timeIntervalSince(made) > 86_400 { try? fm.removeItem(at: d) }
        }
    }

    // MARK: Sessions snapshot

    var snapshotURL: URL { base.deletingLastPathComponent().appendingPathComponent("sessions.json") }

    func saveSnapshot(_ s: SessionSnapshot) {
        try? fm.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(s).write(to: snapshotURL, options: .atomic)
    }

    func loadSnapshot() -> SessionSnapshot? {
        (try? Data(contentsOf: snapshotURL)).flatMap { try? JSONDecoder().decode(SessionSnapshot.self, from: $0) }
    }

    /// A file name safe on the phone and the PC: no folders, no control
    /// characters, never empty or a dot name. The PC checks it again.
    static func safeName(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
        s = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !":*?\"<>|".unicodeScalars.contains($0) })
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if s.isEmpty { s = "file" }
        if s.utf8.count > 200 {
            let ext = (s as NSString).pathExtension
            let stem = String((s as NSString).deletingPathExtension.prefix(150))
            s = ext.isEmpty ? stem : stem + "." + ext
        }
        return s
    }
}
