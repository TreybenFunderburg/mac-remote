import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Runs a fixed program with fixed arguments (never through a shell) and a
/// time limit (macOS has no `timeout`).
enum SystemCommand {
    struct Output { var status: Int32; var stdout: String; var stderr: String }

    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 10, cwd: String? = nil) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // Read while it runs so a full pipe can't block it.
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        DispatchQueue.global(qos: .utility).async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning {
            p.terminate()
            usleep(200_000)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        _ = group.wait(timeout: .now() + 2)
        return Output(status: p.terminationStatus, stdout: String(decoding: outData, as: UTF8.self),
                      stderr: String(decoding: errData, as: UTF8.self))
    }
}

/// The Mac-side effects of the quick actions. `dry` logs instead of acting
/// (tests and --dry-actions).
final class MacSystem {
    let paths: HostPaths
    var dry: Bool

    init(paths: HostPaths, dry: Bool) {
        self.paths = paths
        self.dry = dry
    }

    // MARK: Power

    /// Locks the screen now: the login framework's SACLockScreenImmediate
    /// (what the menu-bar Lock Screen uses), else Control+Command+Q.
    func lockScreen() -> String {
        if dry { return "dry-run: lock" }
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(handle, "SACLockScreenImmediate") {
            typealias Fn = @convention(c) () -> Int32
            let rc = unsafeBitCast(sym, to: Fn.self)()
            if rc == 0 { return "locked" }
        }
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: down)   // Q
            e?.flags = [.maskCommand, .maskControl]
            e?.post(tap: .cghidEventTap)
        }
        return "locked (shortcut)"
    }

    func displaySleep() throws -> String {
        if dry { return "dry-run: pmset displaysleepnow" }
        guard let r = SystemCommand.run("/usr/bin/pmset", ["displaysleepnow"], timeout: 10), r.status == 0 else {
            throw ActionError.failed("pmset did not put the display to sleep")
        }
        return "display asleep"
    }

    /// Asks macOS to restart, the same request as Apple menu > Restart
    /// without the dialog. Apps with unsaved work may still hold it up.
    func restart() throws -> String {
        if dry { return "dry-run: restart" }
        guard let r = SystemCommand.run("/usr/bin/osascript", ["-e", "tell application \"loginwindow\" to «event aevtrrst»"],
                                        timeout: 15), r.status == 0 else {
            throw ActionError.failed("macOS refused the restart request")
        }
        return "restarting"
    }

    // MARK: Clipboard

    func clipboardText() -> String {
        var s = ""
        DispatchQueue.main.sync { s = NSPasteboard.general.string(forType: .string) ?? "" }
        return s
    }

    func setClipboard(_ text: String) {
        if dry { return }
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    // MARK: Apps and terminals

    func openApp(bundle: String) throws -> String {
        if dry { return "dry-run: open -b \(bundle)" }
        guard let r = SystemCommand.run("/usr/bin/open", ["-b", bundle], timeout: 15), r.status == 0 else {
            throw ActionError.failed("couldn't open that app")
        }
        return "opened"
    }

    static let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"]
    static var tmuxPath: String? { tmuxCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

    static var claudePath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Opens a new Terminal window running `script` (zsh). The script goes in
    /// a 0700 folder as a one-use .command file that deletes itself; Terminal
    /// opens .command files without any Automation permission.
    func openTerminal(script: String, tag: String) throws -> String {
        if dry { return "dry-run: terminal \(tag)" }
        try HostPaths.makePrivateDir(paths.launch)
        // Old ones that never ran (Terminal closed first).
        if let old = try? FileManager.default.contentsOfDirectory(at: paths.launch, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for f in old where f.pathExtension == "command" {
                let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if Date().timeIntervalSince(m) > 600 { try? FileManager.default.removeItem(at: f) }
            }
        }
        let file = paths.launch.appendingPathComponent("\(tag)-\(UUID().uuidString.prefix(8)).command")
        let body = "#!/bin/zsh -l\nrm -f -- \"$0\"\n\(script)\n"
        try PairingStore.writePrivate(Data(body.utf8), to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        guard let r = SystemCommand.run("/usr/bin/open", ["-a", "Terminal", file.path], timeout: 15), r.status == 0 else {
            try? FileManager.default.removeItem(at: file)
            throw ActionError.failed("Terminal didn't open")
        }
        return "opened"
    }

    func activateTerminal() throws {
        if dry { return }
        _ = SystemCommand.run("/usr/bin/open", ["-a", "Terminal"], timeout: 10)
    }

    /// Single-quoted for zsh: the only special character inside is ' itself.
    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: State

    static var screenLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? ((d["CGSSessionScreenIsLocked"] as? Int) == 1)
    }

    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }
}

enum ActionError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { if case .failed(let s) = self { return s }; return "failed" }
}
