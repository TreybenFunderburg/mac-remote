#if DEBUG
import Foundation

/// Made-up data for previews, simulator screenshots and tests. Every name,
/// folder and number here is fake. Debug builds only: start the app with
/// `-pitwallMock YES` to use it with no PC.
@MainActor
final class MockPitWallSource: PitWallSource {
    var onEvent: ((PitWallEvent) -> Void)? {
        didSet { if onEvent != nil { publishAll() } }
    }
    let isAvailable = true
    var isConnected = true
    private(set) var sent: [PitWallRequest] = []
    private var sessions: [AgentSession]
    private let now = Date()

    init() {
        let n = Date()
        func ago(_ m: Double) -> Date { n.addingTimeInterval(-m * 60) }
        sessions = [
            AgentSession(id: "s-api", name: "api-refactor", tool: .claude, accountId: "c2", cwd: "~/dev/demo-app",
                         status: .waiting, statusSince: ago(4),
                         waiting: WaitingPrompt(kind: .permission, tool: "Bash", command: "npm test -- billing",
                                                question: "Do you want to proceed?",
                                                options: [PromptOption(number: 1, label: "Yes", role: .yes),
                                                          PromptOption(number: 2, label: "Yes, and don't ask again for npm test", role: .always),
                                                          PromptOption(number: 3, label: "No, and tell Claude what to do differently", role: .no)],
                                                since: ago(4)),
                         lastLine: "I'll start with the test that fails near midnight.", tab: .unique, ref: "4101:1", reopen: true),
            AgentSession(id: "s-ios", name: "ios-build", tool: .claude, accountId: "c2", cwd: "~/dev/demo-ios",
                         status: .waiting, statusSince: ago(12),
                         waiting: WaitingPrompt(kind: .input, tool: nil, command: nil,
                                                question: "Bump the build number to 19 before the archive?",
                                                options: [], since: ago(12)),
                         lastLine: "The build passed with one warning.", tab: .unique),
            AgentSession(id: "s-docs", name: "docs-sweep", tool: .claude, accountId: "c1", cwd: "~/dev/docs",
                         status: .busy, statusSince: ago(2), waiting: nil,
                         lastLine: "Rewriting the setup guide, 4 of 9 pages", tab: .unique),
            AgentSession(id: "s-night", name: "night-tests", tool: .claude, accountId: "c1", cwd: "~/dev/demo-app",
                         status: .busy, statusSince: ago(41), waiting: nil,
                         lastLine: "1,208 passed · integration next", tab: .unique),
            AgentSession(id: "s-land", name: "landing-page", tool: .codex, accountId: "x1", cwd: "~/dev/site",
                         status: .busy, statusSince: ago(6), waiting: nil,
                         lastLine: "Hero section compiles; checking mobile", tab: .ambiguous),
            AgentSession(id: "s-sync", name: "sync-worker", tool: .claude, accountId: "c1", cwd: "~/dev/worker",
                         status: .busy, statusSince: ago(9), waiting: nil,
                         lastLine: "Running the queue tests", tab: .unique),
            AgentSession(id: "s-cart", name: "web-checkout", tool: .claude, accountId: "c2", cwd: "~/dev/web",
                         status: .idle, statusSince: ago(20), waiting: nil,
                         lastLine: "Done · all 48 tests pass", tab: .unique, ref: "4107:1", reopen: false),
        ]
    }

    func send(_ request: PitWallRequest) {
        sent.append(request)
        switch request {
        case .answer(let id, _, _, _), .answerText(let id, _, _):
            if let i = sessions.firstIndex(where: { $0.id == id }) {
                sessions[i].status = .busy
                sessions[i].waiting = nil
                sessions[i].statusSince = Date()
                onEvent?(.sessionUpdated(sessions[i]))
            }
        case .transcript(let id):
            onEvent?(.transcript(TranscriptTail(sessionId: id, lines: Self.transcript)))
        case .runAction(let rid, "session.reopen", let params, _):
            onEvent?(.actionResult(ActionResult(actionId: "session.reopen", requestId: rid, state: "done", message: params["on"]?.bool == true ? "Reopens" : "Left closed")))
        case .runAction(let rid, let aid, _, let confirmed):
            if Self.catalog.first(where: { $0.id == aid })?.risk == .high, confirmed {
                // Like the host: a nonce first; the proof comes back as .confirm.
                onEvent?(.needsConfirm(PendingConfirm(requestId: rid, kind: .action, title: aid, summary: nil,
                                                      nonce: String(repeating: "ab", count: 32))))
            } else {
                onEvent?(.actionResult(ActionResult(actionId: aid, requestId: rid, state: "done", message: "Done",
                                                    lines: aid == "proc.top" ? Self.top : [])))
            }
        case .confirm(let p) where p.kind == .routine:
            if let r = pendingRoutines.removeValue(forKey: p.requestId) { play(r, id: p.requestId) }
        case .confirm(let p):
            onEvent?(.actionResult(ActionResult(actionId: p.title, requestId: p.requestId, state: "done", message: "Done")))
        case .requestLog:
            onEvent?(.accountsLog(Self.log(now: now)))
        case .setPin(.claude, let account):
            claudePin = account
            onEvent?(.accountsMeta(.claude, claudeMeta()))
        case .setRoomFloor(.claude, let percent):
            claudeFloor = Double(min(max(percent, 0), 50))
            onEvent?(.accountsMeta(.claude, claudeMeta()))
        case .awaySubscribe(let on):
            if on { onEvent?(.away(away)) }
        case .awaySettings(let settings):
            away.settings = settings
            onEvent?(.away(away))
        case .runRoutine(let rid, let routineId, _, _):
            guard let r = Self.routines.first(where: { $0.id == routineId }) else { return }
            if r.risk == .high {
                pendingRoutines[rid] = r
                onEvent?(.needsConfirm(PendingConfirm(requestId: rid, kind: .routine, title: r.label, summary: r.summary,
                                                      nonce: String(repeating: "cd", count: 32))))
            } else {
                play(r, id: rid)
            }
        case .refreshRoutines:
            onEvent?(.routines(Self.routines, errors: []))
        default:
            break
        }
    }

    /// Health, checklist and push for the Away screens. Placeholder values only.
    private lazy var away: AwaySnapshotWire = {
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        return AwaySnapshotWire(
            at: ms,
            health: AwayHealth(checkedAt: ms - 35_000, worst: "warn", items: [
                AwayHealthItem(id: "host", label: "Host", state: "ok", value: "up 3 d"),
                AwayHealthItem(id: "wsl", label: "WSL", state: "ok", value: "up"),
                AwayHealthItem(id: "tailscale", label: "Tailscale", state: "ok", value: "connected"),
                AwayHealthItem(id: "disk.M:", label: "M:", state: "warn", value: "31 GiB free", detail: "Floor 25 GiB"),
                AwayHealthItem(id: "disk.C:", label: "C:", state: "ok", value: "212 GiB free"),
                AwayHealthItem(id: "disk.linux", label: "Linux", state: "ok", value: "88 GiB free"),
                AwayHealthItem(id: "ram", label: "Memory", state: "ok", value: "41% used"),
                AwayHealthItem(id: "sessions", label: "Sessions", state: "ok", value: "7 running"),
                AwayHealthItem(id: "watchdog", label: "Mac watchdog", state: "ok", value: "synced 2m ago"),
            ]),
            checklist: [
                AwayCheckItem(id: "wu", label: "Windows Update paused", state: "warn", value: "not paused",
                              detail: "A forced restart could leave the PC at the sign-in screen.",
                              fix: AwayFix(action: "wu.pause", label: "Pause 5 weeks", params: ["days": .number(35)], risk: "medium")),
                AwayCheckItem(id: "tailscale.pc", label: "Tailscale key (PC)", state: "ok", value: "expires in 179 days"),
                AwayCheckItem(id: "tailscale.mac", label: "Tailscale key (Mac)", state: "bad", value: "expires in 18 days",
                              manual: "In the Tailscale admin console, open Machines, pick the Mac, and choose Disable key expiry."),
                AwayCheckItem(id: "rdp", label: "Remote Desktop backup", state: "ok", value: "on, Tailscale only"),
                AwayCheckItem(id: "power", label: "Never sleeps on power", state: "ok", value: "sleep off, hibernate off"),
                AwayCheckItem(id: "wol", label: "Wake-on-LAN", state: "warn", value: "off on the network adapter",
                              fix: AwayFix(action: "power.fix", label: "Turn on", risk: "medium")),
                AwayCheckItem(id: "accounts", label: "Accounts signed in", state: "ok", value: "7 of 7"),
                AwayCheckItem(id: "disk", label: "Disk free", state: "ok", value: "all above 25 GiB"),
                AwayCheckItem(id: "push", label: "Push alerts", state: "ok", value: "2 devices",
                              fix: AwayFix(action: "push.test", label: "Send a test", risk: "low")),
                AwayCheckItem(id: "watchdog", label: "Mac watchdog", state: "ok", value: "installed, synced"),
                AwayCheckItem(id: "update", label: "Self-update", state: "ok", value: "ready"),
                AwayCheckItem(id: "bios", label: "Power back on after an outage", state: "manual",
                              manual: "In the PC's BIOS, set Restore after AC power loss to Power On."),
            ],
            push: AwayPush(keyPresent: true, keyId: "ABCDE12345", devices: 2, lastSentAt: ms - 3_600_000),
            settings: AwaySettings(quietHours: AwayQuietHours(on: true, start: "22:30", end: "07:00")),
            watchdog: AwayWatchdog(host: "watchdog.example", port: 7789, installed: true, lastSyncAt: ms - 120_000),
            update: AwayUpdate(available: true, installed: "1.0.3", staged: nil,
                               last: AwayUpdate.Last(at: ms - 86_400_000, result: "applied", detail: "1.0.3"))
        )
    }()

    /// The pin and room floor set on the phone (mock only keeps them in memory).
    private var claudePin: String?
    private var claudeFloor: Double = 10

    /// Claude's meta, with `next` and its reason worked out by the same rule
    /// as the PC helper.
    private func claudeMeta() -> AccountsMeta {
        let list = Self.accounts(now: now).filter { $0.tool == .claude }
        let next = NextPick.best(list, roomFloor: claudeFloor, pin: claudePin, now: now)
        let iso = ISO8601DateFormatter()
        let reason = next.map {
            AccountsNextReason(account: $0.id, label: $0.label ?? "Claude \($0.index)",
                               why: claudePin == $0.id ? "pinned" : "soonestReset",
                               resetsAt: NextPick.weekReset($0, now: now).map(iso.string(from:)),
                               left: NextPick.room($0, now: now))
        }
        return AccountsMeta(autoSwitch: .ask, threshold: 100, preArm: 95, next: next?.id,
                            usageAt: now.addingTimeInterval(-120),
                            order: ["c6", "c2", "c3", "c9", "c11", "c1"], idleWaitMinutes: 10,
                            prearm: AccountsPrearm(account: "c6", ok: true,
                                                   at: iso.string(from: now.addingTimeInterval(-240)), method: "message"),
                            lastSwitch: AccountsLastSwitch(from: "c1", to: "c2", moved: 4, state: "done", canUndo: true,
                                                           undoUntil: iso.string(from: now.addingTimeInterval(5400))),
                            loginWarnings: 1, nextReason: reason, roomFloor: claudeFloor, pin: claudePin)
    }

    private var pendingRoutines: [String: RoutineItem] = [:]
    /// Seconds between mock steps (0 in tests = all at once).
    var stepDelay: Double = 0.7

    /// Plays a routine's steps like the host: each one running, then its result.
    private func play(_ r: RoutineItem, id: String) {
        let start = RoutineRun(id: id, routineId: r.id, label: r.label, state: .running, summary: nil, error: nil, steps: r.steps)
        let results = Self.stepResults
        Task { @MainActor [weak self] in
            var run = start
            for i in run.steps.indices {
                run.steps[i].state = .running
                self?.onEvent?(.routineRun(run))
                if let d = self?.stepDelay, d > 0 { try? await Task.sleep(for: .seconds(d)) }
                let (state, detail, lines) = results[run.steps[i].type] ?? (.ok, "Done", [])
                run.steps[i].state = state
                run.steps[i].detail = detail
                run.steps[i].lines = lines
            }
            let warns = run.steps.filter { $0.state == .warn }
            run.state = run.steps.contains { $0.state == .failed } ? .partial : .done
            run.summary = "\(run.steps.filter { $0.state == .ok || $0.state == .warn }.count) of \(run.steps.count) steps OK"
                + (warns.isEmpty ? "" : ", \(warns.count) warning\(warns.count == 1 ? "" : "s"): " + warns.map { "\($0.label): \($0.detail ?? "")" }.joined(separator: "; "))
            self?.onEvent?(.routineRun(run))
        }
    }

    static let stepResults: [String: (RoutineItem.Step.State, String, [String])] = [
        "wsl.mode": (.ok, "Night mode (14 GiB cap) is on", []),
        "check.disks": (.ok, "All drives above 25 GiB", ["Linux /: 112 GiB free", "M: drive: 38 GiB free", "C: drive: 476 GiB free"]),
        "check.sessions": (.warn, "2 sessions waiting", ["api-refactor: wants to run npm test -- billing", "ios-build: asked a question"]),
        "check.tailscale": (.ok, "Connected · key 62 days", []),
        "check.accounts": (.ok, "Claude 2 at 61%; 6 other accounts with room", []),
        "pc.lock": (.ok, "Locked", []),
        "report.sessions": (.ok, "7 sessions · 2 waiting · 4 busy", ["api-refactor: waiting 4m", "ios-build: waiting 12m", "docs-sweep: busy"]),
        "report.accounts": (.ok, "Claude 2 at 61%", ["Claude 2 (active): 5h 22% · Week 61%", "Claude 6: 5h 0% · Week 5%", "Claude 5: maxed"]),
        "report.disks": (.ok, "Tightest: M: drive 38 GiB", ["Linux /: 112 GiB free", "M: drive: 38 GiB free"]),
        "file.tail": (.ok, "15 lines", ["12:30Z release train passed, workers live", "Next: overnight index build at 06Z", "Test text sent to …[phone]"]),
        "storage.check": (.ok, "host and guest have at least 25 GiB free", []),
        "storage.report": (.ok, "Report only: nothing was deleted", ["Linux /: 112 GiB free of 1000", "M: drive: 38 GiB free of 1863", "~/dev/worktrees: 14 worktree folders, 3 untouched for 7+ days"]),
        "display.wake": (.ok, "Screen nudged awake", []),
        "wsl.restartReopen": (.ok, "WSL restarted and 6 sessions reopened in 3 min 40 s", ["restart task started", "6 sessions to reopen", "done: all tabs opened"]),
        "session.restart": (.failed, "Needs the accounts helper's session restart", []),
    ]

    static let routines: [RoutineItem] = {
        func st(_ id: String, _ type: String, _ label: String, _ risk: ActionRisk = .low) -> RoutineItem.Step {
            RoutineItem.Step(id: id, type: type, label: label, risk: risk)
        }
        return [
            RoutineItem(id: "away", label: "Away mode", summary: "Game mode off, checks, then lock", symbol: "figure.walk.departure",
                        risk: .medium, params: [],
                        steps: [st("s1", "wsl.mode", "Game mode off"), st("s2", "check.disks", "Disk floors"),
                                st("s3", "check.sessions", "Sessions up"), st("s4", "check.tailscale", "Tailscale"),
                                st("s5", "check.accounts", "Account room"), st("s6", "pc.lock", "Lock PC")],
                        available: true),
            RoutineItem(id: "game", label: "Game mode", summary: "WSL memory cap off", symbol: "gamecontroller", risk: .low, params: [],
                        steps: [st("s1", "wsl.mode", "Game mode on")], available: true),
            RoutineItem(id: "morning", label: "Morning check", summary: "Read only: sessions, accounts, disks, notes", symbol: "sun.max",
                        risk: .low, params: [],
                        steps: [st("s1", "report.sessions", "Sessions"), st("s2", "report.accounts", "Accounts"),
                                st("s3", "report.disks", "Disks"), st("s4", "file.tail", "Handoff notes")],
                        available: true),
            RoutineItem(id: "restart-session", label: "Restart stuck session", summary: "Resume it with Remote Control",
                        symbol: "arrow.triangle.2.circlepath", risk: .high,
                        params: [.init(name: "session", type: "sessionRef", label: "Session")],
                        steps: [st("s1", "session.restart", "Restart session", .high)],
                        available: false, reason: "Needs the accounts helper's session restart, which this PC doesn't have yet."),
            RoutineItem(id: "restart-wsl", label: "Restart WSL + reopen", summary: "Restarts WSL, then reopens every session whose Reopen switch is on",
                        symbol: "arrow.triangle.2.circlepath", risk: .high, params: [],
                        steps: [st("s1", "report.sessions", "Sessions before"), st("s2", "storage.check", "Storage check"),
                                st("s3", "wsl.restartReopen", "Restart and reopen", .high)],
                        available: true),
            RoutineItem(id: "cleanup", label: "Clean up", summary: "Storage check and report; deletes nothing", symbol: "internaldrive",
                        risk: .low, params: [],
                        steps: [st("s1", "storage.check", "Storage check"), st("s2", "storage.report", "Space report")],
                        available: true),
            RoutineItem(id: "wake", label: "Wake screen", summary: "Nudge the PC's display awake", symbol: "display", risk: .low, params: [],
                        steps: [st("s1", "display.wake", "Wake display")], available: true),
        ]
    }()

    private func publishAll() {
        onEvent?(.pc(Self.pc))
        onEvent?(.sessions(sessions))
        onEvent?(.accounts(Self.accounts(now: now)))
        onEvent?(.accountsMeta(.claude, claudeMeta()))
        onEvent?(.accountsMeta(.codex, AccountsMeta(autoSwitch: .ask, threshold: 95, preArm: 90, next: "x3",
                                                    usageAt: now.addingTimeInterval(-60))))
        onEvent?(.remoteLinks(sessions.filter { $0.tool == .claude }.enumerated().map { i, s in
            RemoteLink(sessionId: s.id, name: s.name, status: s.status.rawValue, account: s.accountId, accountLabel: nil,
                       remoteControl: i != 3, url: i != 3 ? "https://claude.ai/code/session_01DEMO\(i)" : nil)
        }))
        onEvent?(.actions(Self.catalog))
        onEvent?(.routines(Self.routines, errors: []))
        onEvent?(.catalogRefs(dirs: [PowerNamed(id: "dev", label: "~/dev"), PowerNamed(id: "app", label: "~/dev/demo-app")],
                              accounts: [PowerNamed(id: "root1", label: "Claude 1", provider: "claude"),
                                         PowerNamed(id: "root2", label: "Claude 2", provider: "claude")],
                              apps: [PowerNamed(id: "notepad", label: "Notepad")]))
    }

    static let pc = PCStatus(
        name: "Workstation", desktop: "awake", uptimeSec: 3 * 86400 + 4 * 3600,
        cpuPct: 23, cpuModel: "i7 · 16 cores", gpuPct: 12, gpuModel: "RTX 4070", gpuTempC: 48,
        ramUsedGB: 41.2, ramTotalGB: 64,
        disks: [DiskStatus(id: "linux", label: "Linux /", freeGiB: 112, totalGiB: 1000),
                DiskStatus(id: "m", label: "M: drive", freeGiB: 38, totalGiB: 1863)],
        wslMemUsedGB: 18.2, wslMemTotalGB: 32, wslMode: .night,
        services: [ServiceStatus(id: "tailscale", label: "Tailscale", level: .ok, detail: "Direct to this iPhone · key 62 days"),
                   ServiceStatus(id: "wu", label: "Windows Update", level: .warn, detail: "Restart pending · paused to Dec 29"),
                   ServiceStatus(id: "mac", label: "Mac", level: .ok, detail: "Reachable · 41 GiB free"),
                   ServiceStatus(id: "svc", label: "CWB Service", level: .ok, detail: "Running · sign-in screen ready")],
        alerts: nil, path: "direct")

    static func accounts(now: Date) -> [AgentAccount] {
        func days(_ d: Double) -> Date { now.addingTimeInterval(d * 86400) }
        var list: [AgentAccount] = []
        let claude: [(Double, Double, Int, Bool, AccountState)] = [
            (94, 61, 4, false, .ok), (12, 4, 3, true, .ok), (38, 10, 0, false, .ok), (71, 22, 0, false, .ok),
            (100, 100, 0, false, .limit), (5, 0, 0, false, .ok), (0, 0, 0, false, .reauth), (55, 30, 0, false, .ok),
            (20, 2, 0, false, .ok), (83, 41, 0, false, .stale), (9, 1, 0, false, .ok),
        ]
        for (i, c) in claude.enumerated() {
            list.append(AgentAccount(
                id: "c\(i + 1)", tool: .claude, index: i + 1, label: nil, state: c.4, plan: "Max 20x",
                // Where the numbers came from: mostly read on the PC; account 3's
                // tracker reading is two days old; account 4 is mixed.
                windows: [UsageWindow(key: "week", label: "Week", pct: c.0, resetsAt: days(Double(i % 5) + 1),
                                      from: i == 2 ? "tracker" : "pc",
                                      at: now.addingTimeInterval(i == 2 ? -2 * 86400 : -240)),
                          UsageWindow(key: "5h", label: "5 hours", pct: c.1, resetsAt: now.addingTimeInterval(7200),
                                      from: i == 2 || i == 3 ? "tracker" : "pc",
                                      at: now.addingTimeInterval(i == 2 ? -2 * 86400 : (i == 3 ? -3 * 3600 : -240)))],
                sessionCount: c.2, waitingCount: i == 0 ? 0 : (i == 1 ? 2 : 0), active: c.3,
                inUseByOther: i == 3, checkedAt: now.addingTimeInterval(-180)))
        }
        // Account 2 is the active one in this fake data; fix the counts to match.
        list[0].sessionCount = 3; list[0].waitingCount = 0
        list[1].sessionCount = 3; list[1].waitingCount = 2
        // Hosts may label accounts with their email (up to 64 characters):
        // made-up long ones, to prove the layouts wrap instead of clipping.
        list[1].label = "first.middle.lastname.longest-example+claude-max@example.com"
        list[5].label = "night-shift.example.account@example.org"
        // A maxed week shows when it resets (the helper's chip, as live).
        list[4].chip = "maxed"
        list[4].windows[0].resetsAt = days(2).addingTimeInterval(3600 * 3)
        // A login that ends soon warns 10 days ahead.
        list[2].loginExpiresAt = days(6)
        list[2].loginWarn = true
        for i in list.indices { list[i].hasRoom = list[i].isSignedIn && !list[i].isMaxed && list[i].inUseByOther != true }
        for (rank, id) in ["c6", "c2", "c3", "c9", "c11", "c1"].enumerated() {
            if let i = list.firstIndex(where: { $0.id == id }) { list[i].rank = rank }
        }
        for i in list.indices where !["c6", "c2", "c3", "c9", "c11", "c1"].contains(list[i].id) { list[i].rank = 6 + i }
        // Codex reports no usage windows, as live: the rows say so.
        list.append(AgentAccount(id: "x1", tool: .codex, index: 1, label: "codex.builder.example-address@example.net",
                                 state: .ok, plan: "Pro",
                                 windows: [], sessionCount: 1, waitingCount: 0, active: true, inUseByOther: false, checkedAt: now))
        list.append(AgentAccount(id: "x2", tool: .codex, index: 2, label: nil, state: .signedOut, plan: nil,
                                 windows: [], sessionCount: 0, waitingCount: 0, active: false, inUseByOther: false, checkedAt: nil))
        list.append(AgentAccount(id: "x3", tool: .codex, index: 3, label: nil, state: .ok, plan: "Plus",
                                 windows: [UsageWindow(key: "week", label: "Week", pct: 64, resetsAt: days(5))],
                                 sessionCount: 0, waitingCount: 0, active: false, inUseByOther: false, checkedAt: now))
        return list
    }

    static let catalog: [ActionItem] = [
        ActionItem(id: "claude.new", label: "New Claude", subtitle: "Pick a folder and account", group: "sessions", risk: .low, symbol: "asterisk",
                   params: [PowerParam(name: "dir", type: "dirRef"), PowerParam(name: "account", type: "accountRef", required: false),
                            PowerParam(name: "name", type: "text", required: false, maxLen: 40)]),
        ActionItem(id: "session.reopen", label: "Reopen after restart", subtitle: nil, group: "hidden", risk: .low, symbol: "arrow.clockwise",
                   params: [PowerParam(name: "session", type: "sessionRef"), PowerParam(name: "on", type: "bool")]),
        ActionItem(id: "claude.recent", label: "Recent sessions", subtitle: "Resume one", group: "sessions", risk: .low, symbol: "clock.arrow.circlepath"),
        ActionItem(id: "term.open", label: "New WSL terminal", subtitle: "Windows Terminal · Ubuntu", group: "sessions", risk: .low, symbol: "apple.terminal",
                   params: [PowerParam(name: "dir", type: "dirRef")]),
        ActionItem(id: "text.send", label: "Text box", subtitle: "Types into the focused window", group: "pc", risk: .low, symbol: "text.cursor",
                   params: [PowerParam(name: "text", type: "text", maxLen: 65536), PowerParam(name: "enter", type: "bool", required: false)]),
        ActionItem(id: "clip.pull", label: "Get PC clipboard", subtitle: nil, group: "pc", risk: .low, symbol: "clipboard"),
        ActionItem(id: "app.open", label: "Open app", subtitle: nil, group: "pc", risk: .low, symbol: "app.badge",
                   params: [PowerParam(name: "app", type: "appRef")]),
        ActionItem(id: "wsl.mode", label: "WSL memory mode", subtitle: "Night or Game", group: "wsl", risk: .low, symbol: "moon",
                   params: [PowerParam(name: "mode", type: "enum", options: ["game", "night"])]),
        ActionItem(id: "proc.top", label: "Top processes", subtitle: "By memory", group: "wsl", risk: .low, symbol: "list.number"),
        ActionItem(id: "wsl.restart", label: "Restart WSL", subtitle: "Every session closes", group: "wsl", risk: .high, symbol: "arrow.clockwise",
                   consequence: "Every WSL session closes. Sessions you want back must be resumed after."),
        ActionItem(id: "mac.check", label: "Check Mac", subtitle: "Reachable and free space", group: "status", risk: .low, symbol: "laptopcomputer"),
        ActionItem(id: "audit.tail", label: "Recent actions", subtitle: "From the host's log", group: "status", risk: .low, symbol: "list.bullet.rectangle"),
        ActionItem(id: "pc.lock", label: "Lock PC", subtitle: "The stream stays connected", group: "power", risk: .low, symbol: "lock"),
        ActionItem(id: "pc.restart", label: "Restart PC", subtitle: "You lose this app until sign-in", group: "power", risk: .high, symbol: "arrow.clockwise",
                   consequence: "The PC restarts and waits at the sign-in screen. This app reconnects after."),
        ActionItem(id: "pc.shutdown", label: "Shut down PC", subtitle: "No way to turn it on from here", group: "power", risk: .high, symbol: "power",
                   consequence: "The PC turns off. Nothing on this phone can turn it back on.", typedConfirm: "shutdown",
                   params: [PowerParam(name: "word", type: "enum", options: ["shutdown"])]),
    ]

    static func log(now: Date) -> [AccountsLogEntry] {
        let f = ISO8601DateFormatter()
        func at(_ m: Double) -> String { f.string(from: now.addingTimeInterval(-m * 60)) }
        let ok = ["process": true, "transcript": true, "remoteControl": true]
        return [
            AccountsLogEntry(ts: at(42), event: "switchStart", to: "c2", reason: "limit", initiator: "auto"),
            AccountsLogEntry(ts: at(42), result: "active", from: "c1", to: "c2"),
            AccountsLogEntry(ts: at(41), result: "moved", session: "api-refactor", from: "c1", to: "c2", seconds: 9, checks: ok),
            AccountsLogEntry(ts: at(41), result: "moved", session: "ios-build", from: "c1", to: "c2", seconds: 11, checks: ok),
            AccountsLogEntry(ts: at(40), result: "moved", session: "web-checkout", from: "c1", to: "c2", seconds: 8, checks: ok),
            AccountsLogEntry(ts: at(31), result: "moved", session: "night-tests", from: "c1", to: "c2", note: "waited for its turn to end",
                             seconds: 12, checks: ok),
            AccountsLogEntry(ts: at(31), event: "switchEnd", to: "c2", state: "done"),
        ]
    }

    static let top: [String] = [
        "pid: 4120 · name: node · rssMB: 1840", "pid: 3311 · name: claude · rssMB: 612", "pid: 2988 · name: python3 · rssMB: 240",
    ]

    static let transcript: [String] = [
        "● Bash(xcodebuild -scheme DemoApp build)",
        "  ⎿ Running for 1m 34s",
        "CompileSwift normal arm64 AppState.swift",
        "CompileSwift normal arm64 Session.swift",
        "CompileSwift normal arm64 BillingView.swift",
        "Link DemoApp (arm64)",
        "** BUILD SUCCEEDED ** [94.2 sec]",
        "",
        "● The build passed with one warning (var \"total\" was never mutated).",
        "  Should I bump the build number to 19 before the archive?",
    ]
}
#endif
