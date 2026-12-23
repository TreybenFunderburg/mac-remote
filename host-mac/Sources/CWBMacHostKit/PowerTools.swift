import Foundation
import CryptoKit

/// One catalog parameter. Types: text, int, bool, enum, dirRef, sessionRef, appRef.
struct ParamDef {
    var name: String
    var type: String
    var required = true
    var maxLen = 200
    var min: Int64 = 0
    var max: Int64 = 0
    var options: [String]? = nil
    /// Never written to the audit log.
    var secret = false

    var wire: [String: Any] {
        var w: [String: Any] = ["name": name, "type": type, "required": required]
        if type == "text" { w["maxLen"] = maxLen }
        if type == "int" { w["min"] = min; w["max"] = max }
        if let options { w["options"] = options }
        return w
    }
}

enum Risk: String { case low, medium, high }

struct ActionDef {
    var id: String
    var label: String
    var group: String
    var risk: Risk
    var params: [ParamDef]
    /// "claude": hidden when Claude isn't installed.
    var needs: String? = nil

    var wire: [String: Any] { ["id": id, "label": label, "group": group, "risk": risk.rawValue, "params": params.map(\.wire)] }
}

/// The Mac's subset of the power tools (host-win/WinRemoteHost/Power/Catalog.cs).
/// Ids shared with the Windows host keep their meaning, so the phone's
/// session pages work unchanged; Mac-only actions use the mac.* ids.
enum MacCatalog {
    static let session = ParamDef(name: "session", type: "sessionRef")
    static let dir = ParamDef(name: "dir", type: "dirRef")

    static let all: [ActionDef] = [
        ActionDef(id: "claude.new", label: "New Claude", group: "sessions", risk: .low,
                  params: [dir, ParamDef(name: "name", type: "text", required: false, maxLen: 40)], needs: "claude"),
        ActionDef(id: "claude.focus", label: "Show on Mac", group: "sessions", risk: .low, params: [session], needs: "claude"),
        ActionDef(id: "claude.answer", label: "Answer", group: "sessions", risk: .low, params: [
            session, ParamDef(name: "statusAt", type: "int", min: 0, max: Int64.max),
            ParamDef(name: "choice", type: "enum", options: ["yes", "always", "no", "option", "text"]),
            ParamDef(name: "option", type: "int", required: false, min: 1, max: 9),
            ParamDef(name: "text", type: "text", required: false, maxLen: 2000, secret: true)], needs: "claude"),
        ActionDef(id: "claude.send", label: "Send to session", group: "sessions", risk: .low, params: [
            session, ParamDef(name: "text", type: "text", maxLen: 4000, secret: true),
            ParamDef(name: "enter", type: "bool", required: false)], needs: "claude"),
        ActionDef(id: "claude.tail", label: "Last lines", group: "sessions", risk: .low,
                  params: [session, ParamDef(name: "n", type: "int", required: false, min: 1, max: 40)], needs: "claude"),
        ActionDef(id: "claude.stop", label: "Stop session", group: "sessions", risk: .medium, params: [session], needs: "claude"),
        ActionDef(id: "term.open", label: "New terminal", group: "sessions", risk: .low, params: [dir]),
        ActionDef(id: "text.send", label: "Text box", group: "mac", risk: .low, params: [
            ParamDef(name: "text", type: "text", maxLen: 65536, secret: true), ParamDef(name: "enter", type: "bool", required: false)]),
        ActionDef(id: "clip.pull", label: "Get Mac clipboard", group: "mac", risk: .low, params: []),
        ActionDef(id: "clip.push", label: "Set Mac clipboard", group: "mac", risk: .low,
                  params: [ParamDef(name: "text", type: "text", maxLen: 65536, secret: true)]),
        ActionDef(id: "app.open", label: "Open app", group: "mac", risk: .low, params: [ParamDef(name: "app", type: "appRef")]),
        ActionDef(id: "mac.lock", label: "Lock Mac", group: "power", risk: .low, params: []),
        ActionDef(id: "mac.displaySleep", label: "Sleep display", group: "power", risk: .low, params: []),
        ActionDef(id: "mac.restart", label: "Restart Mac", group: "power", risk: .high, params: []),
        ActionDef(id: "audit.tail", label: "Recent actions", group: "status", risk: .low,
                  params: [ParamDef(name: "n", type: "int", required: false, min: 1, max: 200)]),
    ]

    static func find(_ id: String) -> ActionDef? { all.first { $0.id == id } }

    /// Typed values, or an error. Unknown parameters are refused.
    static func validate(_ def: ActionDef, _ params: [String: JSONValue]?) -> ([String: JSONValue], String?) {
        var values: [String: JSONValue] = [:]
        let given = params ?? [:]
        for name in given.keys where !def.params.contains(where: { $0.name == name }) {
            return (values, "unknown parameter '\(name)'")
        }
        for p in def.params {
            guard let v = given[p.name], v != .null else {
                if p.required { return (values, "'\(p.name)' is required") }
                continue
            }
            switch p.type {
            case "int":
                guard case .number(let n) = v, n.isFinite, n == n.rounded(), abs(n) < 9.2e18 else {
                    return (values, "'\(p.name)' must be an integer")
                }
                let i = Int64(n)
                if i < p.min || i > p.max { return (values, "'\(p.name)' must be \(p.min)..\(p.max)") }
                values[p.name] = .number(Double(i))
            case "bool":
                guard case .bool = v else { return (values, "'\(p.name)' must be true or false") }
                values[p.name] = v
            default:
                guard case .string(let s) = v else { return (values, "'\(p.name)' must be a string") }
                let max = p.type == "text" ? p.maxLen : 1024
                if s.isEmpty || s.count > max { return (values, "'\(p.name)' must be 1..\(max) characters") }
                if s.contains("\0") { return (values, "'\(p.name)' contains a NUL") }
                if p.type == "enum", !(p.options ?? []).contains(s) {
                    return (values, "'\(p.name)' must be one of \((p.options ?? []).joined(separator: ", "))")
                }
                values[p.name] = v
            }
        }
        if let bang = shellEscape(def.id, values) { return (values, bang) }
        if def.id == "claude.new", case .string(let n)? = values["name"], !validName(n) {
            return (values, "'name' may use letters, digits, spaces, '.', '_' and '-' (not first)")
        }
        return (values, nil)
    }

    /// Text typed into a session that starts with "!" runs a shell command
    /// there; control characters could move the cursor first.
    static func shellEscape(_ action: String, _ values: [String: JSONValue]) -> String? {
        guard action == "claude.send" || action == "claude.answer", case .string(let t)? = values["text"] else { return nil }
        if t.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "'text' may contain only plain text (no control characters)"
        }
        return t.trimmingCharacters(in: .whitespaces).hasPrefix("!")
            ? "'text' may not start with \"!\" (it would run a shell command in the session)" : nil
    }

    static func validName(_ s: String) -> Bool {
        (1...40).contains(s.count) && s.first != "-" && s.first != " "
            && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || " ._-".contains($0)) }
    }

    /// The params as the Face ID proof covers them (ConfirmProof): strings as
    /// is, whole numbers in decimal, booleans "true"/"false"; nil = refuse.
    static func canonical(_ params: [String: JSONValue]?) -> [String: String]? {
        var out: [String: String] = [:]
        for (k, v) in params ?? [:] {
            switch v {
            case .string(let s): out[k] = s
            case .bool(let b): out[k] = b ? "true" : "false"
            case .number(let n):
                guard n.isFinite, n == n.rounded(), abs(n) < 9.2e18 else { return nil }
                out[k] = String(Int64(n))
            case .null: break
            default: return nil
            }
        }
        return out
    }
}

/// What the phone sends as 0x40.
struct IncomingActionRequest: Decodable {
    var id: String
    var action: String
    var params: [String: JSONValue]?
    var confirm: Bool?
    var nonce: String?
    var proof: String?
}

/// A connection the power tools talk to.
protocol PowerPeer: AnyObject {
    var who: String { get }
    func sendRaw(_ type: MessageType, _ payload: Data)
    /// Types text (and keys) as this peer's input.
    func typeText(_ text: String, enter: Bool)
}

/// The gatekeeper: catalog, parameter checks, slide-to-confirm, the Face ID
/// proof, the audit log, and the Mac-side work. All state is touched on
/// `queue`; slow work runs off it.
final class PowerTools {
    let config: HostConfig
    let confirmKey: Data
    let sessions: MacSessions
    let system: MacSystem
    let status = MacStatus()
    let audit: AuditLog
    let queue: DispatchQueue
    private let work = DispatchQueue(label: "cwbr.power.work", qos: .userInitiated, attributes: .concurrent)
    static var nonceLifetime: TimeInterval = 90
    var claudeAvailable: Bool

    private var ids: [String: (owner: PowerPeer, last: Data, needsConfirm: Bool)] = [:]
    private var idOrder: [String] = []
    private var confirms: [String: (nonce: Data, action: String, params: String, until: Date)] = [:]
    private var subs: [ObjectIdentifier: (peer: PowerPeer, status: Bool, sessions: Bool, lastStatus: Data?, lastSessions: Data?)] = [:]
    private var highRiskRunning = false
    private var timer: DispatchSourceTimer?
    private var collecting = false

    init(config: HostConfig, pairingKey: Data, paths: HostPaths, queue: DispatchQueue, dry: Bool) {
        self.config = config
        self.confirmKey = ConfirmProof.deriveKey(pairingKey: pairingKey)
        self.sessions = MacSessions(config: config)
        self.system = MacSystem(paths: paths, dry: dry)
        self.audit = AuditLog(dir: paths.logs)
        self.queue = queue
        self.claudeAvailable = MacSystem.claudePath != nil
    }

    var features: [String] { ["actions", "status", "sessions"] }

    var actions: [ActionDef] { MacCatalog.all.filter { $0.needs != "claude" || claudeAvailable } }

    func catalogJSON() -> Data {
        let body: [String: Any] = [
            "version": 1,
            "actions": actions.map(\.wire),
            "quickGrid": config.quickGrid.filter { id in actions.contains { $0.id == id } },
            "dirs": config.availableDirs.map { ["id": $0.id, "label": $0.label, "path": HostConfig.expand($0.path)] },
            "accounts": [] as [Any],
            "apps": config.apps.map { ["id": $0.id, "label": $0.label] },
        ]
        return PowerTools.json(body)
    }

    static func json(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    // MARK: Connections

    func attach(_ peer: PowerPeer) { peer.sendRaw(.actionCatalog, catalogJSON()) }

    func detach(_ peer: PowerPeer) {
        subs.removeValue(forKey: ObjectIdentifier(peer))
        if subs.isEmpty { stopTimer() }
    }

    func handle(_ peer: PowerPeer, _ type: MessageType, _ payload: Data) {
        switch type {
        case .actionRequest: onRequest(peer, payload)
        case .statusSubscribe: onSubscribe(peer, payload)
        default: break   // actionInput, accounts: nothing on the Mac
        }
    }

    private func onSubscribe(_ peer: PowerPeer, _ payload: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return }
        let on = obj["on"] as? Bool == true
        var st = true, se = true
        if let sections = obj["sections"] as? [String] { st = sections.contains("status"); se = sections.contains("sessions") }
        if on {
            subs[ObjectIdentifier(peer)] = (peer, st, se, nil, nil)
            startTimer()
            push()   // at once, not in 2 s
        } else {
            detach(peer)
        }
        HostLog.info("\(peer.who): status \(on ? "on" : "off")")
    }

    private func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.push() }
        t.resume()
        timer = t
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    /// Collects off the queue and sends each subscriber only what changed.
    private func push() {
        guard !subs.isEmpty, !collecting else { return }
        collecting = true
        let wantStatus = subs.values.contains { $0.status }
        let wantSessions = subs.values.contains { $0.sessions }
        work.async { [weak self] in
            guard let self else { return }
            let st = wantStatus ? PowerTools.json(self.status.snapshot()) : nil
            let se = wantSessions ? PowerTools.json(["wsl": "up", "claude": self.sessions.list(), "codex": [] as [Any]]) : nil
            self.queue.async {
                self.collecting = false
                for (key, var s) in self.subs {
                    if s.status, let st, st != s.lastStatus { s.peer.sendRaw(.statusSnapshot, st); s.lastStatus = st }
                    if s.sessions, let se, se != s.lastSessions { s.peer.sendRaw(.sessionList, se); s.lastSessions = se }
                    self.subs[key] = s
                }
            }
        }
    }

    // MARK: Requests

    private func sendUpdate(_ fallback: PowerPeer, _ id: String, _ update: [String: Any], needsConfirm: Bool = false) {
        let bytes = PowerTools.json(update)
        let target = ids[id]?.owner ?? fallback
        if ids[id] == nil {
            idOrder.append(id)
            while idOrder.count > 200 { ids.removeValue(forKey: idOrder.removeFirst()) }
        }
        ids[id] = (target, bytes, needsConfirm)
        target.sendRaw(.actionUpdate, bytes)
    }

    static func validId(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    func onRequest(_ peer: PowerPeer, _ payload: Data) {
        guard let req = try? JSONDecoder().decode(IncomingActionRequest.self, from: payload), PowerTools.validId(req.id) else {
            peer.sendRaw(.actionUpdate, PowerTools.json(["state": "failed", "error": "bad request"]))
            return
        }
        if let seen = ids[req.id] {
            ids[req.id] = (peer, seen.last, seen.needsConfirm)
            if !(seen.needsConfirm && req.proof != nil) {
                // A retry after a reconnect: never run twice, repeat where it is.
                peer.sendRaw(.actionUpdate, seen.last)
                return
            }
        }
        guard let def = actions.first(where: { $0.id == req.action }) else {
            sendUpdate(peer, req.id, ["id": req.id, "action": req.action, "state": "failed", "error": "unknown action"])
            return
        }
        let (values, error) = MacCatalog.validate(def, req.params)
        if let error { return sendUpdate(peer, req.id, ["id": req.id, "action": def.id, "state": "failed", "error": error]) }
        if def.risk == .medium && req.confirm != true {
            return sendUpdate(peer, req.id, ["id": req.id, "action": def.id, "state": "failed",
                                             "error": "this action needs confirm:true (slide to confirm)"])
        }
        if def.risk == .high && !checkProof(peer, def, req) { return }
        run(peer, def, req.id, values)
    }

    /// High risk: answer needsConfirm with a nonce; the retry must carry
    /// HMAC(confirmKey, nonce, id, action, params). False = stop here.
    func checkProof(_ peer: PowerPeer, _ def: ActionDef, _ req: IncomingActionRequest) -> Bool {
        guard let canonical = MacCatalog.canonical(req.params) else {
            sendUpdate(peer, req.id, ["id": req.id, "action": def.id, "state": "failed", "error": "params can't be confirmed"])
            return false
        }
        let paramsKey = canonical.keys.sorted().map { "\($0)=\(canonical[$0]!)" }.joined(separator: "\n")
        guard let proofHex = req.proof else {
            var nonce = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, 32, &nonce)
            let now = Date()
            confirms = confirms.filter { $0.value.until > now }
            confirms[req.id] = (Data(nonce), def.id, paramsKey, now.addingTimeInterval(PowerTools.nonceLifetime))
            sendUpdate(peer, req.id, ["id": req.id, "action": def.id, "state": "needsConfirm",
                                      "nonce": Data(nonce).map { String(format: "%02x", $0) }.joined(),
                                      "summary": PowerTools.summary(def)], needsConfirm: true)
            return false
        }
        guard let pending = confirms.removeValue(forKey: req.id) else {
            sendUpdate(peer, req.id, ["id": req.id, "action": def.id, "state": "failed", "error": "no confirmation pending for this id"])
            return false
        }
        let proof = PowerTools.hex(proofHex) ?? Data()
        let nonceGiven = PowerTools.hex(req.nonce ?? "") ?? Data()
        let expected = ConfirmProof.proof(confirmKey: confirmKey, nonce: pending.nonce, id: req.id, action: def.id, params: canonical)
        let ok = pending.until > Date() && pending.action == def.id && pending.params == paramsKey
            && PowerTools.constantTimeEqual(nonceGiven, pending.nonce) && PowerTools.constantTimeEqual(proof, expected)
        if !ok {
            HostLog.info("\(peer.who): \(def.id): Face ID proof refused")
            audit.write(who: peer.who, id: req.id, def: def, values: [:], state: "refused", error: "bad or expired proof", ms: 0)
            sendUpdate(peer, req.id, ["id": req.id, "action": def.id, "state": "failed",
                                      "error": "confirmation refused (bad or expired proof)"])
            return false
        }
        return true
    }

    static func summary(_ def: ActionDef) -> String {
        switch def.id {
        case "mac.restart": return "Restart the Mac: every app and terminal on it closes, and this app reconnects after it is back."
        default: return def.label
        }
    }

    static func hex(_ s: String) -> Data? {
        guard s.count % 2 == 0 else { return nil }
        var out = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    private func run(_ peer: PowerPeer, _ def: ActionDef, _ id: String, _ values: [String: JSONValue]) {
        if def.risk == .high {
            if highRiskRunning {
                return sendUpdate(peer, id, ["id": id, "action": def.id, "state": "failed", "error": "another high-risk action is running"])
            }
            highRiskRunning = true
        }
        sendUpdate(peer, id, ["id": id, "action": def.id, "state": "accepted"])
        let started = Date()
        work.async { [weak self] in
            guard let self else { return }
            var update: [String: Any] = ["id": id, "action": def.id]
            var state = "done", error: String?
            do {
                let result = try self.execute(peer, def, values)
                update["state"] = "done"
                if let result { update["result"] = result }
            } catch let e {
                state = "failed"
                error = String(describing: e)
                update["state"] = "failed"
                update["error"] = error
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            self.queue.async {
                if def.risk == .high { self.highRiskRunning = false }
                self.sendUpdate(peer, id, update)
                self.audit.write(who: peer.who, id: id, def: def, values: values, state: state, error: error, ms: ms)
                HostLog.info("\(peer.who): action \(def.id) \(state)\(error.map { ": \($0)" } ?? "") (\(ms) ms)")
            }
        }
    }

    private func str(_ v: [String: JSONValue], _ k: String) -> String? { v[k]?.string }
    private func int(_ v: [String: JSONValue], _ k: String) -> Int64? { v[k]?.double.map { Int64($0) } }

    /// Runs on `work`. Throws ActionError / MacSessions.Refused with a
    /// message for the phone.
    func execute(_ peer: PowerPeer, _ def: ActionDef, _ v: [String: JSONValue]) throws -> Any? {
        switch def.id {
        case "claude.new":
            guard let dir = config.resolveDir(id: str(v, "dir") ?? "") else { throw ActionError.failed("that folder isn't on this Mac") }
            guard let claude = MacSystem.claudePath else { throw ActionError.failed("Claude isn't installed on this Mac") }
            let name = str(v, "name")
            var claudeCmd = MacSystem.shellQuote(claude)
            if let name { claudeCmd += " -n " + MacSystem.shellQuote(name) }
            let script: String
            if let tmux = MacSystem.tmuxPath {
                let session = "claude-" + (name.map { $0.replacingOccurrences(of: " ", with: "-") } ?? String(Int(Date().timeIntervalSince1970) % 100000))
                script = "cd \(MacSystem.shellQuote(dir)) || exit 1\nexec \(MacSystem.shellQuote(tmux)) new-session -s \(MacSystem.shellQuote(session)) -c \(MacSystem.shellQuote(dir)) \(MacSystem.shellQuote(claudeCmd))"
            } else {
                script = "cd \(MacSystem.shellQuote(dir)) || exit 1\nexec \(claudeCmd)"
            }
            let r = try system.openTerminal(script: script, tag: "claude")
            return ["dir": dir, "tmux": MacSystem.tmuxPath != nil, "state": r]
        case "term.open":
            guard let dir = config.resolveDir(id: str(v, "dir") ?? "") else { throw ActionError.failed("that folder isn't on this Mac") }
            let script: String
            if let tmux = MacSystem.tmuxPath {
                let session = "phone-" + String(Int(Date().timeIntervalSince1970) % 100000)
                script = "cd \(MacSystem.shellQuote(dir)) || exit 1\nexec \(MacSystem.shellQuote(tmux)) new-session -s \(MacSystem.shellQuote(session)) -c \(MacSystem.shellQuote(dir))"
            } else {
                script = "cd \(MacSystem.shellQuote(dir)) || exit 1\nexec /bin/zsh -l"
            }
            let r = try system.openTerminal(script: script, tag: "term")
            return ["dir": dir, "tmux": MacSystem.tmuxPath != nil, "state": r]
        case "claude.focus":
            guard sessions.find(ref: str(v, "session") ?? "") != nil else { throw MacSessions.Refused("that session is no longer running") }
            try system.activateTerminal()
            return ["focused": true]
        case "claude.answer":
            return try sessions.answer(ref: str(v, "session")!, statusAt: int(v, "statusAt"), choice: str(v, "choice")!,
                                       option: int(v, "option").map { Int($0) }, text: str(v, "text"))
        case "claude.send":
            return try sessions.type(ref: str(v, "session")!, text: str(v, "text")!, enter: v["enter"]?.bool ?? true)
        case "claude.tail":
            return try sessions.tail(ref: str(v, "session")!, n: Int(int(v, "n") ?? 20))
        case "claude.stop":
            if system.dry { return "dry-run: stop" }
            return try sessions.stop(ref: str(v, "session")!)
        case "text.send":
            let text = str(v, "text")!
            if !system.dry { peer.typeText(text, enter: v["enter"]?.bool ?? false) }
            return ["chars": text.count, "enter": v["enter"]?.bool ?? false]
        case "clip.pull":
            return ["text": system.clipboardText()]
        case "clip.push":
            system.setClipboard(str(v, "text")!)
            return ["chars": str(v, "text")!.count]
        case "app.open":
            guard let app = config.apps.first(where: { $0.id == str(v, "app") }) else { throw ActionError.failed("that app isn't listed") }
            return try system.openApp(bundle: app.bundle)
        case "mac.lock": return system.lockScreen()
        case "mac.displaySleep": return try system.displaySleep()
        case "mac.restart": return try system.restart()
        case "audit.tail": return ["entries": audit.tail(Int(int(v, "n") ?? 30))]
        default: throw ActionError.failed("unknown action")
        }
    }
}

/// JSON lines in ~/Library/Logs/CWBRemoteHost/audit.jsonl. Secret params
/// (typed text, pasted text) are never written: only their length.
final class AuditLog {
    let url: URL
    private let lock = NSLock()

    init(dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("audit.jsonl")
    }

    func write(who: String, id: String, def: ActionDef, values: [String: JSONValue], state: String, error: String?, ms: Int) {
        var params: [String: Any] = [:]
        for p in def.params {
            guard let v = values[p.name] else { continue }
            if p.secret { params[p.name] = "(\(v.string?.count ?? 0) chars)" } else {
                switch v {
                case .string(let s): params[p.name] = s
                case .number(let n): params[p.name] = n
                case .bool(let b): params[p.name] = b
                default: break
                }
            }
        }
        var line: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "who": who, "id": id,
                                   "action": def.id, "state": state, "ms": ms, "params": params]
        if let error { line["error"] = error }
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
            let old = url.deletingLastPathComponent().appendingPathComponent("audit.1.jsonl")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        }
    }

    func tail(_ n: Int) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).suffix(max(1, min(n, 200))).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any]
        }.map { e in
            var out: [String: Any] = [:]
            for k in ["at", "action", "state", "error", "who"] { if let v = e[k] { out[k] = v } }
            return out
        }
    }
}
