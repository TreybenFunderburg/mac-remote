import SwiftUI

/// Home: what needs you, then machine health, then tools. Works with no video:
/// everything comes from the control channel (DESIGN.md section 11).
struct WallView: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var router: PitRouter
    @EnvironmentObject var switcher: HostSwitcher
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { reader in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                WallHeader()
                    .stagger(0, appeared)
                if !store.isAvailable {
                    PanelUnavailable()
                }
                // Every saved machine, with its own status, once there are two.
                if switcher.hosts.count > 1 {
                    MachinesStrip()
                        .stagger(1, appeared)
                }
                AccountsStrip()
                    .stagger(1, appeared)
                PitBoard(onJump: router.jumpIn, onOpen: router.openSession, onReply: router.reply)
                    .stagger(2, appeared)
                HealthCard()
                    .id("health")
                    .stagger(3, appeared)
                TelemetryStrip()
                    .stagger(3, appeared)
                VitalsCard()
                    .stagger(4, appeared)
                StorageCard()
                ServicesCard()
                QuickRow()
            }
            .padding(.horizontal, Pit.margin)
            .padding(.bottom, 120)
        }
        .scrollIndicators(.hidden)
        #if DEBUG
        // `-pitHealth YES`: the Wall scrolled to the Health card (screenshots).
        .task {
            guard UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["pitHealth"] != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            reader.scrollTo("health", anchor: .top)
        }
        #endif
        }
        .background(Pit.canvas.ignoresSafeArea())
        .onAppear { store.wantAway(true) }
        .onDisappear { store.wantAway(false) }
        .onAppear {
            guard !appeared else { return }
            if reduceMotion { appeared = true } else { withAnimation(Motion.std) { appeared = true } }
        }
    }
}

private extension View {
    /// Sections rise 8 pt and fade in 60 ms apart, once per launch.
    func stagger(_ i: Int, _ on: Bool) -> some View {
        opacity(on ? 1 : 0)
            .offset(y: on ? 0 : 8)
            .animation(Motion.std.delay(Double(i) * 0.06), value: on)
    }
}

/// Carbon header: connection chip, PC name, state line, and the radar.
struct WallHeader: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var router: PitRouter
    @EnvironmentObject var switcher: HostSwitcher
    @Environment(\.hostCaps) private var caps

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RadarView(sessions: store.sessions)
                .frame(width: 150, height: 150)
                .opacity(0.9)
                .offset(x: 26, y: -6)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    connectionChip
                    if switcher.hosts.count > 1 { HostSwitcherPill() }
                    Spacer()
                    Button { router.showSettings = true } label: {
                        Image(systemName: "gearshape").font(.title3).foregroundStyle(Pit.ink2)
                            .frame(width: Pit.minTarget, height: Pit.minTarget)
                    }
                    .accessibilityLabel("Settings")
                }
                Text(store.pc?.name ?? client.hostInfo?.hostName ?? caps.noun)
                    .font(.pitDisplayXL).foregroundStyle(Pit.ink)
                    .lineLimit(2).minimumScaleFactor(0.85)
                    .padding(.trailing, 110)
                Text(stateLine).font(.pitSubhead).foregroundStyle(Pit.ink2)
            }
        }
        .padding(.top, 8)
    }

    private var connectionChip: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                StatusDot(color: online ? Pit.go : Pit.amber)
                Text(online ? "Online" : "Reconnecting").font(.pitCaption).foregroundStyle(online ? Pit.goInk : Pit.amberInk)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Pit.surface2, in: Capsule())
            HStack(spacing: 4) {
                Text((store.pc?.path ?? "direct").capitalized)
                if let rtt = client.rttMs { Text("· \(rtt) ms").contentTransition(.numericText()) }
            }
            .font(.pitMono).foregroundStyle(Pit.ink2)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Pit.surface2, in: Capsule())
        }
    }

    private var online: Bool {
        if case .reconnecting = client.status { return false }
        return true
    }

    private var stateLine: String {
        guard let pc = store.pc else { return "Waiting for the \(caps.noun)'s status" }
        var parts: [String] = []
        switch pc.desktop {
        case "locked": parts.append("Locked")
        case "secure": parts.append("Secure desktop")
        case "signedOut": parts.append("Signed out")
        default: parts.append("Awake · unlocked")
        }
        if let up = pc.uptimeSec {
            let d = Int(up) / 86400, h = (Int(up) % 86400) / 3600
            parts.append(d > 0 ? "up \(d) d \(h) h" : "up \(h) h")
        }
        return parts.joined(separator: " · ")
    }
}

/// The host doesn't send power-tools messages yet (or is a Mac).
struct PanelUnavailable: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(Pit.ink2)
            Text("This PC's host doesn't send sessions or status yet. The Screen tab works; the Wall fills in after the host update.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
        }
        .padding(14)
        .pitCard()
    }
}

/// Usage bars for the accounts, at the top of the Wall (Pro graft): the active
/// Claude and Codex accounts first, then the next best Claude account.
struct AccountsStrip: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter

    var body: some View {
        let rows = displayed
        if !rows.isEmpty {
            Button { router.tab = .accounts } label: {
                VStack(spacing: 10) {
                    ForEach(rows) { a in row(a) }
                }
                .padding(14)
                .pitCard()
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Accounts")
        }
    }

    private var displayed: [AgentAccount] {
        var out: [AgentAccount] = []
        if let c = store.activeAccount(.claude) { out.append(c) }
        if let next = store.bestAccount(.claude) { out.append(next) }
        if let x = store.activeAccount(.codex) { out.append(x) }
        return out
    }

    /// Label and numbers on one line, the bar under them: a long label (the
    /// account's email) gets the full width, wraps once, then loses its middle.
    private func row(_ a: AgentAccount) -> some View {
        let _ = store.labelsVersion
        let pct = a.week?.pct ?? a.peakPct
        let hasUsage = !a.windows.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: a.tool.symbol).font(.caption).foregroundStyle(Pit.ink3).frame(width: 16)
                Text(store.label(a)).font(.pitCaption).foregroundStyle(Pit.ink)
                    .lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                Text(a.active ? "Active" : "Next").font(.pitLabel).foregroundStyle(a.active ? Pit.redInk : Pit.ink3)
                    .fixedSize()
                Text(hasUsage ? "\(Int(pct))%" : "–").font(.pitMono).foregroundStyle(pct >= 90 ? Pit.amberInk : Pit.ink)
                    .fixedSize().frame(minWidth: 42, alignment: .trailing).contentTransition(.numericText(value: pct))
            }
            if hasUsage {
                UsageBar(pct: pct).padding(.leading, 24)
            } else {
                Text(UsageText.emptyReason(a) ?? "No usage data yet").font(.pitFootnote).foregroundStyle(Pit.ink3)
                    .padding(.leading, 24)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(store.label(a))\(a.active ? ", active" : ", next best"), "
                            + (hasUsage ? "\(Int(pct)) percent of the week used" : (UsageText.emptyReason(a) ?? "no usage data yet")))
    }
}

/// Busy, Waiting, Idle, and the active Claude account's weekly use.
struct TelemetryStrip: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let week = store.activeAccount(.claude)?.week?.pct ?? 0
        let cells: [(String, String, Color, SessionFilter?)] = [
            ("Busy", "\(store.busy.count)", Pit.goInk, .busy),
            ("Waiting", "\(store.waiting.count)", Pit.redInk, .waiting),
            ("Idle", "\(store.idle.count)", Pit.ink, .idle),
            // The account's name (often its email) is in the strip above; a
            // quarter-width cell can't hold it.
            ("Claude week", "\(Int(week))%", week >= 90 ? Pit.amberInk : Pit.ink, nil),
        ]
        let columns = typeSize.isAccessibilitySize ? 2 : 4
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: columns), spacing: 0) {
            ForEach(cells.indices, id: \.self) { i in
                Button {
                    if let f = cells[i].3 { router.showSessions(f) } else { router.tab = .accounts }
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(cells[i].0).font(.pitCaption).foregroundStyle(Pit.ink3).lineLimit(1).minimumScaleFactor(0.8)
                        Text(cells[i].1).font(.pitNumber).foregroundStyle(cells[i].2)
                            .contentTransition(.numericText())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .overlay(alignment: .leading) {
                        if i % columns != 0 { Rectangle().fill(Pit.hairline).frame(width: 1) }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(cells[i].0): \(cells[i].1)")
            }
        }
        .pitCard()
    }
}

struct VitalsCard: View {
    @EnvironmentObject var store: PitWallStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Vitals", trailing: "every 2 s")
            VStack(spacing: 0) {
                vital("CPU", store.pc?.cpuPct, store.pc?.cpuModel ?? "")
                Divider().overlay(Pit.hairline)
                vital("GPU", store.pc?.gpuPct, [store.pc?.gpuModel, store.pc?.gpuTempC.map { "\(Int($0))°C" }]
                    .compactMap { $0 }.joined(separator: " · "))
                Divider().overlay(Pit.hairline)
                let ram = store.pc.flatMap { pc in pc.ramUsedGB.flatMap { u in pc.ramTotalGB.map { u / $0 * 100 } } }
                vital("RAM", ram, store.pc.map { String(format: "%.1f of %.0f GB", $0.ramUsedGB ?? 0, $0.ramTotalGB ?? 0) } ?? "")
            }
            .pitCard()
        }
    }

    private func vital(_ label: String, _ pct: Double?, _ subtitle: String) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.pitLabel).tracking(0.8).foregroundStyle(Pit.ink3).frame(width: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                UsageBar(pct: pct ?? 0)
                Text(subtitle).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(pct.map { "\(Int($0))" } ?? "–").font(.pitNumberS).foregroundStyle(Pit.ink)
                    .contentTransition(.numericText(value: pct ?? 0))
                Text("%").font(.pitCaption).foregroundStyle(Pit.ink3)
            }
            .frame(width: 56, alignment: .trailing)
        }
        .padding(14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(pct.map { "\(Int($0)) percent" } ?? "unknown"), \(subtitle)")
    }
}

struct StorageCard: View {
    @EnvironmentObject var store: PitWallStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Storage", trailing: "floor 25 GiB on both")
            VStack(spacing: 0) {
                ForEach(store.pc?.disks ?? []) { d in
                    disk(d)
                    Divider().overlay(Pit.hairline)
                }
                wsl
            }
            .pitCard()
        }
    }

    private func disk(_ d: DiskStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "internaldrive").foregroundStyle(Pit.ink2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.label).font(.pitTitle).foregroundStyle(Pit.ink)
                    if d.level != .ok {
                        Text(d.level == .bad ? "Under the 25 GiB floor · free space now" : "Under 50 GiB · trim the VHD")
                            .font(.pitFootnote).foregroundStyle(d.level == .bad ? Pit.redInk : Pit.amberInk)
                    }
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(Int(d.freeGiB))").font(.pitNumberS)
                        .foregroundStyle(d.level == .ok ? Pit.ink : (d.level == .bad ? Pit.redInk : Pit.amberInk))
                        .contentTransition(.numericText(value: d.freeGiB))
                    Text("GiB").font(.pitCaption).foregroundStyle(Pit.ink3)
                }
            }
            FloorBar(free: d.freeGiB, total: d.totalGiB)
        }
        .padding(14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(d.label), \(Int(d.freeGiB)) gibibytes free\(d.level == .ok ? "" : ", low")")
    }

    @ViewBuilder
    private var wsl: some View {
        if let used = store.pc?.wslMemUsedGB, let total = store.pc?.wslMemTotalGB {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "memorychip").foregroundStyle(Pit.ink2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("WSL memory").font(.pitTitle).foregroundStyle(Pit.ink)
                        Text(String(format: "%.1f of %.0f GB", used, total)).font(.pitFootnote).foregroundStyle(Pit.ink2)
                    }
                    Spacer()
                    WSLModeSwitch(mode: store.pc?.wslMode ?? .unknown)
                }
                UsageBar(pct: used / max(total, 1) * 100)
            }
            .padding(14)
        }
    }
}

/// Free space bar with the 25 GiB floor tick (2 pt red line, 4 pt taller).
struct FloorBar: View {
    let free: Double
    let total: Double

    var body: some View {
        GeometryReader { g in
            let usedFrac = total > 0 ? (total - free) / total : 0
            let floorX = total > 0 ? g.size.width * (1 - DiskStatus.floorGiB / total) : g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Pit.surface3).frame(height: 6)
                Capsule().fill(free < 25 ? Pit.red : (free < 50 ? Pit.amber : Pit.go))
                    .frame(width: max(6, g.size.width * usedFrac), height: 6)
                Rectangle().fill(Pit.red).frame(width: 2, height: 10).offset(x: floorX - 1)
            }
            .frame(height: 10)
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }
}

/// Night / Game: changes the cwb.slice memory limit; the value is read back.
struct WSLModeSwitch: View {
    @EnvironmentObject var store: PitWallStore
    let mode: WSLMode

    var body: some View {
        HStack(spacing: 2) {
            option(.night, "Night", "moon")
            option(.game, "Game", "gamecontroller")
        }
        .padding(3)
        .background(Pit.surface2, in: Capsule())
    }

    private func option(_ m: WSLMode, _ title: String, _ symbol: String) -> some View {
        Button {
            if let action = store.actions.first(where: { $0.id == "wsl.mode" }) { store.run(action, params: ["mode": .string(m.rawValue)]) }
            Haptics.selection()
        } label: {
            Label(title, systemImage: symbol).font(.pitCaption)
                .foregroundStyle(mode == m ? Pit.ink : Pit.ink2)
                .padding(.horizontal, 10).frame(minHeight: 44)
                .background(mode == m ? Pit.surface4 : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mode == m ? .isSelected : [])
    }
}

struct ServicesCard: View {
    @EnvironmentObject var store: PitWallStore

    var body: some View {
        let services = store.pc?.services ?? []
        if !services.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Services")
                VStack(spacing: 0) {
                    ForEach(services) { s in
                        HStack(spacing: 12) {
                            Image(systemName: icon(s.id)).foregroundStyle(Pit.ink2).frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.label).font(.pitTitle).foregroundStyle(Pit.ink)
                                Text(s.detail).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(2)
                            }
                            Spacer()
                            StatusDot(color: s.level == .ok ? Pit.go : (s.level == .warn ? Pit.amber : Pit.redInk))
                            if s.level != .ok { Image(systemName: "chevron.right").font(.caption).foregroundStyle(Pit.ink3) }
                        }
                        .padding(14)
                        .frame(minHeight: 60)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(s.label), \(s.level == .ok ? "good" : (s.level == .warn ? "warning" : "problem")), \(s.detail)")
                        if s.id != services.last?.id { Divider().overlay(Pit.hairline) }
                    }
                }
                .pitCard()
            }
        }
    }

    private func icon(_ id: String) -> String {
        switch id {
        case "tailscale": return "network"
        case "wu": return "arrow.down.circle"
        case "mac": return "laptopcomputer"
        case "svc": return "lock"
        default: return "gearshape"
        }
    }
}

/// Four tiles from the actions config; the text box is the red one.
struct QuickRow: View {
    @EnvironmentObject var router: PitRouter
    @EnvironmentObject var client: RemoteClient

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Quick")
            HStack(spacing: 10) {
                tile("Text box", "mic", red: true) { router.compose(nil) }
                tile("Clipboard", "doc.on.clipboard") { client.sendClipboardToHost() }
                tile("Screenshot", "camera.viewfinder") { router.runAction("shot.take") }
                tile("Lock PC", "lock") { router.runAction("pc.lock") }
            }
        }
    }

    private func tile(_ title: String, _ symbol: String, red: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title3)
                    .foregroundStyle(red ? Pit.onRed : Pit.ink)
                    .frame(width: 40, height: 40)
                    .background(red ? Pit.red : Pit.surface3, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(title).font(.pitCaption).foregroundStyle(Pit.ink).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 88)
        }
        .buttonStyle(PressStyle(fill: Pit.surface1, radius: Pit.rContainer))
        .overlay(RoundedRectangle(cornerRadius: Pit.rContainer).strokeBorder(Pit.hairline))
    }
}
