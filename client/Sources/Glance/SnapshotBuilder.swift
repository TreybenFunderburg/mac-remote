import Foundation

extension PitWallStore {
    /// What the widgets show, from the store's current view of the PC. Short
    /// display strings only: a wait's command is clipped, a question is not
    /// copied (it may hold anything), and no session id or key leaves the app.
    func widgetSnapshot(connected: Bool, now: Date = Date()) -> WidgetSnapshot {
        let waits = waiting.prefix(WidgetSnapshot.maxWaits).map { s -> WidgetSnapshot.Wait in
            let summary: String
            switch s.waiting?.kind {
            case .permission?:
                let cmd = s.waiting?.command ?? s.waiting?.tool ?? ""
                summary = cmd.isEmpty ? "Wants to run something" : "Wants to run \(cmd)"
            case .input?: summary = "Asked a question"
            default: summary = "Needs you"
            }
            return WidgetSnapshot.Wait(name: s.name, summary: summary, since: s.waitStart)
        }
        func usage(_ a: AgentAccount) -> WidgetSnapshot.Usage {
            let w = a.windows.max { $0.pct < $1.pct }
            return WidgetSnapshot.Usage(label: label(a), pct: a.isMaxed ? max(100, a.peakPct) : a.peakPct,
                                        window: w?.label ?? "", resetsAt: w?.resetsAt, active: a.active)
        }
        let claude = accounts(.claude).filter(\.isSignedIn)
        let top = activeAccount(.claude) ?? claude.max { $0.peakPct < $1.peakPct }
        // Active first, then the most room left.
        let ranked = claude.sorted { ($0.active ? 0 : 1, $0.peakPct) < ($1.active ? 0 : 1, $1.peakPct) }
        let disks = (pc?.disks ?? []).map { WidgetSnapshot.Disk(label: Self.shortDisk($0.label), freeGiB: $0.freeGiB, totalGiB: $0.totalGiB) }
        let run = currentRun ?? runningRoutine
        return WidgetSnapshot(
            updatedAt: now, connected: connected, desktop: pc?.desktop,
            waitingCount: waiting.count, busyCount: busy.count, sessionCount: sessions.count,
            waits: Array(waits), top: top.map(usage), accounts: ranked.prefix(WidgetSnapshot.maxAccounts).map(usage),
            disks: disks, diskFloorGiB: DiskStatus.floorGiB,
            gameMode: pc?.wslMode.flatMap { $0 == .game ? true : ($0 == .night ? false : nil) },
            routine: run.map { WidgetSnapshot.Routine(label: $0.label, done: $0.doneCount, total: $0.steps.count, state: $0.state.rawValue) }
        ).clipped()
    }

    /// "Linux /" -> "Linux", "M: drive" -> "M:".
    static func shortDisk(_ label: String) -> String {
        if label.hasPrefix("Linux") { return "Linux" }
        if let r = label.range(of: " drive") { return String(label[..<r.lowerBound]) }
        return label
    }
}
