import SwiftUI

// Components shared by the Wall, Sessions, Accounts and the iPad panel
// (DESIGN.md section 5).

/// Account chip: Claude solid, Codex outlined. A long label (an email) keeps
/// its start and its domain: truncated in the middle, never clipped.
struct AccountChip: View {
    let label: String
    let tool: AgentTool

    var body: some View {
        Text(label)
            .font(.pitCaption)
            .foregroundStyle(Pit.ink2)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tool == .claude ? Pit.surface3 : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(tool == .codex ? Pit.hairline2 : .clear))
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 220, alignment: .leading)
    }
}

/// 6 pt usage bar: amber at 90%+, red at 100%.
struct UsageBar: View {
    let pct: Double
    var height: CGFloat = 6

    var color: Color { pct >= 100 ? Pit.red : (pct >= 90 ? Pit.amber : Pit.go) }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Pit.surface3)
                Capsule().fill(color).frame(width: max(height, g.size.width * min(pct, 100) / 100))
            }
        }
        .frame(height: height)
        .animation(Motion.std, value: pct)
        .accessibilityHidden(true)
    }
}

/// Dot plus round-trip in mono: green under 60 ms, amber under 150, red above.
struct HealthPill: View {
    @EnvironmentObject var client: RemoteClient
    var compact = false

    var color: Color {
        if case .reconnecting = client.status { return Pit.amber }
        guard let rtt = client.rttMs else { return client.status == .connected ? Pit.go : Pit.idle }
        return rtt < 60 ? Pit.go : (rtt < 150 ? Pit.amber : Pit.redInk)
    }

    var text: String {
        if case .reconnecting = client.status { return "–" }
        return client.rttMs.map { "\($0) ms" } ?? (client.status == .connected ? "live" : "off")
    }

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color)
            if !compact {
                Text(text).font(.pitMono).foregroundStyle(Pit.ink).monospacedDigit()
                    .contentTransition(.numericText())
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection \(color == Pit.go ? "good" : "slow"), \(text)")
    }
}

/// The one loud red band: shown only while something waits.
struct PitBoard: View {
    @EnvironmentObject var store: PitWallStore
    var onJump: (AgentSession) -> Void
    var onOpen: (AgentSession) -> Void
    var onReply: (AgentSession) -> Void

    var body: some View {
        let waits = store.waiting
        if let top = waits.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "flag.fill").font(.caption)
                    Text(waits.count == 1 ? "1 session needs you" : "\(waits.count) sessions need you")
                        .font(.pitSection).tracking(0.8).textCase(.uppercase)
                }
                .foregroundStyle(Pit.onRed.opacity(0.92))
                Text(top.waiting?.kind == .permission ? "\(top.name) wants to run" : "\(top.name) asked a question")
                    .font(.pitHeadline).foregroundStyle(Pit.onRed).lineLimit(2)
                HStack {
                    Text(top.waiting?.summary ?? "").font(.pitMono).lineLimit(2)
                    Spacer(minLength: 8)
                    Text(top.waitStart?.shortAge() ?? "").font(.pitMono).opacity(0.75)
                }
                .foregroundStyle(Pit.onRed)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                AnswerRow(session: top, onRedSurface: true, onJump: onJump, onReply: onReply)
                if waits.count > 1 {
                    Divider().overlay(Color.white.opacity(0.25))
                    Button { onOpen(waits[1]) } label: {
                        HStack {
                            StatusDot(color: .white, size: 6)
                            Text("\(waits[1].name): \(waits[1].waiting?.summary ?? "needs you")")
                                .font(.pitSubhead).lineLimit(1)
                            Spacer()
                            Text(waits[1].waitStart?.shortAge() ?? "").font(.pitMono)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .foregroundStyle(Pit.onRed)
                        .frame(minHeight: Pit.minTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Pit.red)
                    .overlay(SpeedStripes().opacity(0.13).clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous)))
            }
            .shadow(color: Pit.red.opacity(0.55), radius: 11, y: 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle").foregroundStyle(Pit.goInk)
                Text("All clear · \(store.sessions.count) sessions").font(.pitTitle).foregroundStyle(Pit.ink)
                Spacer()
            }
            .padding(16)
            .pitCard()
        }
    }
}

/// 1 Yes / 2 Always / 3 No and Jump in. The phone sends the meaning; the host
/// finds which numbered option it is in the live prompt.
struct AnswerRow: View {
    @EnvironmentObject var store: PitWallStore
    let session: AgentSession
    var onRedSurface = false
    /// Off where the screen already has its own Jump in button.
    var showJump = true
    var onJump: (AgentSession) -> Void
    var onReply: (AgentSession) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let prompt = session.waiting
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8))
                                                  : AnyLayout(HStackLayout(spacing: 8))
        layout {
            if prompt?.kind == .input || (prompt?.options.isEmpty == false && prompt?.option(.yes) == nil) {
                answer("Reply…", primary: false) { onReply(session) }
            } else {
                answer("1 Yes", primary: false) { store.answer(session, .yes); Haptics.success() }
                    .disabled(prompt?.options.isEmpty == false && prompt?.option(.yes) == nil)
                answer("2 Always", primary: false) { store.answer(session, .always); Haptics.success() }
                    .disabled(prompt?.options.isEmpty == false && prompt?.option(.always) == nil)
                answer("3 No", primary: false) { store.answer(session, .no); Haptics.success() }
            }
            if showJump { answer("Jump in", primary: true) { onJump(session) } }
        }
    }

    private func answer(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.pitTitle).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 46)
        }
        .buttonStyle(answerStyle(primary: primary))
        .accessibilityLabel(title.replacingOccurrences(of: "…", with: ""))
    }

    private func answerStyle(primary: Bool) -> PressStyle {
        if onRedSurface {
            return primary ? PressStyle(fill: .white, foreground: Pit.red)
                           : PressStyle(fill: Color.white.opacity(0.16), foreground: Pit.onRed)
        }
        return primary ? PressStyle(fill: Pit.red, pressedFill: Pit.redPress, foreground: Pit.onRed)
                       : PressStyle(fill: Pit.surface3, foreground: Pit.ink)
    }
}

/// Session row: 4 pt state flag, name, account chip, last line, age.
struct SessionRow: View {
    @EnvironmentObject var store: PitWallStore
    let session: AgentSession

    var flag: Color {
        switch session.status {
        case .waiting: return Pit.red
        case .busy: return Pit.go
        case .unknown: return Pit.amber
        default: return Pit.idle
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 2).fill(flag).frame(width: 4).frame(maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: session.tool.symbol).font(.caption).foregroundStyle(Pit.ink3)
                    Text(session.name).font(.pitTitle).foregroundStyle(Pit.ink).lineLimit(1).layoutPriority(1)
                    if let label = store.accountLabel(for: session) { AccountChip(label: label, tool: session.tool) }
                    if session.tab == .ambiguous {
                        Image(systemName: "exclamationmark.triangle").font(.caption).foregroundStyle(Pit.amberInk)
                            .accessibilityLabel("Two tabs share this name")
                    }
                }
                Text(subtitle).font(session.isWaiting ? .pitSubhead : .pitMono)
                    .foregroundStyle(session.isWaiting ? Pit.ink : Pit.ink2).lineLimit(2)
            }
            Spacer(minLength: 4)
            Text(session.waitStart?.shortAge() ?? "").font(.pitMono).foregroundStyle(Pit.ink3)
        }
        .padding(.vertical, 10).padding(.trailing, 14).padding(.leading, 0)
        .frame(minHeight: 66)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility)
    }

    private var subtitle: String {
        if let w = session.waiting { return w.summary }
        if session.status == .unknown { return "Status unknown" }
        return session.lastLine ?? session.cwd ?? ""
    }

    private var accessibility: String {
        let account = store.accountLabel(for: session).map { ", account \($0)" } ?? ""
        let state: String
        switch session.status {
        case .waiting:
            state = session.waiting?.kind == .input ? "asked a question" : "wants to run \(session.waiting?.summary ?? "")"
        case .busy: state = "working"
        case .idle, .shell: state = "idle"
        case .unknown: state = "status unknown"
        }
        let age = session.waitStart.map { ", \($0.shortAge()) ago" } ?? ""
        return "\(session.name)\(account), \(state)\(age)"
    }
}

/// Three parallel bars at the cursor angle of the app icon (header decoration only).
struct SpeedStripes: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                ForEach(0..<3) { i in
                    Rectangle()
                        .fill(Color.white.opacity([1, 0.62, 0.32][i]))
                        .frame(width: 22, height: h * 2.2)
                        .rotationEffect(.degrees(30))
                        .offset(x: w * 0.32 + CGFloat(i) * 40, y: 0)
                }
            }
            .frame(width: w, height: h)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The Wall's live status graphic, after app icon F: a radar whose blips are
/// the sessions (red waiting, green busy, grey idle). The sweep stops with
/// Reduce Motion.
struct RadarView: View {
    let sessions: [AgentSession]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { t in
            Canvas { ctx, size in
                let r = min(size.width, size.height) / 2
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let red = Pit.red
                // Rings and cross.
                for k in 1...3 {
                    let rr = r * CGFloat(k) / 3
                    ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                               with: .color(red.opacity(0.35)), lineWidth: 1)
                }
                var cross = Path()
                cross.move(to: CGPoint(x: c.x - r, y: c.y)); cross.addLine(to: CGPoint(x: c.x + r, y: c.y))
                cross.move(to: CGPoint(x: c.x, y: c.y - r)); cross.addLine(to: CGPoint(x: c.x, y: c.y + r))
                ctx.stroke(cross, with: .color(red.opacity(0.3)), lineWidth: 1)
                // Sweep.
                let angle = reduceMotion ? -0.8 : (t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 4) / 4) * 2 * .pi
                var wedge = Path()
                wedge.move(to: c)
                wedge.addArc(center: c, radius: r, startAngle: .radians(angle - 0.7), endAngle: .radians(angle), clockwise: false)
                wedge.closeSubpath()
                ctx.fill(wedge, with: .linearGradient(Gradient(colors: [red.opacity(0), red.opacity(0.55)]),
                                                     startPoint: CGPoint(x: c.x + r * cos(angle - 0.7), y: c.y + r * sin(angle - 0.7)),
                                                     endPoint: CGPoint(x: c.x + r * cos(angle), y: c.y + r * sin(angle))))
                var beam = Path()
                beam.move(to: c); beam.addLine(to: CGPoint(x: c.x + r * cos(angle), y: c.y + r * sin(angle)))
                ctx.stroke(beam, with: .color(Color(hex: 0xFF6A7A)), lineWidth: 1.5)
                // Blips.
                for s in sessions {
                    let h = Self.hash(s.id)
                    let a = Double(h % 360) * .pi / 180
                    let ring: CGFloat = s.isWaiting ? 0.82 : (s.isBusy ? 0.55 : 0.3)
                    let p = CGPoint(x: c.x + r * ring * cos(a), y: c.y + r * ring * sin(a))
                    let color: Color = s.isWaiting ? .white : (s.isBusy ? Pit.go : Pit.idle)
                    let size: CGFloat = s.isWaiting ? 7 : 5
                    if s.isWaiting {
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18)), with: .color(red.opacity(0.45)))
                    }
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)), with: .color(color))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)), with: .color(red))
            }
        }
        .accessibilityElement()
        .accessibilityLabel(label)
    }

    private var label: String {
        let w = sessions.filter(\.isWaiting).count, b = sessions.filter(\.isBusy).count
        return "Live status: \(b) working, \(w) waiting, \(sessions.count - w - b) idle"
    }

    /// Stable across launches (Swift's hashValue is seeded per process).
    static func hash(_ s: String) -> Int {
        var h: UInt32 = 2166136261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return Int(h % 100_000)
    }
}

/// Slide to confirm: the knob must reach 92% of the track.
struct SlideToConfirm: View {
    let title: String
    var faceID = false
    let onComplete: () -> Void
    @State private var offset: CGFloat = 0
    @State private var done = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { g in
            let knob: CGFloat = 56
            let maxX = g.size.width - knob - 8
            ZStack(alignment: .leading) {
                Capsule().fill(Pit.redWash).overlay(Capsule().strokeBorder(Pit.red.opacity(0.45)))
                HStack {
                    Spacer()
                    Text(title).font(.pitTitle).foregroundStyle(Pit.ink).opacity(1 - Double(offset / max(maxX, 1)))
                    Spacer()
                    if faceID { Image(systemName: "faceid").foregroundStyle(Pit.redInk).padding(.trailing, 18) }
                }
                Circle().fill(Pit.red).frame(width: knob, height: knob)
                    .overlay(Image(systemName: "chevron.right.2").font(.headline).foregroundStyle(Pit.onRed))
                    .offset(x: 4 + offset)
                    .gesture(DragGesture()
                        .onChanged { v in offset = min(max(0, v.translation.width), maxX) }
                        .onEnded { _ in
                            if offset >= maxX * 0.92 {
                                offset = maxX
                                done = true
                                Haptics.heavy()
                                onComplete()
                            } else {
                                withAnimation(Motion.std) { offset = 0 }
                            }
                        })
            }
        }
        .frame(height: 64)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(faceID ? "Asks for Face ID" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { Haptics.heavy(); onComplete() }
    }
}

/// Segmented control in Pit Wall colors (Ask / Auto / Off, filters).
struct PitSegmented<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                Button {
                    withAnimation(Motion.snap) { selection = value }
                    Haptics.selection()
                } label: {
                    Text(title).font(.pitCaption).lineLimit(1)
                        .foregroundStyle(selection == value ? Pit.ink : Pit.ink2)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(selection == value ? Pit.surface4 : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
