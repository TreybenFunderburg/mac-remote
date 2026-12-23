import SwiftUI
import WidgetKit

// The widgets' faces. In both the widget extension (the real widgets) and
// the app (the debug widget gallery used for screenshots), so what the
// gallery shows is what the Home Screen shows.

enum WPal {
    static let canvas = Color(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0C / 255)
    static let surface = Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1F / 255)
    static let ink = Color(red: 0xF4 / 255, green: 0xF4 / 255, blue: 0xF2 / 255)
    static let ink2 = Color(red: 0xA6 / 255, green: 0xA6 / 255, blue: 0xAC / 255)
    static let ink3 = Color(red: 0x86 / 255, green: 0x86 / 255, blue: 0x8D / 255)
    static let red = Color(red: 0xE9 / 255, green: 0x03 / 255, blue: 0x25 / 255)
    static let redInk = Color(red: 1, green: 0x4A / 255, blue: 0x5D / 255)
    static let go = Color(red: 0x2F / 255, green: 0xD2 / 255, blue: 0x7A / 255)
    static let amber = Color(red: 1, green: 0xB2 / 255, blue: 0x24 / 255)

    static func usage(_ pct: Double) -> Color { pct >= 95 ? redInk : (pct >= 80 ? amber : go) }
}

/// Which link each widget opens.
enum WidgetLinks {
    static let waiting = DeepLink.tab(.waiting).url
    static let accounts = DeepLink.tab(.accounts).url
    static let wall = DeepLink.tab(.wall).url
}

/// "Seen 12 min ago" when the numbers are old or the app was offline.
struct FreshnessLine: View {
    let snap: WidgetSnapshot
    let now: Date
    var body: some View {
        if !snap.connected || snap.isStale(now: now) {
            Text("Seen \(WidgetSnapshot.ageWords(now.timeIntervalSince(snap.updatedAt))) ago")
                .font(.caption2).foregroundStyle(WPal.ink3).lineLimit(1)
        }
    }
}

struct NoSnapshotView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: "pc").font(.title3).foregroundStyle(WPal.ink2)
            Text("Open CWB Remote once while it's connected to the PC.")
                .font(.caption).foregroundStyle(WPal.ink2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: Waiting

struct WaitingWidgetView: View {
    let snap: WidgetSnapshot?
    let family: WidgetFamily
    var now: Date = Date()

    var body: some View {
        if let snap {
            switch family {
            case .accessoryRectangular: rectangular(snap)
            case .accessoryInline: Text(snap.waitingCount == 0 ? "Nothing waiting" : "\(snap.waitingCount) waiting")
            case .systemMedium, .systemLarge: medium(snap)
            default: small(snap)
            }
        } else if family == .accessoryRectangular || family == .accessoryInline {
            Text("CWB Remote")
        } else {
            NoSnapshotView()
        }
    }

    private func small(_ s: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: s.waitingCount > 0 ? "hand.raised.fill" : "checkmark.circle.fill")
                    .foregroundStyle(s.waitingCount > 0 ? WPal.redInk : WPal.go)
                Spacer()
                Text("\(s.busyCount) busy").font(.caption2).foregroundStyle(WPal.ink2)
            }
            Spacer(minLength: 0)
            Text("\(s.waitingCount)").font(.system(size: 44, weight: .black, design: .rounded)).foregroundStyle(WPal.ink)
                .contentTransition(.numericText()).minimumScaleFactor(0.6)
            Text(s.waitingCount == 1 ? "session waiting" : "sessions waiting").font(.caption.weight(.semibold)).foregroundStyle(WPal.ink2)
            if let w = s.waits.first {
                Text(w.name).font(.caption2).foregroundStyle(WPal.ink3).lineLimit(1).privacySensitive()
            }
            FreshnessLine(snap: s, now: now)
        }
    }

    private func medium(_ s: WidgetSnapshot) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(s.waitingCount)").font(.system(size: 44, weight: .black, design: .rounded)).foregroundStyle(WPal.ink)
                Text("waiting").font(.caption.weight(.semibold)).foregroundStyle(WPal.ink2)
                Spacer(minLength: 0)
                Text("\(s.busyCount) busy · \(s.sessionCount) total").font(.caption2).foregroundStyle(WPal.ink3)
                FreshnessLine(snap: s, now: now)
            }
            .frame(width: 92, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                if s.waits.isEmpty {
                    Label("Nothing needs you", systemImage: "checkmark.circle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(WPal.go)
                    Spacer(minLength: 0)
                } else {
                    ForEach(Array(s.waits.enumerated()), id: \.offset) { _, w in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack {
                                Text(w.name).font(.subheadline.weight(.semibold)).foregroundStyle(WPal.ink).lineLimit(1)
                                Spacer(minLength: 4)
                                if let since = w.since { Text(since, style: .relative).font(.caption2).foregroundStyle(WPal.ink3).lineLimit(1).frame(maxWidth: 70, alignment: .trailing) }
                            }
                            Text(w.summary).font(.caption).foregroundStyle(WPal.ink2).lineLimit(1)
                        }
                        .privacySensitive()
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func rectangular(_ s: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(s.waitingCount == 0 ? "Nothing waiting" : "\(s.waitingCount) waiting", systemImage: "hand.raised.fill")
                .font(.headline).widgetAccentable()
            if let w = s.waits.first {
                Text(w.name).font(.caption).lineLimit(1).privacySensitive()
            } else {
                Text("\(s.busyCount) busy").font(.caption)
            }
            if !s.connected || s.isStale(now: now) {
                Text("Seen \(WidgetSnapshot.ageWords(now.timeIntervalSince(s.updatedAt))) ago").font(.caption2).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Usage

struct UsageWidgetView: View {
    let snap: WidgetSnapshot?
    let family: WidgetFamily
    var now: Date = Date()

    var body: some View {
        switch family {
        case .accessoryCircular: circular
        default: small
        }
    }

    private var circular: some View {
        let pct = snap?.top?.pct ?? 0
        return Gauge(value: min(pct, 100), in: 0...100) {
            Text("Use")
        } currentValueLabel: {
            Text(snap?.top == nil ? "–" : "\(Int(pct.rounded()))")
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .widgetAccentable()
    }

    @ViewBuilder private var small: some View {
        if let s = snap, let top = s.top {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(top.label).font(.caption.weight(.semibold)).foregroundStyle(WPal.ink2).lineLimit(1).privacySensitive()
                    Spacer()
                    if top.active { Text("Active").font(.caption2.weight(.bold)).foregroundStyle(WPal.go) }
                }
                Gauge(value: min(top.pct, 100), in: 0...100) { EmptyView() } currentValueLabel: {
                    Text("\(Int(top.pct.rounded()))%").font(.system(.title2, design: .rounded).weight(.black))
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(WPal.usage(top.pct))
                .scaleEffect(1.25)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                Text(top.window.isEmpty ? "Usage" : "\(top.window) used").font(.caption2).foregroundStyle(WPal.ink3)
                if let room = s.accounts.filter({ !$0.active }).min(by: { $0.pct < $1.pct }) {
                    Text("Most room: \(room.label) \(Int(room.pct.rounded()))%").font(.caption2).foregroundStyle(WPal.ink2).lineLimit(1).privacySensitive()
                }
                FreshnessLine(snap: s, now: now)
            }
        } else {
            NoSnapshotView()
        }
    }
}

// MARK: PC

struct PCWidgetView: View {
    let snap: WidgetSnapshot?
    let family: WidgetFamily
    var now: Date = Date()

    var body: some View {
        if let s = snap {
            if family == .systemMedium { medium(s) } else { small(s) }
        } else {
            NoSnapshotView()
        }
    }

    private func online(_ s: WidgetSnapshot) -> Bool { s.connected && !s.isStale(now: now) }

    private func statusLine(_ s: WidgetSnapshot) -> some View {
        HStack(spacing: 6) {
            Circle().fill(online(s) ? WPal.go : WPal.ink3).frame(width: 8, height: 8)
            Text(online(s) ? desktopWord(s.desktop) : "Offline").font(.caption.weight(.semibold)).foregroundStyle(WPal.ink)
            Spacer(minLength: 0)
            if let g = s.gameMode {
                Image(systemName: g ? "gamecontroller.fill" : "moon.fill").font(.caption).foregroundStyle(g ? WPal.amber : WPal.ink2)
                    .accessibilityLabel(g ? "Game mode" : "Night mode")
            }
        }
    }

    private func desktopWord(_ d: String?) -> String {
        switch d {
        case "locked": return "Locked"
        case "secure": return "Sign-in screen"
        case "signedOut": return "Signed out"
        default: return "Online"
        }
    }

    private func diskRow(_ d: WidgetSnapshot.Disk, floor: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(d.label).font(.caption2.weight(.semibold)).foregroundStyle(WPal.ink2)
                Spacer()
                Text("\(Int(d.freeGiB.rounded())) GiB").font(.caption2.monospacedDigit()).foregroundStyle(d.freeGiB < floor ? WPal.redInk : WPal.ink)
            }
            ProgressView(value: d.totalGiB > 0 ? max(0, min(1, 1 - d.freeGiB / d.totalGiB)) : 0)
                .tint(d.freeGiB < floor ? WPal.redInk : (d.freeGiB < floor * 2 ? WPal.amber : WPal.go))
        }
    }

    private func small(_ s: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            statusLine(s)
            Spacer(minLength: 0)
            ForEach(Array(s.disks.prefix(2).enumerated()), id: \.offset) { _, d in diskRow(d, floor: s.diskFloorGiB) }
            if let r = s.routine { routineLine(r) } else { FreshnessLine(snap: s, now: now) }
        }
    }

    private func medium(_ s: WidgetSnapshot) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                statusLine(s)
                Spacer(minLength: 0)
                ForEach(Array(s.disks.prefix(3).enumerated()), id: \.offset) { _, d in diskRow(d, floor: s.diskFloorGiB) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("\(s.waitingCount) waiting", systemImage: "hand.raised.fill").font(.subheadline.weight(.semibold))
                    .foregroundStyle(s.waitingCount > 0 ? WPal.redInk : WPal.ink)
                Text("\(s.busyCount) busy · \(s.sessionCount) sessions").font(.caption).foregroundStyle(WPal.ink2)
                if let top = s.top {
                    HStack(spacing: 4) {
                        Text(top.label).privacySensitive()
                        Text("\(Int(top.pct.rounded()))%").foregroundStyle(WPal.usage(top.pct))
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(WPal.ink).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let r = s.routine { routineLine(r) } else { FreshnessLine(snap: s, now: now) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func routineLine(_ r: WidgetSnapshot.Routine) -> some View {
        HStack(spacing: 4) {
            Image(systemName: r.state == "running" ? "bolt.fill" : (r.state == "done" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                .foregroundStyle(r.state == "running" ? WPal.ink : (r.state == "done" ? WPal.go : WPal.amber))
            Text(r.state == "running" ? "\(r.label) \(r.done)/\(r.total)" : "\(r.label): \(r.state)").lineLimit(1)
        }
        .font(.caption2.weight(.semibold)).foregroundStyle(WPal.ink2)
    }
}

// MARK: Live Activity face

#if canImport(ActivityKit) && os(iOS)
struct PCTaskLockScreenView: View {
    let attributes: PCTaskAttributes
    let state: PCTaskAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: attributes.symbol).foregroundStyle(WPal.red)
                Text(attributes.title).font(.headline).foregroundStyle(WPal.ink).lineLimit(1)
                Spacer()
                Text("\(state.done)/\(state.total)").font(.subheadline.monospacedDigit()).foregroundStyle(WPal.ink2)
            }
            ProgressView(value: state.progress).tint(state.state == "running" || state.state == "done" ? WPal.go : WPal.amber)
            Text(state.finished ? (state.summary ?? state.state.capitalized) : (state.current.map { "Now: \($0)" } ?? "Starting"))
                .font(.caption).foregroundStyle(WPal.ink2).lineLimit(2)
        }
        .padding(16)
    }
}
#endif
