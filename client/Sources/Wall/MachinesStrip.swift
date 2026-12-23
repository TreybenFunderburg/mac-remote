import SwiftUI

/// Every saved machine on the Wall: the one on screen, and the others with
/// their own status from a control channel. Tap one to switch to it.
struct MachinesStrip: View {
    @EnvironmentObject var switcher: HostSwitcher
    @EnvironmentObject var store: PitWallStore
    @Environment(\.hostCaps) private var caps
    @State private var pairing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Machines", trailing: switcher.waitingElsewhere > 0 ? "\(switcher.waitingElsewhere) waiting elsewhere" : nil)
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(switcher.hosts) { h in card(h) }
                    addCard
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
        }
        .sheet(isPresented: $pairing) {
            PairingScannerSheet { text in switcher.addPaired(text) }
        }
    }

    private func card(_ h: SwitcherHost) -> some View {
        let active = h.id == switcher.activeId
        let switching = h.id == switcher.switchingTo
        let peek = switcher.peeks[h.id] ?? PeekSummary()
        let (dot, word) = state(h, active: active, switching: switching, peek: peek)
        return Button {
            guard !active else { return }
            Haptics.selection()
            switcher.select(h.id)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: h.platform.symbol).font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(active ? Pit.redInk : Pit.ink2)
                    Text(h.label).font(.pitTitle).foregroundStyle(Pit.ink)
                    Spacer(minLength: 4)
                    if switching { ProgressView().controlSize(.small) }
                }
                HStack(spacing: 6) {
                    StatusDot(color: dot)
                    Text(word).font(.pitCaption).foregroundStyle(Pit.ink2)
                }
                Text(active ? activeLine : (h.v2 ? peek.line : "Original Mac host: no status"))
                    .font(.pitFootnote).foregroundStyle(Pit.ink3)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .frame(width: 190, alignment: .topLeading)
            .frame(minHeight: 112, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous)
                .fill(active ? Pit.redWash : Pit.surface1))
            .overlay(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous)
                .strokeBorder(active ? Pit.red.opacity(0.6) : Pit.hairline, lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if !active && peek.waiting > 0 {
                    Text("\(peek.waiting)").font(.system(size: 11, weight: .bold)).foregroundStyle(Pit.onRed)
                        .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 20)
                        .background(Pit.red, in: Capsule())
                        .offset(x: 6, y: -6)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(switcher.switchingTo != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(h.label), \(word). \(active ? activeLine : peek.line)")
        .accessibilityHint(active ? "On screen now" : "Switches to this machine")
        .accessibilityAddTraits(active ? .isSelected : .isButton)
    }

    private var addCard: some View {
        Button { pairing = true } label: {
            VStack(spacing: 8) {
                Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                Text("Pair a machine").font(.pitCaption)
            }
            .foregroundStyle(Pit.ink2)
            .frame(width: 120, height: 112)
            .background(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous)
                .strokeBorder(Pit.hairline2, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pair another machine")
        .accessibilityHint("Scan the pairing QR code it shows")
    }

    private var activeLine: String {
        var parts: [String] = []
        let w = store.waiting.count
        if w > 0 { parts.append("\(w) need\(w == 1 ? "s" : "") you") }
        let busy = store.sessions.filter { $0.status == .busy }.count
        if busy > 0 { parts.append("\(busy) busy") }
        if let cpu = store.pc?.cpuPct { parts.append("CPU \(Int(cpu.rounded()))%") }
        return parts.isEmpty ? "On screen" : parts.joined(separator: " · ")
    }

    private func state(_ h: SwitcherHost, active: Bool, switching: Bool, peek: PeekSummary) -> (Color, String) {
        if active { return (Pit.go, "On screen") }
        if switching { return (Pit.amber, "Connecting") }
        switch peek.state {
        case .online: return (peek.waiting > 0 ? Pit.red : Pit.go, "Online")
        case .connecting, .unknown: return (Pit.idle, "Checking")
        case .offline: return (Pit.amber, "Offline")
        case .rejected: return (Pit.redInk, "Pair again")
        }
    }
}

/// The header's machine pill: which one is on screen, and a menu to switch.
struct HostSwitcherPill: View {
    @EnvironmentObject var switcher: HostSwitcher
    @Environment(\.hostCaps) private var caps

    var body: some View {
        Menu {
            ForEach(switcher.hosts) { h in
                Button {
                    switcher.select(h.id)
                } label: {
                    Label(h.id == switcher.activeId ? "\(h.label) (on screen)" : h.label, systemImage: h.platform.symbol)
                }
                .disabled(h.id == switcher.activeId)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: (switcher.active?.platform ?? caps.platform).symbol)
                Text(switcher.active?.label ?? caps.noun)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .font(.pitCaption).foregroundStyle(Pit.ink)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Pit.surface2, in: Capsule())
            .overlay(alignment: .topTrailing) {
                if switcher.waitingElsewhere > 0 {
                    Circle().fill(Pit.red).frame(width: 8, height: 8).offset(x: 2, y: -2)
                }
            }
            .frame(minHeight: Pit.minTarget)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Machine: \(switcher.active?.label ?? caps.noun)")
        .accessibilityHint(switcher.waitingElsewhere > 0 ? "\(switcher.waitingElsewhere) waiting on another machine" : "Switch machines")
    }
}

/// Shown over the Pit Wall while it connects to another machine.
struct SwitchingBanner: View {
    let label: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Switching to the \(label)…").font(.pitFootnote.weight(.medium)).foregroundStyle(Pit.ink)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .pitGlass(Capsule())
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }
}
