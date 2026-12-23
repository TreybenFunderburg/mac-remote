import SwiftUI

/// Every Claude and Codex session, waits first, with answers inline
/// (DESIGN.md section 12).
struct SessionsView: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @State private var showNew = false

    var body: some View {
        NavigationStack(path: $router.sessionPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Sessions").font(.pitTitleXL).foregroundStyle(Pit.ink)
                        Spacer()
                        Button { showNew = true } label: {
                            Label("New", systemImage: "plus").font(.pitTitle)
                                .padding(.horizontal, 14).frame(minHeight: Pit.minTarget)
                        }
                        .buttonStyle(PressStyle(fill: Pit.redWash, foreground: Pit.redInk))
                    }
                    PitSegmented(options: SessionFilter.allCases.map { ($0, "\($0.title) \(count($0))") },
                                 selection: $router.sessionFilter)
                    SwitchBanner(tool: .claude)
                    list
                }
                .padding(.horizontal, Pit.margin)
                .padding(.top, 8)
                .padding(.bottom, 120)
            }
            .scrollIndicators(.hidden)
            .background(Pit.canvas.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: String.self) { id in SessionDetailView(sessionId: id) }
        }
        .sheet(isPresented: $showNew) { NewSessionSheet() }
    }

    private func count(_ f: SessionFilter) -> Int {
        switch f {
        case .all: return store.sessions.count
        case .waiting: return store.waiting.count
        case .busy: return store.busy.count
        case .idle: return store.idle.count
        }
    }

    @ViewBuilder
    private var list: some View {
        let f = router.sessionFilter
        if store.sessions.isEmpty {
            Text(store.isAvailable ? "No sessions are running on the PC." : "Sessions show here once the PC's host sends them.")
                .font(.pitSubhead).foregroundStyle(Pit.ink2)
                .frame(maxWidth: .infinity, alignment: .leading).padding(16).pitCard()
        }
        if f == .all || f == .waiting, !store.waiting.isEmpty {
            SectionHeader(title: "Needs you", dot: Pit.red)
            ForEach(Array(store.waiting.enumerated()), id: \.element.id) { i, s in
                if i == 0 { PermissionCard(session: s) } else { row(s) }
            }
        }
        if f == .all || f == .busy, !store.busy.isEmpty {
            SectionHeader(title: "Busy", dot: Pit.go)
            ForEach(store.busy) { row($0) }
        }
        if f == .all || f == .idle, !store.idle.isEmpty {
            SectionHeader(title: "Idle", dot: Pit.idle)
            ForEach(store.idle) { row($0) }
        }
    }

    private func row(_ s: AgentSession) -> some View {
        SwipeRow(session: s) {
            NavigationLink(value: s.id) { SessionRow(session: s) }.buttonStyle(.plain)
        }
    }
}

/// Swipe left: Stop (and Move anyway while a switch waits on this session).
/// Swipe right: Jump in. Long-press copies the id.
/// (A ScrollView has no swipeActions, so this is a small custom one.)
struct SwipeRow<Content: View>: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    let session: AgentSession
    @ViewBuilder var content: Content
    @State private var offset: CGFloat = 0
    @State private var confirmForce = false
    @State private var confirmStop = false

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                Button { router.jumpIn(session); offset = 0 } label: {
                    Label("Jump in", systemImage: "display").labelStyle(StackedLabel())
                        .frame(width: 80).frame(maxHeight: .infinity).background(Pit.red).foregroundStyle(Pit.onRed)
                }
                Spacer()
                if store.switchItem(for: session)?.canForce == true {
                    Button { confirmForce = true; offset = 0 } label: {
                        Label("Move now", systemImage: "arrow.left.arrow.right").labelStyle(StackedLabel())
                            .frame(width: 72).frame(maxHeight: .infinity).background(Pit.surface4).foregroundStyle(Pit.ink)
                    }
                }
                Button { confirmStop = true } label: {
                    Label("Stop", systemImage: "stop").labelStyle(StackedLabel())
                        .frame(width: 72).frame(maxHeight: .infinity).background(Pit.surface3).foregroundStyle(Pit.redInk)
                }
                .disabled(!session.isIdle)
            }
            .buttonStyle(.plain)
            .opacity(offset == 0 ? 0 : 1)
            content
                .background(Pit.surface1)
                .offset(x: offset)
                .gesture(DragGesture(minimumDistance: 20)
                    .onChanged { v in
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        offset = min(max(v.translation.width, -144), 80)
                    }
                    .onEnded { v in
                        withAnimation(Motion.snap) {
                            offset = v.translation.width < -60 ? -144 : (v.translation.width > 50 ? 80 : 0)
                        }
                    })
                .onLongPressGesture {
                    UIPasteboard.general.string = session.id
                    router.toast = "Copied the session id"
                    Haptics.success()
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous).strokeBorder(Pit.hairline))
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Jump in") { router.jumpIn(session) }
        .accessibilityAction(named: "Stop") { confirmStop = true }
        .forceMoveDialog(session: session, isPresented: $confirmForce)
        .confirmationDialog("Stop \(session.name)?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop the session", role: .destructive) { store.send(.stop(sessionId: session.id)); offset = 0 }
            Button("Keep it running", role: .cancel) { offset = 0 }
        } message: {
            Text("The session ends at its prompt. You can resume it later from Actions.")
        }
    }
}

struct StackedLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) { configuration.icon; configuration.title.font(.pitCaption) }
    }
}

/// The oldest wait, expanded: the question, the command, Claude's own
/// options as buttons, and Jump in.
struct PermissionCard: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    let session: AgentSession

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(Pit.red).frame(width: 4)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(session.name).font(.pitTitle).foregroundStyle(Pit.ink).layoutPriority(1)
                    if let l = store.accountLabel(for: session) { AccountChip(label: l, tool: session.tool) }
                    Spacer()
                    Text(session.waitStart?.shortAge() ?? "").font(.pitMono).foregroundStyle(Pit.ink3)
                }
                Text(session.waiting?.kind.phrase ?? "Needs you").font(.pitSubhead).foregroundStyle(Pit.ink2)
                if let cmd = session.waiting?.command ?? session.waiting?.question {
                    Text(cmd).font(.pitMono).foregroundStyle(Pit.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if let w = session.waiting, w.options.count > 3 || (w.kind == .input && !w.options.isEmpty) {
                    // A question's options, or more than the usual three:
                    // every option by its own label.
                    ForEach(w.options) { o in
                        Button { store.answer(session, option: o); Haptics.success() } label: {
                            Text("\(o.number). \(o.label)").font(.pitSubhead).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).frame(minHeight: 44)
                        }
                        .buttonStyle(PressStyle())
                    }
                }
                AnswerRow(session: session, onJump: router.jumpIn, onReply: router.reply)
            }
            .padding(14)
        }
        .pitCard()
        .clipShape(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
    }
}

/// Amber, not red: nothing is broken yet. Shows the helper's suggestion (Ask
/// mode) or, past the pre-arm line, the best account to move to.
struct SwitchBanner: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    let tool: AgentTool
    @State private var dismissed = false

    var body: some View {
        if let plan = store.switchPlans[tool], plan.running {
            SwitchProgressCard(plan: plan)
        } else if let sug = store.suggestions[tool] {
            banner(title: "\(sug.fromLabel) is at \(Int(sug.pct ?? 0))%",
                   detail: "Move its \(sug.sessions) sessions to \(sug.toLabel)? Idle ones move now, busy ones after their turn.",
                   primary: "Switch all", onPrimary: { Task { await store.answerSuggestion(tool, accept: true, label: sug.toLabel) } },
                   onLater: { Task { await store.answerSuggestion(tool, accept: false, label: sug.toLabel) } })
        } else if !dismissed, store.needsSwitch(tool), let active = store.activeAccount(tool), let next = store.bestAccount(tool) {
            banner(title: "\(store.label(active)) is at \(Int(active.peakPct))%",
                   detail: "Move its \(active.sessionCount) sessions to \(store.label(next)) (\(Int(next.peakPct))% used)?",
                   primary: "Switch all", onPrimary: { Task { await store.switchAll(tool, to: nil, label: store.label(next)) } },
                   onLater: { dismissed = true })
        }
    }

    private func banner(title: String, detail: String, primary: String, onPrimary: @escaping () -> Void,
                        onLater: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(Pit.amberInk)
                    .frame(width: 36, height: 36).background(Pit.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.pitTitle).foregroundStyle(Pit.ink)
                    Text(detail).font(.pitSubhead).foregroundStyle(Pit.ink2)
                }
            }
            HStack(spacing: 10) {
                Button { onPrimary(); Haptics.success() } label: {
                    Text(primary).font(.pitTitle).padding(.horizontal, 16).frame(minHeight: 44)
                }
                .buttonStyle(PressStyle(fill: Pit.amber, foreground: Pit.onAmber))
                Button(action: onLater) {
                    Text("Not now").font(.pitTitle).padding(.horizontal, 16).frame(minHeight: 44)
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(14)
        .background(Pit.surface1, in: RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous).strokeBorder(Pit.amber.opacity(0.45)))
    }
}

/// Pinned atop Accounts and Sessions while a switch runs: one row per
/// session with its step, Move now for busy ones, and Cancel.
struct SwitchProgressCard: View {
    @EnvironmentObject var store: PitWallStore
    let plan: SwitchPlan
    @State private var forceFor: AgentSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: plan.undo ? "arrow.uturn.backward" : "arrow.left.arrow.right").foregroundStyle(Pit.redInk)
                Text("\(plan.undo ? "Switching back" : "Moving") \(plan.tool.title) to \(plan.toLabel ?? store.account(plan.toAccountId).map(store.label) ?? "the next account")")
                    .font(.pitTitle).foregroundStyle(Pit.ink).lineLimit(2).truncationMode(.middle)
                Spacer()
                Text("\(plan.doneCount) of \(plan.items.count)").font(.pitMono).foregroundStyle(Pit.ink2).fixedSize()
            }
            if plan.state == "checking" {
                HStack(spacing: 8) {
                    ProgressView().tint(Pit.red)
                    Text("Checking the new account's sign-in before anything stops…").font(.pitFootnote).foregroundStyle(Pit.ink2)
                }
            } else if plan.prearmOk == true {
                Label("Sign-in checked", systemImage: "checkmark.shield").font(.pitFootnote).foregroundStyle(Pit.goInk)
            }
            UsageBar(pct: plan.items.isEmpty ? 0 : Double(plan.finishedCount) / Double(plan.items.count) * 100)
                .tint(Pit.red)
            ForEach(plan.items) { item in
                HStack(spacing: 10) {
                    stepIcon(item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name.isEmpty ? "session" : item.name).font(.pitSubhead).foregroundStyle(Pit.ink)
                        Text(item.note ?? item.phrase).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(2)
                        if !item.checks.isEmpty { checks(item) }
                    }
                    Spacer()
                    if plan.running, item.canForce, let s = store.sessions.first(where: { $0.id == item.sessionId }) {
                        Button("Move now") { forceFor = s }
                            .font(.pitCaption).padding(.horizontal, 10).frame(minHeight: 44)
                            .buttonStyle(PressStyle(fill: Pit.surface3))
                    } else if let s = item.remoteControlUrl, let url = URL(string: s) {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square").frame(width: 44, height: 44)
                        }
                        .foregroundStyle(Pit.ink2)
                        .accessibilityLabel("Open \(item.name) in the Claude app")
                    }
                }
            }
            if plan.running {
                Button("Cancel the rest") { store.send(.cancelSwitch(tool: plan.tool)) }
                    .font(.pitFootnote.weight(.semibold)).foregroundStyle(Pit.ink2).frame(minHeight: 44)
            }
        }
        .padding(14)
        .pitCard()
        .forceMoveDialog(session: forceFor, isPresented: Binding(get: { forceFor != nil }, set: { if !$0 { forceFor = nil } }))
    }

    @ViewBuilder
    private func stepIcon(_ item: SwitchPlan.Item) -> some View {
        switch item.step {
        case "moved":
            Image(systemName: item.verified || item.checks.isEmpty ? "checkmark.circle.fill" : "checkmark.circle")
                .foregroundStyle(item.verified || item.checks.isEmpty ? Pit.goInk : Pit.amberInk)
                .frame(width: 20).accessibilityLabel(item.verified ? "Moved and verified" : "Moved")
        case "failed", "left-busy":
            Image(systemName: "xmark.circle.fill").foregroundStyle(Pit.redInk).frame(width: 20).accessibilityLabel("Not moved")
        case "moving":
            ProgressView().controlSize(.mini).tint(Pit.amber).frame(width: 20)
        default:
            StatusDot(color: item.step == "still-busy" ? Pit.go : Pit.idle).frame(width: 20)
        }
    }

    /// Process up, transcript going, Remote Control back: a tick each.
    private func checks(_ item: SwitchPlan.Item) -> some View {
        HStack(spacing: 10) {
            ForEach([("process", "Running"), ("transcript", "Continuing"), ("remoteControl", "Remote Control")], id: \.0) { key, title in
                if let ok = item.checks[key] {
                    Label(title, systemImage: ok ? "checkmark" : "xmark").font(.pitCaption)
                        .foregroundStyle(ok ? Pit.goInk : Pit.amberInk).labelStyle(.titleAndIcon)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// "Move anyway": cuts the session's turn (or background task) and moves
    /// it now. Asks here, then Face ID; the host checks the proof.
    func forceMoveDialog(session: AgentSession?, isPresented: Binding<Bool>) -> some View {
        modifier(ForceMoveDialog(session: session, isPresented: isPresented))
    }
}

struct ForceMoveDialog: ViewModifier {
    @EnvironmentObject var store: PitWallStore
    let session: AgentSession?
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Move \(session?.name ?? "it") now?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Move anyway (Face ID)", role: .destructive) {
                guard let s = session else { return }
                Task { await store.forceMove(s.tool, sessionId: s.id, name: s.name) }
            }
            Button("Let it finish", role: .cancel) {}
        } message: {
            Text("It is busy. Moving now stops the current turn and ends its background tasks. The conversation is kept.")
        }
    }
}

// MARK: - Detail

struct SessionDetailView: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @Environment(\.dismiss) private var dismiss
    let sessionId: String
    @State private var reply = ""
    @State private var confirmForce = false
    @State private var confirmStop = false
    @FocusState private var replyFocused: Bool

    private var session: AgentSession? { store.sessions.first { $0.id == sessionId } }

    var body: some View {
        if let s = session {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Button { dismiss() } label: {
                            Label("Sessions", systemImage: "chevron.left").font(.pitTitle).foregroundStyle(Pit.redInk)
                                .frame(minHeight: Pit.minTarget)
                        }
                        Text(s.name).font(.pitTitleXL).foregroundStyle(Pit.ink)
                        HStack(spacing: 8) {
                            if let l = store.accountLabel(for: s) {
                                Label(l, systemImage: s.tool.symbol).font(.pitCaption).foregroundStyle(Pit.ink2)
                                    .lineLimit(1).truncationMode(.middle)
                                    .padding(.horizontal, 10).padding(.vertical, 6).background(Pit.surface2, in: Capsule())
                            }
                            if let cwd = s.cwd {
                                Text(cwd).font(.pitMono).foregroundStyle(Pit.ink2)
                                    .lineLimit(1).truncationMode(.middle)
                                    .padding(.horizontal, 10).padding(.vertical, 6).background(Pit.surface2, in: Capsule())
                            }
                        }
                        stateBand(s)
                        HStack(spacing: 10) {
                            Button { router.jumpIn(s) } label: {
                                Label("Jump in", systemImage: "display").frame(maxWidth: .infinity, minHeight: 48)
                            }
                            .buttonStyle(RedButtonStyle())
                            if store.switchItem(for: s)?.canForce == true {
                                Button { confirmForce = true } label: {
                                    Label("Move now", systemImage: "arrow.left.arrow.right").font(.pitTitle).frame(maxWidth: .infinity, minHeight: 48)
                                }
                                .buttonStyle(PressStyle())
                            }
                            Button { confirmStop = true } label: {
                                Label("Stop", systemImage: "stop").font(.pitTitle).frame(maxWidth: .infinity, minHeight: 48)
                            }
                            .buttonStyle(PressStyle())
                            .disabled(!s.isIdle)
                        }
                        if s.isWaiting {
                            AnswerRow(session: s, showJump: false, onJump: router.jumpIn, onReply: { _ in replyFocused = true })
                        }
                        if let reopen = s.reopen, s.tool == .claude {
                            Toggle(isOn: Binding(get: { reopen }, set: { store.setReopen(s, on: $0); Haptics.selection() })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Reopen after restart").font(.pitTitle).foregroundStyle(Pit.ink)
                                    Text(reopen ? "Restart WSL + reopen brings it back with its conversation"
                                                : "Left closed when WSL restarts")
                                        .font(.pitFootnote).foregroundStyle(Pit.ink2)
                                }
                            }
                            .tint(Pit.red)
                            .padding(.horizontal, 14).frame(minHeight: 56)
                            .background(Pit.surface1, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        transcript
                        snippets(s)
                    }
                    .padding(.horizontal, Pit.margin)
                    .padding(.bottom, 20)
                }
                composer(s)
            }
            .background(Pit.canvas.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .onAppear { store.send(.transcript(sessionId: s.id)) }
            .forceMoveDialog(session: s, isPresented: $confirmForce)
            .confirmationDialog("Stop \(s.name)?", isPresented: $confirmStop, titleVisibility: .visible) {
                Button("Stop the session", role: .destructive) { store.send(.stop(sessionId: s.id)); Haptics.success() }
                Button("Keep it running", role: .cancel) {}
            } message: {
                Text("The session ends at its prompt. You can resume it later from Actions.")
            }
        } else {
            VStack(spacing: 12) {
                Text("This session has ended.").font(.pitTitle).foregroundStyle(Pit.ink)
                Button("Back to Sessions") { dismiss() }.foregroundStyle(Pit.redInk)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Pit.canvas.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private func stateBand(_ s: AgentSession) -> some View {
        let (text, color): (String, Color) = {
            switch s.status {
            case .waiting: return ("\(s.waiting?.kind.phrase ?? "Needs you") · \(s.waitStart?.shortAge() ?? "")", Pit.redInk)
            case .busy: return ("Working · \(s.statusSince?.shortAge() ?? "")", Pit.goInk)
            case .idle, .shell: return ("At the prompt", Pit.ink2)
            case .unknown: return ("Status unknown", Pit.amberInk)
            }
        }()
        return HStack(spacing: 8) {
            Image(systemName: s.isWaiting ? "flag" : "circle.fill").font(.caption)
            Text(text).font(.pitTitle)
            Spacer()
        }
        .foregroundStyle(color)
        .padding(.horizontal, 14).frame(minHeight: 44)
        .background(s.isWaiting ? Pit.redWash : Pit.surface1, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 6) {
            let lines = store.transcripts[sessionId] ?? []
            if lines.isEmpty {
                Text("Loading the last lines…").font(.pitMono).foregroundStyle(Pit.ink3)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : line).font(.pitMono)
                    .foregroundStyle(line.contains("SUCCEEDED") ? Pit.goInk : (line.hasPrefix("●") ? Pit.ink : Pit.ink2))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Last 20 lines from the transcript").font(.pitCaption).foregroundStyle(Pit.ink3).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .pitCard()
    }

    private func snippets(_ s: AgentSession) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["Yes, go ahead", "No, stop there", "Run the tests again", "Summarize where you are"], id: \.self) { t in
                    Button { store.reply(s, text: t); Haptics.success() } label: {
                        Text(t).font(.pitSubhead).padding(.horizontal, 14).frame(minHeight: 44)
                    }
                    .buttonStyle(PressStyle(fill: Pit.surface2, radius: 22))
                    .overlay(Capsule().strokeBorder(Pit.hairline2))
                }
            }
        }
    }

    private func composer(_ s: AgentSession) -> some View {
        HStack(spacing: 10) {
            TextField("Reply to \(s.name)", text: $reply, axis: .vertical)
                .lineLimit(1...4)
                .font(.pitBody)
                .focused($replyFocused)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Pit.hairline2))
            Button {
                store.reply(s, text: reply)
                reply = ""
                Haptics.success()
            } label: {
                Image(systemName: "arrow.up").font(.headline).frame(width: 48, height: 48)
            }
            .buttonStyle(RedButtonStyle(radius: 24))
            .disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityLabel("Send to \(s.name)")
        }
        .padding(.horizontal, Pit.margin)
        .padding(.vertical, 10)
        .background(Pit.canvas)
    }
}

// MARK: - Sheets

/// Starts a Claude session on the PC: a folder and an account from the
/// host's config (Codex sessions start from a terminal).
struct NewSessionSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    @State private var dir: String?
    @State private var account: String?
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Claude session").font(.pitHeadline).foregroundStyle(Pit.ink)
            menu("Folder", store.dirs, $dir, optional: false)
            menu("Account", store.startAccounts, $account, optional: true)
            TextField("Name (optional)", text: $name)
                .font(.pitBody).textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
            Text("Opens a Windows Terminal tab on the PC\(account == nil ? " on the active account" : "").")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
            Button {
                var p: [String: JSONValue] = [:]
                if let dir { p["dir"] = .string(dir) }
                if let account { p["account"] = .string(account) }
                let n = name.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { p["name"] = .string(String(n.prefix(40))) }
                store.send(.runAction(requestId: UUID().uuidString, actionId: "claude.new", params: p, confirm: false))
                Haptics.success()
                dismiss()
            } label: {
                Text("Start Claude").frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(RedButtonStyle())
            .disabled(dir == nil)
            Spacer()
        }
        .padding(20)
        .presentationDetents([.medium])
        .presentationBackground(Pit.surface1)
        .onAppear { if dir == nil { dir = store.dirs.first?.id } }
    }

    private func menu(_ title: String, _ items: [PowerNamed], _ sel: Binding<String?>, optional: Bool) -> some View {
        Menu {
            if optional { Button("Active account") { sel.wrappedValue = nil } }
            ForEach(items, id: \.id) { i in Button(i.label) { sel.wrappedValue = i.id } }
        } label: {
            HStack {
                Text(title).font(.pitCaption).foregroundStyle(Pit.ink2)
                Spacer()
                Text(items.first { $0.id == sel.wrappedValue }?.label ?? (optional ? "Active account" : "Choose"))
                    .font(.pitBody).foregroundStyle(Pit.ink)
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Pit.ink3)
            }
            .padding(.horizontal, 14).frame(minHeight: 48)
            .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// The big text box: types into the focused window or one session's tab.
struct ComposerSheet: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    let target: ComposeTarget
    @State private var text = ""
    @State private var enterAfter = true
    @FocusState private var focused: Bool

    private var session: AgentSession? { target.sessionId.flatMap { id in store.sessions.first { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "keyboard").foregroundStyle(Pit.ink2)
                Text(session.map { "To: Windows Terminal · \($0.name)" } ?? "To: the focused window on the PC")
                    .font(.pitCaption).foregroundStyle(Pit.ink2)
                Spacer()
                Button("Cancel") { dismiss() }.foregroundStyle(Pit.ink2).frame(minHeight: 44)
            }
            TextEditor(text: $text)
                .font(.system(size: 20))
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 14))
                .focused($focused)
            Toggle("Press Enter after sending", isOn: $enterAfter).font(.pitSubhead).tint(Pit.red)
            Button {
                send()
            } label: {
                Label("Send", systemImage: "arrow.up").frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(RedButtonStyle())
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(text.isEmpty)
        }
        .padding(20)
        .presentationDetents([.medium, .large])
        .presentationBackground(Pit.surface1)
        .onAppear { focused = true }
    }

    private func send() {
        if let s = session {
            store.reply(s, text: text)
        } else {
            client.sendText(text)
            if enterAfter { client.sendKey(keyCode: KeyMap.returnKey, modifiers: 0) }
        }
        Haptics.success()
        dismiss()
    }
}
