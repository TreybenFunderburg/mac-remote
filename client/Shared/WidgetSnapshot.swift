import Foundation

/// What the widgets, Lock Screen gauges, controls and "What's waiting" show:
/// written by the app into the App Group whenever its view of the PC
/// changes, read by the widget extension. Only short display strings, never
/// a pairing key, a session's id or a full prompt.
struct WidgetSnapshot: Codable, Equatable {
    struct Wait: Codable, Equatable {
        /// Session name ("api-refactor").
        var name: String
        /// "Wants to run npm test" / "Asked a question".
        var summary: String
        var since: Date?
    }

    struct Usage: Codable, Equatable {
        /// The app's own label ("Claude 3", or the user's rename).
        var label: String
        /// 0-100 (more when maxed) of the busiest window.
        var pct: Double
        /// That window's name ("5 hours", "Week").
        var window: String
        var resetsAt: Date?
        var active: Bool
    }

    struct Disk: Codable, Equatable {
        var label: String
        var freeGiB: Double
        var totalGiB: Double
    }

    struct Routine: Codable, Equatable {
        var label: String
        var done: Int
        var total: Int
        /// running, done, partial, failed, cancelled
        var state: String
    }

    static let currentVersion = 1
    static let key = "cwbWidgetSnapshot.v1"
    static let maxWaits = 3, maxAccounts = 4, maxDisks = 3

    var version: Int = WidgetSnapshot.currentVersion
    var updatedAt: Date
    /// The app was connected to the PC when it wrote this.
    var connected: Bool
    /// "awake", "locked", "secure", "signedOut".
    var desktop: String?
    var waitingCount: Int
    var busyCount: Int
    var sessionCount: Int
    /// Oldest wait first, at most three.
    var waits: [Wait]
    /// The active Claude account (else the busiest signed-in one).
    var top: Usage?
    var accounts: [Usage]
    var disks: [Disk]
    var diskFloorGiB: Double
    /// WSL memory mode: true = game, false = night, nil = unknown.
    var gameMode: Bool?
    /// A routine running (or just finished) on the PC.
    var routine: Routine?

    /// The disk with the least room.
    var tightestDisk: Disk? { disks.min { $0.freeGiB < $1.freeGiB } }
    var diskLow: Bool { (tightestDisk?.freeGiB ?? .infinity) < diskFloorGiB }

    /// Older than 15 minutes: the widget says when it was last seen.
    func isStale(now: Date = Date()) -> Bool { now.timeIntervalSince(updatedAt) > 15 * 60 }

    /// Caps every list and string, so the App Group entry stays small.
    func clipped() -> WidgetSnapshot {
        var s = self
        func cut(_ t: String, _ n: Int) -> String { t.count > n ? String(t.prefix(n - 1)) + "…" : t }
        s.waits = waits.prefix(Self.maxWaits).map { Wait(name: cut($0.name, 40), summary: cut($0.summary, 80), since: $0.since) }
        s.accounts = accounts.prefix(Self.maxAccounts).map { var u = $0; u.label = cut(u.label, 32); u.window = cut(u.window, 16); return u }
        if var t = top { t.label = cut(t.label, 32); t.window = cut(t.window, 16); s.top = t }
        s.disks = Array(disks.prefix(Self.maxDisks)).map { var d = $0; d.label = cut(d.label, 12); return d }
        if var r = routine { r.label = cut(r.label, 32); s.routine = r }
        s.waitingCount = max(0, waitingCount)
        return s
    }

    // MARK: Encoding

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    func encoded() -> Data { (try? Self.encoder.encode(clipped())) ?? Data() }

    /// Nil for junk or another version (a newer app wrote it: show nothing
    /// rather than guess).
    static func decode(_ data: Data) -> WidgetSnapshot? {
        guard let s = try? decoder.decode(WidgetSnapshot.self, from: data), s.version == currentVersion else { return nil }
        return s
    }

    func save(to defaults: UserDefaults = WidgetGroup.store) { defaults.set(encoded(), forKey: Self.key) }

    static func load(from defaults: UserDefaults = WidgetGroup.store) -> WidgetSnapshot? {
        defaults.data(forKey: key).flatMap(decode)
    }

    // MARK: Words

    /// What Siri says for "What's waiting".
    static func spoken(_ s: WidgetSnapshot?, now: Date = Date()) -> String {
        guard let s else { return "I don't have the PC's sessions yet. Open CWB Remote once while it's connected." }
        let age = ageWords(now.timeIntervalSince(s.updatedAt))
        let tail = s.connected && !s.isStale(now: now) ? "" : " That was \(age) ago."
        guard s.waitingCount > 0 else { return "Nothing is waiting." + tail }
        let names = s.waits.map { "\($0.name) \($0.summary.prefix(1).lowercased() + $0.summary.dropFirst())" }
        let head = s.waitingCount == 1 ? "1 session is waiting" : "\(s.waitingCount) sessions are waiting"
        let more = s.waitingCount > s.waits.count ? ", and \(s.waitingCount - s.waits.count) more" : ""
        return head + (names.isEmpty ? "." : ": " + names.joined(separator: "; ") + more + ".") + tail
    }

    /// "4 minutes", "2 hours", "3 days".
    static func ageWords(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        func unit(_ n: Int, _ w: String) -> String { "\(n) \(w)\(n == 1 ? "" : "s")" }
        if s < 90 { return "a minute" }
        if s < 3600 { return unit(s / 60, "minute") }
        if s < 86400 { return unit(s / 3600, "hour") }
        return unit(s / 86400, "day")
    }

    /// Made-up data for the widget gallery, previews and placeholders.
    static let sample = WidgetSnapshot(
        updatedAt: Date(), connected: true, desktop: "awake", waitingCount: 2, busyCount: 4, sessionCount: 7,
        waits: [Wait(name: "api-refactor", summary: "Wants to run npm test -- billing", since: Date().addingTimeInterval(-240)),
                Wait(name: "ios-build", summary: "Asked a question", since: Date().addingTimeInterval(-720))],
        top: Usage(label: "Claude 2", pct: 61, window: "Week", resetsAt: Date().addingTimeInterval(2 * 86400), active: true),
        accounts: [Usage(label: "Claude 2", pct: 61, window: "Week", resetsAt: nil, active: true),
                   Usage(label: "Claude 6", pct: 5, window: "Week", resetsAt: nil, active: false)],
        disks: [Disk(label: "Linux", freeGiB: 112, totalGiB: 1000), Disk(label: "M:", freeGiB: 38, totalGiB: 1863)],
        diskFloorGiB: 25, gameMode: false, routine: nil)
}
