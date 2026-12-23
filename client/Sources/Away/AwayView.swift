import SwiftUI
import LocalAuthentication

// Away-ready screens (host-win/README-away.md): the Health card on the Wall,
// and the Away sheet with Power, Before trip and Alerts.

// MARK: - Health card (Wall)

/// Machine health from the host's checks, one row per check. Tap opens Away.
struct HealthCard: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter

    var body: some View {
        if let health = store.away?.health {
            let worst = AwayLevel(health.worst)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Health", dot: worst == .ok ? nil : worst.color, trailing: checked(health))
                Button { router.away = .trip } label: {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(headline(health)).font(.pitHeadline).foregroundStyle(worst == .ok ? Pit.ink : worst.ink)
                            Spacer()
                            HStack(spacing: 4) {
                                Text("Away").font(.pitCaption)
                                Image(systemName: "chevron.right").font(.caption.weight(.bold))
                            }
                            .foregroundStyle(Pit.ink3)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                            ForEach(health.items) { item in HealthTile(item: item) }
                        }
                    }
                    .padding(14)
                    .pitCard()
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Away: power, before trip and alerts")
            }
        }
    }

    private func headline(_ h: AwayHealth) -> String {
        let bad = h.items.filter { $0.level == .bad }.count
        let warn = h.items.filter { $0.level == .warn }.count
        if bad > 0 { return bad == 1 ? "1 check needs you" : "\(bad) checks need you" }
        if warn > 0 { return warn == 1 ? "1 to look at" : "\(warn) to look at" }
        return h.items.isEmpty ? "No checks yet" : "All clear"
    }

    private func checked(_ h: AwayHealth) -> String? {
        guard let ms = h.checkedAt, ms > 0 else { return nil }
        return "checked \(Date(timeIntervalSince1970: Double(ms) / 1000).shortAge()) ago"
    }
}

struct HealthTile: View {
    let item: AwayHealthItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(item.level == .ok ? Pit.ink2 : item.level.ink)
                .frame(width: 30, height: 30)
                .background(item.level == .ok ? Pit.surface3 : item.level.color.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.label).font(.pitCaption).foregroundStyle(Pit.ink2).lineLimit(1)
                Text(item.value ?? item.level.word).font(.pitFootnote.weight(.semibold))
                    .foregroundStyle(item.level == .ok ? Pit.ink : item.level.ink)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            StatusDot(color: item.level.color, size: 7)
        }
        .padding(8)
        .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.label): \(item.value ?? item.level.word), \(item.level.word)")
    }
}

// MARK: - Away sheet

struct AwayView: View {
    let initial: AwayPage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AwayContent(initial: initial)
                .navigationTitle("Away")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationBackground(Pit.surface1)
    }
}

/// The three pages; also pushed from Settings.
struct AwayContent: View {
    @EnvironmentObject var store: PitWallStore
    @State private var page: AwayPage
    @State private var confirm: ActionItem?

    init(initial: AwayPage) { _page = State(initialValue: initial) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PitSegmented(options: AwayPage.allCases.map { ($0, $0.title) }, selection: $page)
                switch page {
                case .power: PowerPage(confirm: $confirm)
                case .trip: TripPage(confirm: $confirm)
                case .alerts: AlertsPage()
                }
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .padding(20)
        }
        .scrollIndicators(.hidden)
        .background(Pit.surface1.ignoresSafeArea())
        .onAppear { store.wantAway(true) }
        .onDisappear { store.wantAway(false) }
        .sheet(item: $confirm) { ConfirmActionSheet(action: $0) }
    }
}

extension PitWallStore {
    /// The host's catalog entry for `id`, or a stand-in with the same risk so
    /// the confirm flow still applies (an older host just refuses it).
    func awayAction(_ id: String, label: String, risk: ActionRisk, preset: [String: JSONValue] = [:]) -> ActionItem {
        var item = actions.first { $0.id == id }
            ?? ActionItem(id: id, label: label, subtitle: nil, group: "away", risk: risk,
                          symbol: ControlCoding.symbols[id], consequence: ControlCoding.consequences[id])
        item.preset = preset
        if !preset.isEmpty { item.label = label }
        return item
    }
}

// MARK: Power

struct PowerPage: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var client: RemoteClient
    @Binding var confirm: ActionItem?

    private var online: Bool { client.status == .connected && store.isAvailable }

    private let rows: [(id: String, label: String, risk: ActionRisk, warning: String)] = [
        ("pc.restart", "Restart PC", .high, "Windows restarts. Sessions close; the app is back after sign-in or at the lock screen."),
        ("wsl.restart", "Restart WSL", .high, "Every Claude session closes and is reopened by the restart task."),
        ("host.restart", "Restart host", .high, "Only this remote host restarts. Sessions keep running; the app reconnects in seconds."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "PC", dot: online ? Pit.go : Pit.amber)
                HStack(spacing: 12) {
                    Image(systemName: online ? "pc" : "moon.zzz").font(.title2)
                        .foregroundStyle(online ? Pit.goInk : Pit.amberInk)
                        .frame(width: 48, height: 48)
                        .background((online ? Pit.go : Pit.amber).opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(online ? "Online" : "Not connected").font(.pitHeadline).foregroundStyle(Pit.ink)
                        Text(online ? uptime : "Wake it through the Mac watchdog below.")
                            .font(.pitFootnote).foregroundStyle(Pit.ink2)
                    }
                    Spacer()
                }
                .padding(14).pitCard()
            }
            WakeControl(prominent: !online)
            SectionHeader(title: "Restart")
            VStack(spacing: 0) {
                ForEach(rows, id: \.id) { r in
                    Button { confirm = store.awayAction(r.id, label: r.label, risk: r.risk) } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: ControlCoding.symbols[r.id] ?? "arrow.clockwise").font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Pit.redInk).frame(width: 36, height: 36)
                                .background(Pit.redWash, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(r.label).font(.pitTitle).foregroundStyle(Pit.ink)
                                    Spacer()
                                    RiskChip(risk: r.risk)
                                }
                                Label(r.warning, systemImage: "exclamationmark.triangle")
                                    .font(.pitFootnote).foregroundStyle(Pit.ink2)
                                    .labelStyle(WarningLabelStyle())
                            }
                        }
                        .padding(14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!online)
                    .opacity(online ? 1 : 0.45)
                    if r.id != rows.last?.id { Divider().overlay(Pit.hairline) }
                }
            }
            .pitCard()
            if !online {
                Text("Restarts need the PC connected. Wake it first.").font(.pitFootnote).foregroundStyle(Pit.ink3)
            }
        }
    }

    private var uptime: String {
        guard let up = store.pc?.uptimeSec else { return "Connected" }
        let d = Int(up) / 86400, h = (Int(up) % 86400) / 3600
        return d > 0 ? "Up \(d) d \(h) h" : "Up \(h) h"
    }
}

struct WarningLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            configuration.icon.foregroundStyle(Pit.amberInk).font(.caption)
            configuration.title
        }
    }
}

/// Wake PC through the Mac watchdog: Face ID, then the signed wake request.
/// Also shows what the watchdog sees. Works while the PC is off (the address
/// is remembered from the last snapshot).
struct WakeControl: View {
    var prominent: Bool
    @State private var status: WatchdogClient.Status?
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Mac watchdog", trailing: status?.checkedAt.map { "checked \($0.shortAge()) ago" })
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    StatusDot(color: color)
                    Text(statusLine).font(.pitSubhead).foregroundStyle(Pit.ink)
                    Spacer()
                    Button { Task { await refresh() } } label: {
                        Image(systemName: "arrow.clockwise").foregroundStyle(Pit.ink2).frame(width: Pit.minTarget, height: Pit.minTarget)
                    }
                    .accessibilityLabel("Ask the watchdog again")
                }
                if prominent {
                    Button { Task { await wake() } } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(Pit.onRed) } else { Image(systemName: "sunrise.fill") }
                            Text("Wake PC")
                            Image(systemName: "faceid")
                        }
                        .frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(RedButtonStyle())
                    .disabled(busy || !configured)
                } else {
                    Button { Task { await wake() } } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sunrise")
                            Text("Wake PC").font(.pitTitle)
                            Spacer()
                            Image(systemName: "faceid").foregroundStyle(Pit.ink3)
                        }
                        .padding(.horizontal, 14).frame(minHeight: 48)
                    }
                    .buttonStyle(PressStyle(fill: Pit.surface2))
                    .disabled(busy || !configured)
                }
                Text(message ?? (configured
                     ? "Sends Wake-on-LAN from the Mac, which shares the PC's network. The watchdog also wakes it by itself after 3 minutes offline."
                     : WatchdogClient.Failure.noWatchdog.errorDescription ?? ""))
                    .font(.pitFootnote).foregroundStyle(message == nil ? Pit.ink3 : Pit.amberInk)
            }
            .padding(14).pitCard()
        }
        .task { await refresh() }
    }

    private var configured: Bool {
        #if DEBUG
        if RootView.mockPitWall { return true }
        #endif
        return WatchdogClient.saved() != nil
    }

    private var color: Color {
        switch status?.pc {
        case "up": return Pit.go
        case "hostDown": return Pit.amber
        case "down": return Pit.red
        default: return Pit.idle
        }
    }

    private var statusLine: String {
        guard let s = status else { return configured ? "Asking the watchdog…" : "No watchdog yet" }
        let since = s.since.map { " for \($0.shortAge())" } ?? ""
        switch s.pc {
        case "up": return "Sees the PC up\(since)"
        case "hostDown": return "PC on, host not answering\(since)"
        case "down": return "PC offline\(since)"
        default: return "PC state unknown"
        }
    }

    private func refresh() async {
        #if DEBUG
        if RootView.mockPitWall {
            status = WatchdogClient.Status(pc: "up", since: Date().addingTimeInterval(-3 * 86400), checkedAt: Date().addingTimeInterval(-40))
            return
        }
        #endif
        guard let wd = WatchdogClient.saved() else { return }
        do { status = try await wd.call("status"); message = nil }
        catch { message = error.localizedDescription }
    }

    private func wake() async {
        guard let wd = WatchdogClient.saved() else { return }
        busy = true
        defer { busy = false }
        let ctx = LAContext()
        let ok = await withCheckedContinuation { c in
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Wake the PC") { ok, _ in c.resume(returning: ok) }
        }
        guard ok else { message = "Face ID didn't confirm. Nothing was sent."; Haptics.error(); return }
        do {
            let s = try await wd.call("wake")
            status = s
            message = "Wake sent. A PC that was off takes a minute or two to come back."
            Haptics.success()
        } catch {
            message = error.localizedDescription
            Haptics.error()
        }
    }
}

// MARK: Before trip

struct TripPage: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var client: RemoteClient
    @Binding var confirm: ActionItem?

    var body: some View {
        if let away = store.away, !away.checklist.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                summary(away)
                SectionHeader(title: "Checklist", trailing: "live from the PC")
                VStack(spacing: 10) {
                    ForEach(away.checklist) { item in CheckRow(item: item) { fix in run(fix) } }
                }
            }
        } else {
            Text(client.status == .connected ? "Waiting for the PC's checklist." : "Connect to the PC to see the checklist.")
                .font(.pitSubhead).foregroundStyle(Pit.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14).pitCard()
        }
    }

    private func summary(_ a: AwaySnapshotWire) -> some View {
        let total = a.checklist.count
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(a.readyCount)").font(.pitDisplayXL).foregroundStyle(a.readyCount == total ? Pit.goInk : Pit.ink)
                    .contentTransition(.numericText(value: Double(a.readyCount)))
                Text("of \(total) ready").font(.pitHeadline).foregroundStyle(Pit.ink2)
            }
            // One light per check, worst state colored: a race start gantry.
            HStack(spacing: 4) {
                ForEach(a.checklist) { item in
                    Capsule().fill(item.level.color.opacity(item.level == .ok ? 1 : 0.9)).frame(height: 8)
                }
            }
            .accessibilityHidden(true)
            Text(a.readyCount == total ? "Good to go. The PC can be left for weeks."
                 : "Fix what you can here; the one-time steps need a person once.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
        }
        .padding(16).pitCard()
    }

    private func run(_ fix: AwayFix) {
        let risk = ActionRisk(rawValue: fix.risk) ?? .high
        let item = store.awayAction(fix.action, label: fix.label, risk: risk, preset: fix.params)
        if risk == .low {
            store.run(item, params: fix.params)
            Haptics.light()
        } else {
            confirm = item
        }
    }
}

struct CheckRow: View {
    let item: AwayCheckItem
    let onFix: (AwayFix) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusDot(color: item.level.color)
                Text(item.label).font(.pitTitle).foregroundStyle(Pit.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(item.value ?? item.level.word).font(.pitFootnote.weight(.semibold))
                    .foregroundStyle(item.level == .ok ? Pit.ink2 : item.level.ink)
                    .multilineTextAlignment(.trailing)
            }
            if let d = item.detail {
                Text(d).font(.pitFootnote).foregroundStyle(Pit.ink2).padding(.leading, 18)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let fix = item.fix, item.level != .ok {
                Button { onFix(fix) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ControlCoding.symbols[fix.action] ?? "wrench.and.screwdriver")
                        Text(fix.label).font(.pitFootnote.weight(.semibold))
                        if fix.risk == "high" { Image(systemName: "faceid").font(.caption) }
                    }
                    .padding(.horizontal, 14).frame(minHeight: Pit.minTarget)
                }
                .buttonStyle(PressStyle(fill: Pit.redWash, foreground: Pit.redInk, radius: 22))
                .padding(.leading, 18)
            }
            if let manual = item.manual {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "hand.point.up.left").foregroundStyle(Pit.amberInk)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ONE-TIME STEP").font(.pitLabel).tracking(0.6).foregroundStyle(Pit.amberInk)
                        Text(manual).font(.pitFootnote).foregroundStyle(Pit.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Pit.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.leading, 18)
            }
        }
        .padding(14)
        .pitCard()
        .accessibilityElement(children: .contain)
    }
}

// MARK: Alerts

struct AlertsPage: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @State private var settings = AwaySettings()
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            pushStatus
            SectionHeader(title: "Quiet hours")
            VStack(spacing: 0) {
                Toggle(isOn: bind(\.quietHours.on)) {
                    row("Quiet hours", "Alerts still arrive, silently. Set in this phone's time zone.")
                }
                .tint(Pit.red).padding(14)
                if settings.quietHours.on {
                    Divider().overlay(Pit.hairline)
                    HStack {
                        DatePicker("From", selection: time(\.quietHours.start), displayedComponents: .hourAndMinute)
                        DatePicker("To", selection: time(\.quietHours.end), displayedComponents: .hourAndMinute)
                    }
                    .font(.pitSubhead).foregroundStyle(Pit.ink2).tint(Pit.red)
                    .padding(14)
                    Divider().overlay(Pit.hairline)
                    Toggle(isOn: bind(\.urgentInQuiet)) {
                        row("Urgent alerts ring anyway", "PC offline and a disk under the floor still make a sound.")
                    }
                    .tint(Pit.red).padding(14)
                }
            }
            .pitCard()
            SectionHeader(title: "Send me")
            VStack(spacing: 0) {
                ForEach(AwaySettings.kindOrder, id: \.self) { kind in
                    Toggle(isOn: kindBinding(kind)) { row(AwayKind.title(kind), AwayKind.detail(kind)) }
                        .tint(Pit.red).padding(14)
                    if kind != AwaySettings.kindOrder.last { Divider().overlay(Pit.hairline) }
                }
            }
            .pitCard()
        }
        .onAppear(perform: load)
        .onChange(of: store.away?.settings) { _, _ in if !loaded { load() } }
    }

    private var pushStatus: some View {
        let push = store.away?.push
        let level: AwayLevel = push == nil ? .unknown : (push!.keyPresent && push!.devices > 0 && push!.lastError == nil ? .ok
                                                         : (push!.keyPresent ? .warn : .bad))
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Push", dot: level == .ok ? Pit.go : level.color)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: level == .ok ? "bell.badge.fill" : "bell.slash").font(.title3)
                        .foregroundStyle(level.ink).frame(width: 44, height: 44)
                        .background(level.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(pushTitle(push)).font(.pitTitle).foregroundStyle(Pit.ink)
                        Text(pushDetail(push)).font(.pitFootnote).foregroundStyle(Pit.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        if let e = push?.lastError {
                            Text("Last error: \(e)").font(.pitFootnote).foregroundStyle(Pit.amberInk)
                        }
                    }
                }
                Button {
                    store.run(store.awayAction("push.test", label: "Send test push", risk: .low))
                    router.toast = "Test push: sent to the PC"
                    Haptics.light()
                } label: {
                    Label("Send test push", systemImage: "bell.badge").font(.pitTitle)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(PressStyle(fill: Pit.surface2))
                .disabled(push?.keyPresent != true)
            }
            .padding(14).pitCard()
        }
    }

    private func pushTitle(_ p: AwayPush?) -> String {
        guard let p else { return "Waiting for the PC" }
        if !p.keyPresent { return "Push key missing" }
        if p.devices == 0 { return "No phone registered yet" }
        return p.devices == 1 ? "On · 1 device" : "On · \(p.devices) devices"
    }

    private func pushDetail(_ p: AwayPush?) -> String {
        guard let p else { return "Connect to the PC to see push status." }
        if !p.keyPresent { return "The PC needs an Apple APNs key file once (see Before trip). Everything else works without it." }
        var s = store.pushTokenSent != nil ? "This phone is registered." : "This phone hasn't sent its token yet (allow notifications)."
        if let at = p.lastSentAt, at > 0 { s += " Last alert \(Date(timeIntervalSince1970: Double(at) / 1000).shortAge()) ago." }
        return s
    }

    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.pitTitle).foregroundStyle(Pit.ink)
            Text(detail).font(.pitFootnote).foregroundStyle(Pit.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func load() {
        guard let s = store.away?.settings else { return }
        settings = s
        loaded = true
    }

    private func commit(_ s: AwaySettings) {
        var s = s
        s.tz = TimeZone.current.identifier
        settings = s
        store.updateAwaySettings(s)
    }

    private func bind(_ path: WritableKeyPath<AwaySettings, Bool>) -> Binding<Bool> {
        Binding(get: { settings[keyPath: path] }, set: { v in var s = settings; s[keyPath: path] = v; commit(s) })
    }

    private func time(_ path: WritableKeyPath<AwaySettings, String>) -> Binding<Date> {
        Binding(get: { ClockText.date(settings[keyPath: path]) },
                set: { d in var s = settings; s[keyPath: path] = ClockText.text(d); commit(s) })
    }

    private func kindBinding(_ kind: String) -> Binding<Bool> {
        Binding(get: { settings.isOn(kind) }, set: { v in var s = settings; s.kinds[kind] = v; commit(s) })
    }
}
