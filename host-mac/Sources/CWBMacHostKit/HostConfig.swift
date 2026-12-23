import Foundation

/// Where the host keeps its files. Everything is under the user's own
/// Library, never inside the app bundle (re-signing would break it).
public struct HostPaths {
    public var support: URL
    public var logs: URL

    public static var standard: HostPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return HostPaths(support: home.appendingPathComponent("Library/Application Support/CWBRemoteHost"),
                         logs: home.appendingPathComponent("Library/Logs/CWBRemoteHost"))
    }

    public init(support: URL, logs: URL) {
        self.support = support
        self.logs = logs
    }

    var config: URL { support.appendingPathComponent("config.json") }
    var launch: URL { support.appendingPathComponent("launch") }

    /// Creates a folder only this user can open.
    static func makePrivateDir(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

/// config.json: what the phone may name. Folders and apps are picked by id
/// from these lists; the phone never sends a path or a command.
public struct HostConfig: Codable, Equatable {
    public struct Dir: Codable, Equatable { public var id: String; public var label: String; public var path: String }
    public struct App: Codable, Equatable { public var id: String; public var label: String; public var bundle: String }
    public struct ClaudeRoot: Codable, Equatable { public var label: String; public var dir: String }

    public var port: UInt16 = 7788
    /// Frame-rate ceiling: the Mac is shared with other jobs.
    public var maxFps: Int = 30
    /// Frame rate after `idleAfterSeconds` without input from the phone.
    public var idleFps: Int = 8
    public var idleAfterSeconds: Double = 20
    public var maxBitrate: Int = 8_000_000
    public var dirs: [Dir] = [Dir(id: "home", label: "Home", path: "~"),
                              Dir(id: "developer", label: "Developer", path: "~/Developer")]
    public var apps: [App] = [App(id: "terminal", label: "Terminal", bundle: "com.apple.Terminal"),
                              App(id: "safari", label: "Safari", bundle: "com.apple.Safari"),
                              App(id: "xcode", label: "Xcode", bundle: "com.apple.dt.Xcode"),
                              App(id: "settings", label: "System Settings", bundle: "com.apple.systempreferences"),
                              App(id: "activity", label: "Activity Monitor", bundle: "com.apple.ActivityMonitor")]
    public var claudeRoots: [ClaudeRoot] = [ClaudeRoot(label: "Claude 1", dir: "~/.claude")]
    public var quickGrid: [String] = ["mac.lock", "mac.displaySleep", "term.open", "claude.new", "clip.pull", "mac.restart"]

    public init() {}

    enum CodingKeys: String, CodingKey {
        case port, maxFps, idleFps, idleAfterSeconds, maxBitrate, dirs, apps, claudeRoots, quickGrid
    }

    /// Missing keys keep their defaults, so an older config file still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HostConfig()
        port = c.soft(.port, d.port)
        maxFps = min(max(c.soft(.maxFps, d.maxFps), 5), 60)
        idleFps = min(max(c.soft(.idleFps, d.idleFps), 1), 30)
        idleAfterSeconds = max(c.soft(.idleAfterSeconds, d.idleAfterSeconds), 5)
        maxBitrate = min(max(c.soft(.maxBitrate, d.maxBitrate), 500_000), 40_000_000)
        dirs = c.soft(.dirs, d.dirs).filter { HostConfig.validId($0.id) }
        apps = c.soft(.apps, d.apps).filter { HostConfig.validId($0.id) }
        claudeRoots = c.soft(.claudeRoots, d.claudeRoots)
        quickGrid = c.soft(.quickGrid, d.quickGrid)
    }

    static func validId(_ s: String) -> Bool {
        (1...32).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    public static func load(_ paths: HostPaths) -> HostConfig {
        if let data = try? Data(contentsOf: paths.config),
           let cfg = try? JSONDecoder().decode(HostConfig.self, from: data) {
            return cfg
        }
        let cfg = HostConfig()
        if !FileManager.default.fileExists(atPath: paths.config.path) {
            try? HostPaths.makePrivateDir(paths.support)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(cfg) { try? data.write(to: paths.config, options: .atomic) }
        }
        return cfg
    }

    // MARK: Path safety

    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    static func expand(_ p: String) -> String {
        p == "~" ? home : (p.hasPrefix("~/") ? home + String(p.dropFirst(1)) : p)
    }

    /// The real folder for a configured id: it must exist, be a folder, and
    /// resolve (symlinks followed by realpath) to a place inside the home
    /// folder. nil otherwise.
    func resolveDir(id: String) -> String? {
        guard let d = dirs.first(where: { $0.id == id }) else { return nil }
        return HostConfig.safeRealDir(HostConfig.expand(d.path))
    }

    static func safeRealDir(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        let r = String(cString: real)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: r, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard let homeReal = realpath(home, nil) else { return nil }
        defer { free(homeReal) }
        let h = String(cString: homeReal)
        return (r == h || r.hasPrefix(h + "/")) ? r : nil
    }

    /// Folders that exist now (the catalog lists only these).
    var availableDirs: [Dir] { dirs.filter { resolveDir(id: $0.id) != nil } }
}

/// Plain log lines to stdout (the LaunchAgent sends them to a file).
/// Never pass keys, proofs, pasted text or prompts here.
public enum HostLog {
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let lock = NSLock()
    public static var enabled = true

    public static func info(_ message: String) {
        guard enabled else { return }
        lock.lock(); defer { lock.unlock() }
        print("[\(stamp.string(from: Date()))] \(message)")
    }
}
