import Foundation

// The seam between the control messages and PitWallStore.
//
// Message numbers and JSON shapes come from shared/Protocol.swift (one source
// of truth, mirrored by host-win/Shared/Protocol.cs): power tools 0x40-0x5F,
// accounts 0x60-0x6F and 0x8C-0x8E, away-ready 0x70-0x77. This file maps them onto the client's view models
// and turns the phone's requests into catalog actions and accounts ops.
// A message that doesn't parse is dropped, never fatal; one bad item in a
// list is dropped alone.

enum ControlWireID {
    /// The range the control source handles.
    static func isControl(_ type: UInt8) -> Bool { PowerWire.isControl(type) }
}

enum ControlCoding {
    /// Epoch milliseconds to a date.
    static func date(ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    static func ms(_ date: Date?) -> Int64? { date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } }

    static func date(iso: String?) -> Date? {
        guard let s = iso, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    // MARK: Sessions (0x53)

    /// Options for a waiting session. Permission prompts get their meaning
    /// (yes / always / no) so the host picks the digit from the live prompt.
    static func options(_ p: WirePending?, kind: WaitKind) -> [PromptOption] {
        if let choices = p?.choices, !choices.isEmpty {
            return choices.map { c in
                let l = c.label.lowercased()
                var role = AnswerRole.other
                if kind == .permission {
                    if l.hasPrefix("yes, and") || l.contains("don't ask again") || l.contains("always") { role = .always }
                    else if l.hasPrefix("yes") { role = .yes }
                    else if l.hasPrefix("no") { role = .no }
                }
                return PromptOption(number: c.n, label: c.label, role: role)
            }
        }
        if kind == .permission {
            return [PromptOption(number: 1, label: "Yes", role: .yes),
                    PromptOption(number: 2, label: "Yes, and don't ask again", role: .always),
                    PromptOption(number: 3, label: "No", role: .no)]
        }
        return (p?.options ?? []).enumerated().map { PromptOption(number: $0.offset + 1, label: $0.element, role: .other) }
    }

    static func session(_ w: WireClaudeSession, accountIds: [String: String]) -> AgentSession {
        let status = SessionStatus(rawValue: w.status) ?? .unknown
        let since = date(ms: w.statusUpdatedAt)
        var waiting: WaitingPrompt?
        if status == .waiting {
            let kind = w.waitingFor.flatMap { WaitKind(rawValue: $0) } ?? (w.pending?.question != nil ? .input : .unknown)
            waiting = WaitingPrompt(kind: kind, tool: w.pending?.tool, command: w.pending?.preview,
                                    question: w.pending?.question, options: options(w.pending, kind: kind),
                                    since: since ?? Date())
        }
        let name = w.name.isEmpty ? (w.cwd.map { ($0 as NSString).lastPathComponent } ?? "claude") : w.name
        let line = w.lastLine?.text.map { String($0.prefix(160)) }
        return AgentSession(id: w.sessionId, name: name, tool: .claude,
                            accountId: w.account.flatMap { accountIds[$0] }, cwd: w.cwd, status: status,
                            statusSince: since, waiting: waiting, lastLine: line, tab: w.tmux ? .tmux : .unknown,
                            ref: w.ref, statusAt: w.statusUpdatedAt, accountLabel: w.account,
                            remoteControl: w.remoteControl, reopen: w.reopen)
    }

    static func session(_ w: WireCodexSession, accountIds: [String: String]) -> AgentSession {
        let name = w.cwd.map { ($0 as NSString).lastPathComponent } ?? "codex"
        return AgentSession(id: w.sessionId ?? w.ref, name: name, tool: .codex,
                            accountId: w.account.flatMap { accountIds[$0] }, cwd: w.cwd,
                            status: SessionStatus(rawValue: w.status) ?? .unknown, statusSince: nil, waiting: nil,
                            lastLine: nil, tab: .unknown, ref: w.ref, accountLabel: w.account)
    }

    // MARK: Status (0x51)

    static func pc(_ w: StatusSnapshotWire) -> PCStatus {
        let gib = 1_073_741_824.0
        var disks: [DiskStatus] = []
        if let s = w.wsl?.stats, let free = s.rootFreeBytes, let total = s.rootTotalBytes {
            disks.append(DiskStatus(id: "linux", label: "Linux /", freeGiB: free / gib, totalGiB: total / gib))
        }
        for d in w.disks {
            guard let drive = d.drive, let free = d.freeBytes, let total = d.totalBytes else { continue }
            disks.append(DiskStatus(id: drive, label: "\(drive) drive", freeGiB: free / gib, totalGiB: total / gib))
        }
        var services: [ServiceStatus] = []
        if let t = w.tailscale {
            let ok = t.online == true && t.backendState == "Running"
            services.append(ServiceStatus(id: "tailscale", label: "Tailscale", level: ok ? .ok : .bad,
                                          detail: ok ? "Online" : (t.backendState ?? "Unknown")))
        }
        if let u = w.windowsUpdate {
            var parts: [String] = []
            if u.rebootRequired == true { parts.append("Restart pending") }
            if let p = date(iso: u.pausedUntil) { parts.append("paused to \(p.formatted(.dateTime.month(.abbreviated).day()))") }
            services.append(ServiceStatus(id: "wu", label: "Windows Update", level: u.rebootRequired == true ? .warn : .ok,
                                          detail: parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")))
        }
        if let mac = w.mac, mac != .null {
            let reachable = mac["reachable"]?.bool ?? false
            var detail = reachable ? "Reachable" : "Not reachable"
            if let free = mac["freeGiB"]?.double { detail += " · \(Int(free)) GiB free" }
            services.append(ServiceStatus(id: "mac", label: "Mac", level: reachable ? .ok : .warn, detail: detail))
        }
        if let state = w.wsl?.state {
            services.append(ServiceStatus(id: "wsl", label: "WSL", level: state == "up" ? .ok : .warn, detail: state.capitalized))
        }
        if let ok = w.storageOk {
            services.append(ServiceStatus(id: "storage", label: "Storage check", level: ok ? .ok : .bad,
                                          detail: ok ? "Both disks have 25 GiB free" : "Under 25 GiB free"))
        }
        let mem = w.wsl?.stats
        let wslUsed = mem.flatMap { s in s.memTotalBytes.flatMap { t in s.memAvailableBytes.map { (t - $0) / gib } } }
        return PCStatus(
            name: w.pc?.name ?? "PC", desktop: w.pc?.locked == true ? "locked" : "awake",
            uptimeSec: w.pc?.uptimeSeconds, cpuPct: w.pc?.cpuPercent, cpuModel: nil,
            gpuPct: w.gpu?.utilPercent, gpuModel: nil, gpuTempC: w.gpu?.tempC,
            ramUsedGB: w.pc?.ramUsedBytes.map { $0 / gib }, ramTotalGB: w.pc?.ramTotalBytes.map { $0 / gib },
            disks: disks, wslMemUsedGB: wslUsed, wslMemTotalGB: mem?.memTotalBytes.map { $0 / gib },
            wslMode: mem?.mode.flatMap { WSLMode(rawValue: $0) }, services: services,
            alerts: w.alerts.isEmpty ? nil : w.alerts, path: nil)
    }

    // MARK: Catalog (0x50)

    /// Actions the session pages and the Screen drive themselves; not tiles.
    static let internalActions: Set<String> = [
        "claude.answer", "claude.send", "claude.tail", "claude.focus", "claude.stop", "upright.on", "upright.off",
    ]

    static let symbols: [String: String] = [
        "claude.new": "asterisk", "claude.resume": "arrow.uturn.backward", "claude.recent": "clock.arrow.circlepath",
        "term.open": "apple.terminal", "wsl.mode": "moon", "wsl.restart": "arrow.clockwise", "proc.top": "list.number",
        "proc.kill": "xmark.octagon", "text.send": "text.cursor", "clip.pull": "clipboard", "clip.push": "doc.on.clipboard",
        "app.open": "app.badge", "pc.lock": "lock", "pc.signout": "rectangle.portrait.and.arrow.right",
        "pc.restart": "arrow.clockwise", "pc.shutdown": "power", "mac.check": "laptopcomputer", "audit.tail": "list.bullet.rectangle",
        "host.restart": "arrow.triangle.2.circlepath", "wu.pause": "pause.circle", "power.fix": "bolt.badge.checkmark",
        "rdp.fix": "rectangle.connected.to.line.below", "update.apply": "arrow.down.app", "push.test": "bell.badge",
        "health.check": "stethoscope",
        // The Mac host (host-mac/).
        "mac.lock": "lock", "mac.displaySleep": "moon.zzz", "mac.restart": "arrow.clockwise",
    ]

    static let consequences: [String: String] = [
        "wsl.restart": "Every WSL session closes. Sessions you want back must be resumed after.",
        "proc.kill": "The process stops at once. Unsaved work in it is lost.",
        "pc.signout": "Windows signs out. Every open window closes; this app reconnects at the sign-in screen.",
        "pc.restart": "The PC restarts and waits at the sign-in screen. This app reconnects after.",
        "pc.shutdown": "The PC turns off. Nothing on this phone can turn it back on.",
        "claude.stop": "The session stops at its prompt. Its conversation is kept and can be resumed.",
        "host.restart": "The remote host stops and starts again. This app reconnects in a few seconds; sessions keep running.",
        "wu.pause": "Windows Update waits until the date shown. Security updates wait too.",
        "power.fix": "The PC is set to never sleep on power, hibernation off, Wake-on-LAN on. The network drops for a few seconds.",
        "rdp.fix": "Remote Desktop turns on as a backup, reachable over Tailscale only, with Network Level Authentication.",
        "update.apply": "The new host build installs now. If it doesn't come back within 60 s, the old one returns by itself.",
        "mac.restart": "The Mac restarts. Every app closes and running jobs stop; this app reconnects after you sign in.",
    ]

    static func actions(_ c: PowerCatalog) -> [ActionItem] {
        c.actions.filter { !internalActions.contains($0.id) }.map { a in
            var item = ActionItem(id: a.id, label: a.label, subtitle: nil, group: a.group,
                                  risk: ActionRisk(rawValue: a.risk) ?? .high, symbol: symbols[a.id],
                                  consequence: consequences[a.id], typedConfirm: nil, params: a.params)
            if a.id == "pc.shutdown" { item.typedConfirm = "shutdown" }
            return item
        }
    }

    // MARK: Accounts (0x68-0x6C)

    static func accountState(_ c: AccountCard) -> AccountState {
        if c.signedIn == false { return .signedOut }
        if c.maxed { return .limit }
        return AccountState(rawValue: c.status) ?? .unknown
    }

    static func accounts(_ p: ProviderAccounts?, tool: AgentTool) -> [AgentAccount] {
        (p?.accounts ?? []).enumerated().map { i, c in
            let windows = c.windows.enumerated().map { j, w in
                UsageWindow(key: w.key ?? w.label ?? "w\(j)", label: w.label ?? w.key ?? "Usage", pct: w.pct,
                            resetsAt: date(iso: w.resetsAt), from: w.from, at: date(iso: w.at))
            }
            return AgentAccount(id: c.id, tool: tool, index: i + 1, label: c.label, state: accountState(c), plan: c.plan,
                                windows: windows, sessionCount: c.sessions, waitingCount: nil, active: c.active,
                                inUseByOther: c.chip == "inUse", checkedAt: date(iso: c.checkedAt), chip: c.chip,
                                reason: c.reason, best: c.best, backAt: date(iso: c.backAt), kind: c.kind,
                                loginExpiresAt: date(iso: c.loginExpiresAt), loginWarn: c.loginWarn, hasRoom: c.hasRoom,
                                rank: c.rank, usageFrom: c.usageFrom)
        }
    }

    static func meta(_ p: ProviderAccounts) -> AccountsMeta {
        AccountsMeta(autoSwitch: AutoSwitchMode(rawValue: p.autoSwitch) ?? .ask, threshold: p.threshold, preArm: p.preArm,
                     next: p.next, nextBack: p.nextBack.map { ($0.account, $0.label, date(iso: $0.at)) },
                     usageError: p.usageSource?.error, usageAt: date(iso: p.usageSource?.fetchedAt), attention: p.attention,
                     order: p.order, idleWaitMinutes: p.idleWaitMinutes, prearm: p.prearm, lastSwitch: p.lastSwitch,
                     loginWarnings: p.loginWarnings, nextReason: p.nextReason, roomFloor: p.roomFloor, pin: p.pin)
    }

    static func plan(_ s: AccountsSwitch) -> SwitchPlan? {
        guard let tool = AgentTool(rawValue: s.provider) else { return nil }
        return SwitchPlan(tool: tool, fromAccountId: s.from.first ?? "", toAccountId: s.to,
                          items: s.sessions.map { .init(sessionId: $0.sessionId, name: $0.name, step: $0.state, note: $0.note,
                                                        checks: $0.checks, remoteControlUrl: $0.remoteControlUrl,
                                                        account: $0.account) },
                          running: s.isRunning, toLabel: s.toLabel, state: s.state,
                          prearmOk: s.prearm?.ok, prearmError: s.prearm?.error, undo: s.undo)
    }

    static func flow(_ s: AccountsSignIn) -> SignInFlow {
        SignInFlow(accountId: s.account, url: s.url, code: s.code, expiresAt: date(iso: s.expiresAt), state: s.state,
                   message: s.error, signInId: s.signInId, tool: AgentTool(rawValue: s.provider),
                   needsInput: s.needsInput, label: s.label)
    }

    static func suggestion(_ s: AccountsSuggestion) -> SwitchSuggestion? {
        guard let tool = AgentTool(rawValue: s.provider) else { return nil }
        return SwitchSuggestion(tool: tool, fromLabel: s.fromLabel, to: s.to, toLabel: s.toLabel, pct: s.pct, sessions: s.sessions)
    }

    /// Transcript lines from `claude.tail`'s result.
    static func transcriptLines(_ result: JSONValue?) -> [String] {
        (result?["lines"]?.array ?? []).compactMap { l in
            guard let text = l["text"]?.string else { return nil }
            switch l["role"]?.string {
            case "assistant": return "● " + text
            case "tool": return "  ⎿ " + text
            case "user": return "> " + text
            default: return text
            }
        }
    }

    /// Output lines from an action's result, for the result card.
    static func resultLines(_ u: ActionUpdateWire) -> [String] {
        if !u.lines.isEmpty { return u.lines }
        guard let r = u.result else { return [] }
        if let s = r.string { return [s] }
        if let arr = r.array ?? r["sessions"]?.array ?? r["procs"]?.array ?? r["entries"]?.array {
            return arr.prefix(40).map { v in
                if let s = v.string { return s }
                if case .object(let o) = v {
                    return o.keys.sorted().compactMap { k in
                        switch o[k] { case .string(let s)?: return "\(k): \(s)"
                                      case .number(let n)?: return "\(k): \(n == n.rounded() ? String(Int64(n)) : String(n))"
                                      case .bool(let b)?: return "\(k): \(b)"
                                      default: return nil }
                    }.joined(separator: " · ")
                }
                return ""
            }
        }
        return []
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// The live source: control messages from the connected Windows host.
@MainActor
final class LiveControlSource: PitWallSource {
    var onEvent: ((PitWallEvent) -> Void)?
    private weak var client: RemoteClient?
    /// Set once any control message arrives: the host speaks power tools.
    private(set) var isAvailable = false
    var isConnected: Bool { client?.status == .connected }

    /// Requests that may come back with needsConfirm, by id.
    private var actionRequests: [String: ActionRequestWire] = [:]
    private var accountRequests: [String: AccountsRequest] = [:]
    private var routineRequests: [String: RoutineRequestWire] = [:]
    private var routineLabels: [String: String] = [:]
    /// claude.tail request id -> session id.
    private var tails: [String: String] = [:]
    private var sessions: [String: AgentSession] = [:]
    /// Account label ("Claude 2") -> account id, from the last snapshot.
    private var accountIds: [String: String] = [:]
    private var plans: [AgentTool: SwitchPlan] = [:]
    private var actionLabels: [String: String] = [:]
    /// Which tool each account id belongs to.
    private var accountTools: [String: AgentTool] = [:]

    /// Tests: catch what would be sent, and the key the proof uses.
    var sink: ((UInt8, Data) -> Void)?
    var keyOverride: Data?

    init(client: RemoteClient) {
        self.client = client
        client.onControlMessage = { [weak self] type, payload in self?.ingest(type: type, payload: payload) }
    }

    private func out(_ type: MessageType, _ framed: Data) {
        let body = payload(of: framed)
        if let sink { sink(type.rawValue, body) } else { client?.sendRawType(type.rawValue, body) }
    }

    // MARK: Incoming

    func ingest(type raw: UInt8, payload: Data) {
        guard let type = MessageType(rawValue: raw) else { return }
        let emit: (PitWallEvent) -> Void = { [weak self] e in self?.onEvent?(e) }
        switch type {
        case .actionCatalog:
            guard let c = PowerWire.decode(PowerCatalog.self, payload) else { return }
            isAvailable = true
            actionLabels = Dictionary(c.actions.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
            emit(.actions(ControlCoding.actions(c)))
            emit(.catalogRefs(dirs: c.dirs, accounts: c.accounts, apps: c.apps))
        case .statusSnapshot:
            guard let s = PowerWire.decode(StatusSnapshotWire.self, payload) else { return }
            isAvailable = true
            emit(.pc(ControlCoding.pc(s)))
        case .sessionList:
            guard let l = PowerWire.decode(SessionListWire.self, payload) else { return }
            isAvailable = true
            let list = l.claude.map { ControlCoding.session($0, accountIds: accountIds) }
                + l.codex.map { ControlCoding.session($0, accountIds: accountIds) }
            sessions = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            emit(.sessions(list))
        case .actionUpdate:
            guard let u = PowerWire.decode(ActionUpdateWire.self, payload), let id = u.id else { return }
            actionUpdate(u, id: id, emit: emit)
        case .accountsSnapshot:
            guard let s = AccountsWire.decode(AccountsSnapshot.self, payload) else { return }
            isAvailable = true
            snapshot(s, emit: emit)
        case .accountsSwitch:
            guard let s = AccountsWire.decode(AccountsSwitch.self, payload), let p = ControlCoding.plan(s) else { return }
            plans[p.tool] = p
            emit(.switchPlans(plans))
        case .accountsSignIn:
            guard let s = AccountsWire.decode(AccountsSignIn.self, payload) else { return }
            emit(.signIn(ControlCoding.flow(s)))
        case .accountsAlert:
            guard let a = AccountsWire.decode(AccountsAlert.self, payload), !a.message.isEmpty else { return }
            emit(.notice(a.message))
        case .accountsReply:
            guard let r = AccountsWire.decode(AccountsReply.self, payload) else { return }
            accountsReply(r, emit: emit)
        case .accountsRemoteLinks:
            guard let l = AccountsWire.decode(AccountsRemoteLinks.self, payload) else { return }
            emit(.remoteLinks(l.sessions))
        case .accountsLog:
            guard let l = AccountsWire.decode(AccountsLog.self, payload) else { return }
            emit(.accountsLog(l.entries))
        case .accountsBanner:
            guard let b = AccountsWire.decode(AccountsBanner.self, payload), !b.message.isEmpty else { return }
            emit(.banner(b))
        case .awaySnapshot:
            guard let a = AwayWire.decode(AwaySnapshotWire.self, payload) else { return }
            emit(.away(a))
        case .awayAlert:
            guard let a = AwayWire.decode(AwayAlertWire.self, payload), !(a.title.isEmpty && a.body.isEmpty) else { return }
            emit(.awayAlert(a))
        case .routineCatalog:
            guard let c = PowerWire.decode(RoutineCatalogWire.self, payload) else { return }
            isAvailable = true
            routineLabels = Dictionary(c.routines.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
            emit(.routines(c.routines.map(RoutineCoding.routine), errors: c.errors))
        case .routineUpdate:
            guard let u = PowerWire.decode(RoutineUpdateWire.self, payload), let id = u.id else { return }
            let routine = u.routine ?? routineRequests[id]?.routine ?? ""
            // Later updates may leave the label out: keep the last one seen.
            if let label = u.label, !label.isEmpty, !routine.isEmpty { routineLabels[routine] = label }
            if u.state == "needsConfirm", let nonce = u.nonce {
                emit(.needsConfirm(PendingConfirm(requestId: id, kind: .routine, title: u.label ?? routineLabels[routine] ?? routine,
                                                  summary: u.summary, nonce: nonce)))
                return
            }
            let run = RoutineCoding.run(u, id: id, fallbackLabel: routineLabels[routine])
            if run.isFinished { routineRequests[id] = nil }
            emit(.routineRun(run))
        default:
            break
        }
    }

    private func actionUpdate(_ u: ActionUpdateWire, id: String, emit: (PitWallEvent) -> Void) {
        let action = u.action ?? actionRequests[id]?.action ?? ""
        if u.state == "needsConfirm", let nonce = u.nonce {
            emit(.needsConfirm(PendingConfirm(requestId: id, kind: .action, title: actionLabels[action] ?? action,
                                              summary: u.summary, nonce: nonce)))
            return
        }
        if let sid = tails[id] {
            if u.state == "done" {
                tails[id] = nil
                emit(.transcript(TranscriptTail(sessionId: sid, lines: ControlCoding.transcriptLines(u.result))))
            } else if u.state == "failed" {
                tails[id] = nil
            }
            return
        }
        if u.state == "done" || u.state == "failed" { actionRequests[id] = nil }
        emit(.actionResult(ActionResult(actionId: action, requestId: id, state: u.state,
                                        message: u.error ?? u.summary, lines: ControlCoding.resultLines(u))))
    }

    private func snapshot(_ s: AccountsSnapshot, emit: (PitWallEvent) -> Void) {
        if s.available == false {
            if let e = s.error { emit(.notice(e)) }
            return
        }
        var all: [AgentAccount] = []
        var ids: [String: String] = [:]
        for tool in AgentTool.allCases {
            let p = tool == .claude ? s.claude : s.codex
            let list = ControlCoding.accounts(p, tool: tool)
            all += list
            for a in list {
                if let l = a.label { ids[l] = a.id }
                accountTools[a.id] = tool
            }
            if let p { emit(.accountsMeta(tool, ControlCoding.meta(p))) }
        }
        accountIds = ids
        emit(.accounts(all))
        plans = [:]
        for (_, sw) in s.switches { if let p = ControlCoding.plan(sw) { plans[p.tool] = p } }
        emit(.switchPlans(plans))
        var sug: [AgentTool: SwitchSuggestion] = [:]
        for (_, v) in s.suggestions { if let x = ControlCoding.suggestion(v) { sug[x.tool] = x } }
        emit(.suggestions(sug))
        let flows = s.signIns.map(ControlCoding.flow)
        emit(.signIn(flows.last { $0.isOpen } ?? flows.last))
    }

    private func accountsReply(_ r: AccountsReply, emit: (PitWallEvent) -> Void) {
        if r.needsConfirm == true, let id = r.id, let nonce = r.nonce {
            let force = r.op == "forceMove"
            let title: String
            switch r.op {
            case "forceMove": title = "Move anyway"
            case "undoSwitch": title = "Switch back"
            case "setActive": title = "Change the account"
            default: title = "Switch accounts"
            }
            emit(.needsConfirm(PendingConfirm(requestId: id, kind: force ? .forceMove : .accounts, title: title,
                                              summary: r.summary, nonce: nonce)))
            return
        }
        if let id = r.id { accountRequests[id] = nil }
        if !r.ok, let e = r.error { emit(.notice(e)) }
    }

    // MARK: Outgoing

    func send(_ request: PitWallRequest) {
        switch request {
        case .subscribe(let on):
            out(.statusSubscribe, PowerWire.subscribe(on))
            out(.accountsSubscribe, AccountsWire.subscribe(on))
        case .answer(let sid, let role, let option, let since):
            guard let s = sessions[sid], let ref = s.ref else { return missing(sid) }
            var p: [String: JSONValue] = ["session": .string(ref), "statusAt": statusAt(s, since)]
            switch role {
            case .yes, .always, .no: p["choice"] = .string(role.rawValue)
            case .other:
                guard let option else { return }
                p["choice"] = .string("option"); p["option"] = .number(Double(option))
            }
            action("claude.answer", p)
        case .answerText(let sid, let text, let since):
            guard let s = sessions[sid], let ref = s.ref else { return missing(sid) }
            action("claude.answer", ["session": .string(ref), "statusAt": statusAt(s, since),
                                     "choice": .string("text"), "text": .string(text)])
        case .reply(let sid, let text):
            guard let ref = sessions[sid]?.ref else { return missing(sid) }
            // The helper types one line: newlines become spaces.
            let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            action("claude.send", ["session": .string(ref), "text": .string(line), "enter": .bool(true)])
        case .focus(let sid):
            guard let ref = sessions[sid]?.ref else { return missing(sid) }
            action("claude.focus", ["session": .string(ref)])
        case .transcript(let sid):
            guard let ref = sessions[sid]?.ref else { return }
            let id = action("claude.tail", ["session": .string(ref), "n": .number(20)])
            tails[id] = sid
        case .stop(let sid):
            guard let ref = sessions[sid]?.ref else { return missing(sid) }
            action("claude.stop", ["session": .string(ref)], confirm: true)
        case .newSession(_, let folder, let account):
            var p: [String: JSONValue] = [:]
            if let folder { p["dir"] = .string(folder) }
            if let account { p["account"] = .string(account) }
            action("claude.new", p)
        case .runAction(let rid, let aid, let params, let confirm):
            action(aid, params, confirm: confirm, id: rid)
        case .confirm(let pending):
            confirm(pending)
        case .switchAll(let rid, let tool, let to):
            accounts(.switchAll(tool.rawValue, target: to), id: rid)
        case .setActive(let rid, let tool, let account):
            accounts(.setActive(tool.rawValue, account), id: rid)
        case .cancelSwitch(let tool):
            accounts(.cancelSwitch(tool.rawValue))
        case .answerSuggestion(let rid, let tool, let accept):
            accounts(.answerSuggestion(tool.rawValue, accept: accept), id: rid)
        case .undoSwitch(let rid, let tool):
            accounts(.undoSwitch(tool.rawValue), id: rid)
        case .setOrder(let tool, let order):
            accounts(.setOrder(tool.rawValue, order))
        case .setIdleWait(let tool, let minutes):
            accounts(.setIdleWait(tool.rawValue, minutes: min(max(minutes, 1), 60)))
        case .setRoomFloor(let tool, let percent):
            accounts(.setRoomFloor(tool.rawValue, percent: min(max(percent, 0), 50)))
        case .setPin(let tool, let account):
            accounts(.setPin(tool.rawValue, account))
        case .prearm(let tool, let account):
            accounts(.prearm(tool.rawValue, account))
        case .requestLog:
            accounts(.log(100))
        case .forceMove(let rid, let tool, let sid):
            var r = AccountsRequest.forceMove(tool.rawValue, sessionId: sid)
            r.id = rid
            accountRequests[rid] = r
            accounts(r)
        case .setAutoSwitch(let tool, let mode):
            accounts(.setAutoSwitch(tool.rawValue, mode: mode.rawValue))
        case .setThreshold(let tool, let threshold, let preArm):
            let t = min(max(threshold, 50), 100)
            accounts(.setAutoSwitch(tool.rawValue, threshold: t, preArm: min(max(preArm, 50), t)))
        case .refreshAccounts:
            accounts(.refresh())
        case .signIn(let tool, let account):
            accounts(.signIn(tool.rawValue, account))
        case .cancelSignIn(let sid):
            accounts(.signInCancel(sid))
        case .signInInput(let sid, let text):
            out(.accountsSignInInput, AccountsWire.signInInput(sid, text))
        case .runRoutine(let rid, let routine, let params, let confirm):
            let r = RoutineRequestWire(id: rid, op: "run", routine: routine, params: params.isEmpty ? nil : params,
                                       confirm: confirm ? true : nil)
            routineRequests[rid] = r
            out(.routineRequest, RoutinesWire.request(r))
        case .cancelRoutine(let rid):
            // The host cancels by the run's own request id.
            out(.routineRequest, RoutinesWire.request(RoutineRequestWire(id: rid, op: "cancel")))
        case .refreshRoutines:
            out(.routineRequest, RoutinesWire.request(RoutineRequestWire(id: UUID().uuidString, op: "catalog")))
        case .upright(let on):
            action(on ? "upright.on" : "upright.off", [:])
        case .awaySubscribe(let on):
            out(.awaySubscribe, AwayWire.subscribe(on))
        case .awaySettings(let settings):
            out(.awaySettings, AwayWire.settings(settings))
        case .pushRegister(let r):
            out(.pushRegister, AwayWire.register(r))
        }
    }

    private func statusAt(_ s: AgentSession, _ since: Date?) -> JSONValue {
        .number(Double(ControlCoding.ms(since) ?? s.statusAt ?? 0))
    }

    private func missing(_ sid: String) {
        onEvent?(.notice("That session is no longer on the PC's list"))
    }

    @discardableResult
    private func action(_ name: String, _ params: [String: JSONValue], confirm: Bool = false, id: String = UUID().uuidString) -> String {
        let r = ActionRequestWire(id: id, action: name, params: params, confirm: confirm ? true : nil)
        actionRequests[id] = r
        out(.actionRequest, PowerWire.request(r))
        return id
    }

    /// Sends an accounts op. One the host answers with needsConfirm is kept
    /// by id, so the proof can be made when the nonce comes back.
    private func accounts(_ r: AccountsRequest, id: String? = nil) {
        var r = r
        if let id, !id.isEmpty { r.id = id }
        if r.needsProof && r.proof == nil { accountRequests[r.id] = r }
        out(.accountsRequest, AccountsWire.request(r))
    }

    /// The proof: HMAC over the host's nonce, the request id, the action and
    /// its params, keyed by the confirm key. The key comes only from its Face
    /// ID Keychain item, read with the LAContext the user passed Face ID on
    /// for this request (ConfirmAuthorizations); tests set keyOverride.
    private func confirm(_ p: PendingConfirm) {
        guard let nonce = Data(hex: p.nonce), nonce.count == 32 else { return }
        if let keyOverride { return sendProof(p, key: keyOverride, nonce: nonce) }
        guard let pairingKey = client?.pairingKey else {
            onEvent?(.notice("This connection can't make the Face ID proof (no pairing key)"))
            return
        }
        guard let ctx = ConfirmAuthorizations.take(p.requestId) else {
            onEvent?(.notice("Face ID didn't run for this request. Nothing was sent."))
            return
        }
        let reason = "Confirm \(p.title) on the PC"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let key = ConfirmKeyStore.load(pairingKey: pairingKey, context: ctx, reason: reason)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let key else {
                        self.onEvent?(.notice("Couldn't read the Face ID key. Nothing was sent."))
                        return
                    }
                    self.sendProof(p, key: key, nonce: nonce)
                }
            }
        }
    }

    private func sendProof(_ p: PendingConfirm, key: Data, nonce: Data) {
        switch p.kind {
        case .action:
            guard var r = actionRequests[p.requestId] else { return }
            let proof = ConfirmProof.proof(confirmKey: key, nonce: nonce, id: r.id, action: r.action, params: r.canonicalParams)
            r.nonce = p.nonce
            r.proof = proof.hexString
            r.confirm = true
            out(.actionRequest, PowerWire.request(r))
        case .forceMove, .accounts:
            guard var r = accountRequests.removeValue(forKey: p.requestId) else { return }
            let proof = ConfirmProof.proof(confirmKey: key, nonce: nonce, id: r.id, action: r.proofAction,
                                           params: r.proofParams)
            r.nonce = p.nonce
            r.proof = proof.hexString
            accounts(r)
        case .routine:
            guard var r = routineRequests[p.requestId] else { return }
            let proof = ConfirmProof.proof(confirmKey: key, nonce: nonce, id: r.id, action: r.proofAction, params: r.params ?? [:])
            r.nonce = p.nonce
            r.proof = proof.hexString
            r.confirm = nil
            out(.routineRequest, RoutinesWire.request(r))
        }
    }

    /// The JSON body of a framed message (the client frames by raw type).
    private func payload(of framed: Data) -> Data { framed.count > 5 ? framed.subdata(in: (framed.startIndex + 5)..<framed.endIndex) : Data() }
}

// MARK: - Raw framing

extension Framing {
    static func encode(rawType: UInt8, _ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 5)
        let len = UInt32(payload.count)
        out.append(contentsOf: [UInt8(truncatingIfNeeded: len >> 24), UInt8(truncatingIfNeeded: len >> 16),
                                UInt8(truncatingIfNeeded: len >> 8), UInt8(truncatingIfNeeded: len), rawType])
        out.append(payload)
        return out
    }

    /// Like `drain`, but keeps every frame with its raw type byte, so the
    /// client can route types this build doesn't name.
    static func drainRaw(_ buffer: inout Data) -> [(UInt8, Data)] {
        var frames: [(UInt8, Data)] = []
        while buffer.count >= 5 {
            let b = buffer.startIndex
            let len = UInt32(buffer[b]) << 24 | UInt32(buffer[b + 1]) << 16
                    | UInt32(buffer[b + 2]) << 8 | UInt32(buffer[b + 3])
            guard len <= 32 * 1024 * 1024 else { buffer.removeAll(); break }
            let total = 5 + Int(len)
            guard buffer.count >= total else { break }
            let type = buffer[b + 4]
            let payload = buffer.subdata(in: (b + 5)..<(b + total))
            buffer.removeSubrange(b..<(b + total))
            frames.append((type, payload))
        }
        return frames
    }
}
