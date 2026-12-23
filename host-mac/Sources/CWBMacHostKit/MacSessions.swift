import Foundation
import Darwin

/// Claude sessions on this Mac: a Swift port of the WSL helper's session
/// verbs (host-win/wsl/cwb-remote: sessions.list, session.answer,
/// session.type, session.tail, session.stop), for macOS.
///
/// Claude Code writes one record per live session to <root>/sessions/*.json.
/// A record counts only while its pid is alive, owned by this user and is a
/// Claude process. Records carry a peerToken next to *.key files: the token
/// is dropped here, *.key files are never opened, and credentials or token
/// files are never read.
final class MacSessions {
    struct Root { var label: String; var path: String }

    struct Live {
        var label: String
        var root: String
        var rec: [String: Any]
        var pid: Int32 { Int32(truncatingIfNeeded: rec["pid"] as? Int ?? 0) }
        var procStart: String { MacSessions.procStartString(rec["procStart"]) }
        var ref: String { "\(pid):\(procStart)" }
        var sessionId: String { rec["sessionId"] as? String ?? "" }
        var status: String { rec["status"] as? String ?? "unknown" }
    }

    var roots: [Root]
    var tmuxPath: String?
    /// Tests: skip the process checks.
    var isLive: (Int32) -> Bool = MacSessions.isClaudeProcess
    /// Tests: a fake tmux.
    var runTmux: ((String, [String]) -> SystemCommand.Output?)?

    init(roots: [Root], tmuxPath: String?) {
        self.roots = roots
        self.tmuxPath = tmuxPath
    }

    convenience init(config: HostConfig) {
        var seen = Set<String>()
        var roots: [Root] = []
        for r in config.claudeRoots {
            let p = HostConfig.expand(r.dir)
            guard let real = HostConfig.safeRealDir(p), !seen.contains(real) else { continue }
            seen.insert(real)
            roots.append(Root(label: String(r.label.prefix(40)), path: real))
        }
        self.init(roots: roots, tmuxPath: MacSystem.tmuxPath)
    }

    static let statuses: Set<String> = ["busy", "idle", "shell", "waiting"]

    static func procStartString(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? Int { return String(n) }
        if let d = v as? Double { return String(Int64(d)) }
        return "0"
    }

    // MARK: Records

    func liveRecords() -> [Live] {
        var out: [Live] = []
        for root in roots {
            let dir = (root.path as NSString).appendingPathComponent("sessions")
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".json") {
                let path = (dir as NSString).appendingPathComponent(name)
                guard let data = FileManager.default.contents(atPath: path),
                      var rec = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                rec.removeValue(forKey: "peerToken")
                guard let pid = rec["pid"] as? Int, pid > 1, isLive(Int32(truncatingIfNeeded: pid)) else { continue }
                out.append(Live(label: root.label, root: root.path, rec: rec))
            }
        }
        return out
    }

    func find(ref: String) -> Live? { liveRecords().first { $0.ref == ref } }

    /// A wire session (WireClaudeSession) for the list.
    func view(_ l: Live) -> [String: Any] {
        var v: [String: Any] = [:]
        for k in ["pid", "sessionId", "cwd", "statusUpdatedAt", "waitingFor", "startedAt", "kind", "version"] {
            if let x = l.rec[k], !(x is NSNull) { v[k] = x }
        }
        v["procStart"] = l.procStart
        v["ref"] = l.ref
        v["account"] = l.label
        v["status"] = MacSessions.statuses.contains(l.status) ? l.status : "unknown"
        v["name"] = String((l.rec["name"] as? String ?? "").prefix(80))
        v["remoteControl"] = l.rec["bridgeSessionId"] != nil
        let target = tmuxTarget(l)
        v["tmux"] = target != nil
        var pending: [String: Any]?
        if let tr = transcriptPath(l) {
            let (last, p) = Transcript.summary(Transcript.tail(tr))
            if let last { v["lastLine"] = last }
            if l.status == "waiting" { pending = p }
        }
        if l.status == "waiting", let target, let scr = screenPrompt(target), !scr.options.isEmpty {
            var p = pending ?? [:]
            p["choices"] = scr.options.sorted { $0.key < $1.key }.map { ["n": $0.key, "label": Transcript.short($0.value, 80)] }
            if (l.rec["waitingFor"] as? String) == "input needed", p["question"] == nil, let q = scr.question { p["question"] = q }
            pending = p
        }
        if let pending { v["pending"] = pending }
        return v
    }

    func list() -> [[String: Any]] {
        liveRecords().map(view).sorted { ($0["startedAt"] as? Int ?? 0) < ($1["startedAt"] as? Int ?? 0) }
    }

    func transcriptPath(_ l: Live) -> String? {
        let sid = l.sessionId
        guard MacSessions.isUUID(sid) else { return nil }
        let projects = (l.root as NSString).appendingPathComponent("projects")
        guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: projects) else { return nil }
        for d in dirs {
            let p = (projects as NSString).appendingPathComponent(d) + "/\(sid).jsonl"
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return nil
    }

    static func isUUID(_ s: String) -> Bool {
        s.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", options: .regularExpression) != nil
    }

    // MARK: tmux

    struct TmuxTarget: Equatable { var socket: String; var pane: String }

    /// The tmux pane a session runs in: the record's "tmux" value ends in
    /// the pane id (%N); the socket is one of this user's tmux sockets whose
    /// pane process is an ancestor of the Claude process.
    func tmuxTarget(_ l: Live) -> TmuxTarget? {
        guard tmuxPath != nil || runTmux != nil, let t = l.rec["tmux"] as? String,
              let r = t.range(of: "%[0-9]+$", options: .regularExpression) else { return nil }
        let pane = String(t[r])
        let uid = getuid()
        var sockets: [String] = []
        for base in ["/private/tmp/tmux-\(uid)", ProcessInfo.processInfo.environment["TMUX_TMPDIR"].map { "\($0)/tmux-\(uid)" }].compactMap({ $0 }) {
            if let names = try? FileManager.default.contentsOfDirectory(atPath: base) {
                sockets += names.sorted().map { "\(base)/\($0)" }
            }
        }
        if runTmux != nil && sockets.isEmpty { sockets = ["/private/tmp/tmux-\(uid)/default"] }
        for sock in sockets where !sock.contains("..") {
            guard let out = tmux(sock, ["display-message", "-p", "-t", pane, "#{pane_pid}"]), out.status == 0,
                  let panePid = Int32(out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            if runTmux != nil || MacSessions.isAncestor(panePid, of: l.pid) { return TmuxTarget(socket: sock, pane: pane) }
        }
        return nil
    }

    func tmux(_ socket: String, _ args: [String]) -> SystemCommand.Output? {
        if let runTmux { return runTmux(socket, args) }
        guard let tmuxPath else { return nil }
        return SystemCommand.run(tmuxPath, ["-S", socket] + args, timeout: 5)
    }

    static let optionRE = try! NSRegularExpression(pattern: "^\\s*(?:[❯>]\\s*)?(\\d)\\.\\s+(.*\\S)\\s*$")

    /// The numbered options on the pane's screen and the line above them.
    func screenPrompt(_ t: TmuxTarget) -> (options: [Int: String], question: String?)? {
        guard let out = tmux(t.socket, ["capture-pane", "-p", "-t", t.pane]), out.status == 0 else { return nil }
        return MacSessions.parseScreen(out.stdout)
    }

    static func parseScreen(_ text: String) -> (options: [Int: String], question: String?) {
        let lines = Array(text.components(separatedBy: "\n").suffix(40))
        var opts: [Int: String] = [:]
        var first: Int?
        for (i, line) in lines.enumerated() {
            let ns = line as NSString
            if let m = optionRE.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
               let n = Int(ns.substring(with: m.range(at: 1))) {
                opts[n] = ns.substring(with: m.range(at: 2))
                if first == nil { first = i }
            }
        }
        var question: String?
        if let first {
            for line in lines[..<first].reversed() {
                let t = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t│┃|╭╮╰╯─"))
                if !t.isEmpty { question = Transcript.short(t, 200); break }
            }
        }
        return (opts, question)
    }

    // MARK: Verbs

    struct Refused: Error, CustomStringConvertible { var description: String; init(_ s: String) { description = s } }

    /// Text typed into a session must not start a shell command ("!") or
    /// carry control characters.
    static func checkPlain(_ text: String, newlines: Bool = false) throws {
        if text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && !(newlines && $0 == "\n") }) {
            throw Refused("only plain text (no control characters)")
        }
        if text.trimmingCharacters(in: .whitespaces).hasPrefix("!") {
            throw Refused("a line that starts with \"!\" would run a shell command; not sent")
        }
    }

    func checkWaiting(ref: String, statusAt: Int64?) throws -> Live {
        guard let l = find(ref: ref) else { throw Refused("that session is no longer running") }
        guard l.status == "waiting" else { throw Refused("that session is not waiting (status \(l.status))") }
        if let statusAt, (l.rec["statusUpdatedAt"] as? Int64 ?? Int64(l.rec["statusUpdatedAt"] as? Int ?? -1)) != statusAt {
            throw Refused("that prompt changed since the phone saw it; refresh and try again")
        }
        return l
    }

    enum Key: Equatable { case key(String), text(String) }

    /// The keys for one answer (same rules as the WSL helper's answer_keys).
    func answerKeys(_ l: Live, choice: String, option: Int?, text: String?, screen: [Int: String]?) throws -> [Key] {
        let waitingFor = l.rec["waitingFor"] as? String ?? ""
        var pending: [String: Any]?
        if let tr = transcriptPath(l) { pending = Transcript.summary(Transcript.tail(tr)).1 }
        let options = pending?["options"] as? [String]
        if choice == "no" { return [.key("Escape")] }
        if waitingFor == "permission prompt" {
            if choice == "yes" { return [.key("1")] }
            if choice == "always" {
                guard let screen else { throw Refused("'Always' needs the session's screen (tmux); use Yes, No, or Show on Mac") }
                for (n, label) in screen.sorted(by: { $0.key < $1.key }) {
                    let low = label.lowercased()
                    if n > 1, low.hasPrefix("yes"), low.contains("always") || low.contains("don't ask again") || low.contains("dont ask again") {
                        return [.key(String(n))]
                    }
                }
                throw Refused("this prompt offers no 'always' option")
            }
            throw Refused("'\(choice)' does not answer a permission prompt")
        }
        if waitingFor == "input needed" {
            let own = screen?.sorted(by: { $0.key < $1.key }).first { $0.value.lowercased().contains("type something") }?.key
            if choice == "option" {
                guard let option, (1...9).contains(option) else { throw Refused("option must be 1..9") }
                if let screen {
                    if screen[option] == nil || option == own { throw Refused("no option \(option) on the screen") }
                } else if let options {
                    if option > options.count { throw Refused("the question has \(options.count) options") }
                } else {
                    throw Refused("the options are not known; use Show on Mac")
                }
                return [.key(String(option))]
            }
            if choice == "text" {
                let t = text ?? ""
                try MacSessions.checkPlain(t)
                if let own { return [.key(String(own)), .text(t), .key("Enter")] }
                if screen != nil { throw Refused("this question takes no typed answer") }
                guard let options, !options.isEmpty, (pending?["questionCount"] as? Int ?? 1) == 1 else {
                    throw Refused("a typed answer needs the question's options; use Show on Mac")
                }
                guard options.count + 1 <= 9 else { throw Refused("too many options to reach 'Type something else'") }
                return [.key(String(options.count + 1)), .text(t), .key("Enter")]
            }
            throw Refused("'\(choice)' does not answer a question")
        }
        throw Refused("unknown prompt kind '\(waitingFor)'; use Show on Mac")
    }

    func answer(ref: String, statusAt: Int64?, choice: String, option: Int?, text: String?) throws -> [String: Any] {
        if choice == "text", let t = text, t.contains("\n") || t.contains("\r") { throw Refused("a typed answer is one line") }
        let l = try checkWaiting(ref: ref, statusAt: statusAt)
        guard let target = tmuxTarget(l) else {
            throw Refused("this session isn't in tmux, so it can't be answered from the phone; open the Screen")
        }
        let screen = screenPrompt(target)?.options
        let keys = try answerKeys(l, choice: choice, option: option, text: text, screen: screen)
        _ = try checkWaiting(ref: ref, statusAt: statusAt)   // once more, right before the keys
        try send(keys, to: target)
        return ["route": "tmux", "sent": keys.count]
    }

    func type(ref: String, text: String, enter: Bool) throws -> [String: Any] {
        if text.contains("\n") || text.contains("\r") { throw Refused("one line only") }
        try MacSessions.checkPlain(text)
        guard let l = find(ref: ref) else { throw Refused("that session is no longer running") }
        if l.status == "waiting" { throw Refused("that session is waiting on a prompt; answer it instead") }
        guard let target = tmuxTarget(l) else {
            throw Refused("this session isn't in tmux, so the phone can't type into it; open the Screen")
        }
        guard let again = find(ref: ref), again.status != "waiting" else { throw Refused("that session changed; nothing was typed") }
        try send([.text(text)] + (enter ? [.key("Enter")] : []), to: target)
        return ["route": "tmux", "sent": enter ? 2 : 1]
    }

    private func send(_ keys: [Key], to t: TmuxTarget) throws {
        for k in keys {
            let args: [String]
            switch k {
            // "--": a typed answer that starts with "-" is text, not a tmux option.
            case .text(let s): args = ["send-keys", "-t", t.pane, "-l", "--", s]
            case .key(let s): args = ["send-keys", "-t", t.pane, s]
            }
            guard let r = tmux(t.socket, args), r.status == 0 else { throw Refused("tmux send-keys failed") }
            usleep(150_000)
        }
    }

    func tail(ref: String, n: Int) throws -> [String: Any] {
        guard (1...40).contains(n) else { throw Refused("n must be 1..40") }
        guard let l = find(ref: ref) else { throw Refused("that session is no longer running") }
        var lines: [[String: String]] = []
        if let tr = transcriptPath(l) {
            outer: for e in Transcript.tail(tr).reversed() {
                guard let t = e["type"] as? String, t == "assistant" || t == "user" else { continue }
                for it in Transcript.items(e).reversed() {
                    if it["type"] as? String == "text", let s = it["text"] as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty {
                        lines.append(["role": t, "text": Transcript.short(s, 300)])
                    } else if it["type"] as? String == "tool_use" {
                        let info = Transcript.pendingInfo(it)
                        let detail = (info["preview"] as? String) ?? (info["question"] as? String) ?? ""
                        lines.append(["role": "tool", "text": Transcript.short("[\(info["tool"] as? String ?? "tool")] \(detail)", 300)])
                    }
                    if lines.count >= n { break outer }
                }
            }
        }
        return ["sessionId": l.sessionId, "lines": Array(lines.reversed())]
    }

    func stop(ref: String) throws -> [String: Any] {
        guard let l = find(ref: ref) else { throw Refused("that session is no longer running") }
        guard l.status == "idle" else { throw Refused("only an idle session can be stopped (status \(l.status))") }
        guard MacSessions.isClaudeProcess(l.pid) else { throw Refused("not a Claude process of this user") }
        kill(l.pid, SIGTERM)
        for _ in 0..<150 {
            usleep(100_000)
            if kill(l.pid, 0) != 0 { return ["stopped": true] }
        }
        return ["stopped": false, "note": "still running after 15 s; SIGTERM sent"]
    }

    // MARK: Processes

    static func kinfo(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    /// Alive, this user's, and Claude (the native binary is named claude, or
    /// lives under ~/.local/share/claude/versions/).
    static func isClaudeProcess(_ pid: Int32) -> Bool {
        guard pid > 1, let info = kinfo(pid), info.kp_eproc.e_ucred.cr_uid == getuid() else { return false }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            let path = String(cString: buf)
            if (path as NSString).lastPathComponent == "claude" || path.contains("/claude/versions/") { return true }
        }
        var name = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "claude" { return true }
        return false
    }

    static func isAncestor(_ ancestor: Int32, of pid: Int32) -> Bool {
        var p = pid
        for _ in 0..<12 {
            if p == ancestor { return true }
            guard p > 1, let info = kinfo(p) else { return false }
            p = info.kp_eproc.e_ppid
        }
        return false
    }
}

/// Transcript reading (the helper's tail_entries / transcript_summary).
enum Transcript {
    static func tail(_ path: String, bytes: Int = 64 * 1024) -> [[String: Any]] {
        var out = read(path, bytes)
        if bytes < 1024 * 1024 && !out.contains(where: { ["assistant", "user"].contains($0["type"] as? String ?? "") }) {
            out = read(path, 1024 * 1024)
        }
        return out
    }

    private static func read(_ path: String, _ n: Int) -> [[String: Any]] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(n) ? size - UInt64(n) : 0)
        guard let data = try? h.readToEnd() else { return [] }
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if size > UInt64(n), !lines.isEmpty { lines.removeFirst() }   // probably cut
        return lines.compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
    }

    static func short(_ text: String, _ n: Int) -> String {
        let t = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return t.count <= n ? t : String(t.prefix(n - 1)) + "…"
    }

    static func items(_ e: [String: Any]) -> [[String: Any]] {
        let c = (e["message"] as? [String: Any])?["content"]
        if let s = c as? String { return [["type": "text", "text": s]] }
        return (c as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    static func summary(_ entries: [[String: Any]]) -> ([String: String]?, [String: Any]?) {
        var results = Set<String>()
        for e in entries where ["assistant", "user"].contains(e["type"] as? String ?? "") {
            for it in items(e) where it["type"] as? String == "tool_result" {
                if let id = it["tool_use_id"] as? String { results.insert(id) }
            }
        }
        var last: [String: String]?
        var pending: [String: Any]?
        for e in entries.reversed() {
            guard let t = e["type"] as? String, t == "assistant" || t == "user" else { continue }
            let its = items(e)
            if last == nil {
                for it in its {
                    if it["type"] as? String == "text", let s = it["text"] as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty {
                        last = ["role": t, "text": short(s, 160)]; break
                    }
                    if it["type"] as? String == "tool_use" {
                        last = ["role": t, "text": short("[\(it["name"] as? String ?? "tool")]", 160)]; break
                    }
                }
            }
            if pending == nil && t == "assistant" {
                for it in its where it["type"] as? String == "tool_use" && !results.contains(it["id"] as? String ?? "") {
                    pending = pendingInfo(it)
                }
            }
            if last != nil && pending != nil { break }
        }
        return (last, pending)
    }

    static func pendingInfo(_ toolUse: [String: Any]) -> [String: Any] {
        let name = toolUse["name"] as? String ?? ""
        var info: [String: Any] = ["tool": String(name.prefix(60))]
        let input = toolUse["input"] as? [String: Any] ?? [:]
        if name == "AskUserQuestion" {
            let qs = input["questions"] as? [[String: Any]] ?? []
            info["questionCount"] = qs.count
            if let q = qs.first {
                info["question"] = short(q["question"] as? String ?? "", 200)
                let opts = q["options"] as? [Any] ?? []
                info["options"] = opts.prefix(9).map { o -> String in
                    if let d = o as? [String: Any] { return short(d["label"] as? String ?? "", 60) }
                    return short("\(o)", 60)
                }
            }
        } else {
            for key in ["command", "file_path", "path", "url", "pattern", "description", "prompt"] {
                if let v = input[key] { info["preview"] = short("\(v)", 200); return info }
            }
            if let d = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) {
                info["preview"] = short(String(decoding: d.prefix(400), as: UTF8.self), 200)
            }
        }
        return info
    }
}
