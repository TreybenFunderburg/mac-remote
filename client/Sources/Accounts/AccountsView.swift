import SwiftUI
import UIKit

/// One active account per tool; everything moves together when it maxes out
/// (DESIGN.md section 12, PLAN-power-tools section 4). Cards for acting on
/// one account; Usage for every account's 5-hour and week windows at once.
struct AccountsView: View {
    enum Page: String, CaseIterable { case cards, usage }

    @EnvironmentObject var store: PitWallStore
    @State private var planFor: AgentAccount?
    @State private var signInFor: AgentAccount?
    @State private var renaming: AgentAccount?
    @State private var settingsFor: AgentTool?
    @AppStorage("accountsPage") private var page: Page = .cards

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Accounts").font(.pitTitleXL).foregroundStyle(Pit.ink)
                    Spacer()
                    PitSegmented(options: [(Page.cards, "Cards"), (Page.usage, "Usage")], selection: $page)
                        .frame(width: 160)
                        .accessibilityLabel("Accounts view")
                }
                .padding(.top, 8)
                ForEach(AgentTool.allCases) { tool in
                    if let plan = store.switchPlans[tool], plan.running { SwitchProgressCard(plan: plan) }
                    else { SwitchBanner(tool: tool) }
                }
                if page == .usage {
                    ForEach(AgentTool.allCases) { tool in UsageSection(tool: tool, onSignIn: startSignIn) }
                } else {
                    ForEach(AgentTool.allCases) { tool in section(tool) }
                }
                Text("Names come from this phone or the PC's config. Long-press a card to rename it. Tokens never leave the PC.")
                    .font(.pitFootnote).foregroundStyle(Pit.ink3)
            }
            .padding(.horizontal, Pit.margin)
            .padding(.bottom, 120)
        }
        .scrollIndicators(.hidden)
        .refreshable { store.send(.refreshAccounts) }
        .background(Pit.canvas.ignoresSafeArea())
        .sheet(item: $planFor) { SwitchPlanSheet(target: $0) }
        .sheet(item: $signInFor) { SignInSheet(account: $0) }
        .sheet(item: $renaming) { RenameSheet(account: $0) }
        .sheet(item: $settingsFor) { AutoSwitchSheet(tool: $0) }
        .onAppear {
            if let f = store.signIn, f.isOpen, signInFor == nil { signInFor = store.account(f.accountId) }
        }
        .onChange(of: store.signIn?.signInId) { _, _ in
            if let f = store.signIn, f.isOpen, signInFor == nil { signInFor = store.account(f.accountId) }
        }
    }

    private func startSignIn(_ a: AgentAccount) {
        store.send(.signIn(tool: a.tool, accountId: a.id))
        signInFor = a
    }

    private func section(_ tool: AgentTool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tool.title).font(.pitHeadline).foregroundStyle(Pit.ink)
                Spacer()
                PitSegmented(options: AutoSwitchMode.allCases.map { ($0, $0.title) },
                             selection: Binding(get: { store.autoSwitch[tool] ?? .ask },
                                                set: { store.send(.setAutoSwitch(tool: tool, mode: $0)); store.apply(.autoSwitch(tool, $0)) }))
                    .frame(width: 180)
                    .accessibilityLabel("Auto-switch for \(tool.title)")
            }
            Button { settingsFor = tool } label: {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                    Text("Switch at \(Int(store.meta[tool]?.threshold ?? 100))% · warn from \(Int(store.meta[tool]?.preArm ?? 95))%")
                    Image(systemName: "chevron.right").font(.caption2)
                }
                .font(.pitFootnote).foregroundStyle(Pit.ink2).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Auto-switch threshold for \(tool.title)")
            let list = store.accounts(tool)
            if list.isEmpty {
                Text("No \(tool.title) accounts listed yet.").font(.pitSubhead).foregroundStyle(Pit.ink2)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading).pitCard()
            }
            ForEach(list) { a in
                AccountCardView(account: a, onUse: { planFor = a }, onSignIn: { startSignIn(a) })
                    .onLongPressGesture { renaming = a }
            }
        }
    }
}

/// Every account of one tool in rows: label, active marker, status, session
/// count, the 5-hour and week bars with their resets.
struct UsageSection: View {
    @EnvironmentObject var store: PitWallStore
    let tool: AgentTool
    let onSignIn: (AgentAccount) -> Void

    var body: some View {
        let _ = store.labelsVersion
        let list = store.accounts(tool)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tool.title).font(.pitHeadline).foregroundStyle(Pit.ink)
                Spacer()
                if let m = store.meta[tool] {
                    if let err = m.usageError {
                        Label(err, systemImage: "exclamationmark.triangle").font(.pitCaption).foregroundStyle(Pit.amberInk).lineLimit(1)
                    } else if let at = m.usageAt {
                        Text("Checked \(at.shortAge()) ago").font(.pitCaption).foregroundStyle(Pit.ink3)
                    }
                }
            }
            VStack(spacing: 0) {
                ForEach(list) { a in
                    UsageRow(account: a, onSignIn: { onSignIn(a) })
                    if a.id != list.last?.id { Divider().overlay(Pit.hairline) }
                }
            }
            .background(Pit.surface1, in: RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous).strokeBorder(Pit.hairline))
            if list.isEmpty {
                Text("No \(tool.title) accounts listed yet.").font(.pitSubhead).foregroundStyle(Pit.ink2)
            }
        }
    }
}

struct UsageRow: View {
    @EnvironmentObject var store: PitWallStore
    let account: AgentAccount
    let onSignIn: () -> Void

    var body: some View {
        let a = account
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if a.active {
                    Circle().fill(Pit.red).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                Text(store.label(a)).font(.pitTitle).foregroundStyle(Pit.ink)
                StatusChip(account: a)
                Spacer()
                if a.isSignedIn {
                    Label("\(a.sessionCount)", systemImage: "square.stack.3d.up").font(.pitMono).foregroundStyle(Pit.ink2)
                        .accessibilityLabel("\(a.sessionCount) sessions")
                } else {
                    Button("Sign in", action: onSignIn).font(.pitCaption.weight(.semibold)).foregroundStyle(Pit.redInk)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
            }
            if a.isSignedIn {
                bar(a.fiveHour, "5 h")
                bar(a.week, "Week")
            } else if let r = a.reason {
                Text(r).font(.pitFootnote).foregroundStyle(Pit.ink3)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(a.active ? .isSelected : [])
    }

    @ViewBuilder
    private func bar(_ w: UsageWindow?, _ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.pitCaption).foregroundStyle(Pit.ink2).frame(width: 40, alignment: .leading)
            UsageBar(pct: w?.pct ?? 0, height: 5).opacity(w == nil ? 0.3 : 1)
            Text(w.map { "\(Int($0.pct))%" } ?? "–").font(.pitMono).foregroundStyle((w?.pct ?? 0) >= 90 ? Pit.amberInk : Pit.ink)
                .frame(width: 40, alignment: .trailing)
            Text(w?.resetsAt.map(resetText) ?? "").font(.pitCaption).foregroundStyle(Pit.ink3)
                .frame(width: 76, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(w.map { "\(Int($0.pct)) percent used" } ?? "no data")\(w?.resetsAt.map { ", resets " + resetText($0) } ?? "")")
    }

    private func resetText(_ d: Date) -> String {
        let s = d.timeIntervalSinceNow
        if s <= 0 { return "now" }
        if s < 3600 { return "in \(Int(s / 60))m" }
        if s < 86400 { return "in \(Int(s / 3600))h \(Int(s.truncatingRemainder(dividingBy: 3600) / 60))m" }
        return d.formatted(.dateTime.weekday(.abbreviated).hour())
    }
}

/// The helper's status for an account, in two words.
struct StatusChip: View {
    let account: AgentAccount

    var body: some View {
        let (text, fg, bg) = look
        Text(text).font(.pitCaption).foregroundStyle(fg)
            .padding(.horizontal, 7).padding(.vertical, 3).background(bg, in: Capsule())
    }

    private var look: (String, Color, Color) {
        let a = account
        if a.active { return ("Active", Pit.redInk, Pit.redWash) }
        switch a.chip ?? "" {
        case "maxed": return ("Maxed", Pit.onAmber, Pit.amber)
        case "inUse": return ("In use", Pit.ink2, Pit.surface3)
        case "needsSignIn": return ("Sign in", Pit.redInk, Pit.redWash)
        case "stale": return ("Stale", Pit.amberInk, Pit.surface3)
        case "low": return ("Low", Pit.amberInk, Pit.surface3)
        case "excluded": return ("Excluded", Pit.ink3, Pit.surface3)
        case "free": return (a.best == true ? "Next" : "Free", Pit.goInk, Pit.surface3)
        default:
            switch a.state {
            case .signedOut, .reauth: return ("Sign in", Pit.redInk, Pit.redWash)
            case .limit: return ("Maxed", Pit.onAmber, Pit.amber)
            case .stale: return ("Stale", Pit.amberInk, Pit.surface3)
            default: return (a.chip?.capitalized ?? "Ready", Pit.ink2, Pit.surface3)
            }
        }
    }
}

/// When auto-switch moves everything: the threshold and the warning line.
struct AutoSwitchSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    let tool: AgentTool
    @State private var threshold = 100
    @State private var mode: AutoSwitchMode = .ask

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(tool.title) auto-switch").font(.pitHeadline).foregroundStyle(Pit.ink)
            PitSegmented(options: AutoSwitchMode.allCases.map { ($0, $0.title) }, selection: $mode)
            Text(modeText).font(.pitFootnote).foregroundStyle(Pit.ink2)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Switch at").font(.pitTitle).foregroundStyle(Pit.ink)
                    Spacer()
                    Text("\(threshold)%").font(.pitMono).foregroundStyle(Pit.ink).contentTransition(.numericText())
                }
                Slider(value: Binding(get: { Double(threshold) }, set: { threshold = Int(($0 / 5).rounded() * 5) }), in: 50...100, step: 5)
                    .tint(Pit.red)
                    .accessibilityValue("\(threshold) percent")
                Text("When the active account's 5-hour or week window reaches this, \(mode == .auto ? "every session moves to the best free account" : "the phone asks you first").")
                    .font(.pitFootnote).foregroundStyle(Pit.ink2)
                Text("The warning shows from \(preArm)%.").font(.pitFootnote).foregroundStyle(Pit.ink3)
            }
            .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 16))
            Button {
                store.send(.setAutoSwitch(tool: tool, mode: mode))
                store.send(.setThreshold(tool: tool, threshold: threshold, preArm: preArm))
                Haptics.success()
                dismiss()
            } label: { Text("Save").frame(maxWidth: .infinity, minHeight: 52) }
            .buttonStyle(RedButtonStyle())
            Spacer()
        }
        .padding(20)
        .presentationDetents([.medium])
        .presentationBackground(Pit.surface1)
        .onAppear {
            threshold = Int(store.meta[tool]?.threshold ?? 100)
            mode = store.autoSwitch[tool] ?? .ask
        }
    }

    /// The warning line: kept, but never above the threshold (5 under it).
    private var preArm: Int {
        min(Int(store.meta[tool]?.preArm ?? 95), max(50, threshold - 5))
    }

    private var modeText: String {
        switch mode {
        case .ask: return "Ask: a banner here and a notification; one tap moves everything."
        case .auto: return "Auto: moves without asking. Busy sessions move after their turn."
        case .off: return "Off: nothing moves by itself."
        }
    }
}

struct AccountCardView: View {
    @EnvironmentObject var store: PitWallStore
    let account: AgentAccount
    let onUse: () -> Void
    let onSignIn: () -> Void

    var body: some View {
        let _ = store.labelsVersion
        let a = account
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: a.tool.symbol).font(.headline).foregroundStyle(Pit.ink)
                    .frame(width: 40, height: 40).background(Pit.surface3, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.label(a)).font(.pitTitle).foregroundStyle(Pit.ink)
                    Text(subtitle).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(2)
                }
                Spacer()
                chip
            }
            if a.isSignedIn {
                ForEach(a.windows) { w in
                    HStack(spacing: 10) {
                        Text(w.label).font(.pitFootnote).foregroundStyle(Pit.ink2).frame(width: 64, alignment: .leading)
                        UsageBar(pct: w.pct)
                        Text("\(Int(w.pct))%").font(.pitMono).foregroundStyle(w.pct >= 90 ? Pit.amberInk : Pit.ink)
                            .frame(width: 44, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(w.label), \(Int(w.pct)) percent used")
                }
            }
            if !a.active {
                HStack {
                    if let reset = a.week?.resetsAt {
                        Text("Resets \(reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                            .font(.pitFootnote).foregroundStyle(Pit.ink3)
                    }
                    Spacer()
                    if a.isSignedIn {
                        Button(action: onUse) {
                            Text("Use now").font(.pitTitle).padding(.horizontal, 16).frame(minHeight: 44)
                        }
                        .buttonStyle(PressStyle(fill: Pit.surface2))
                        .overlay(RoundedRectangle(cornerRadius: Pit.rControl).strokeBorder(Pit.hairline2))
                        .disabled(a.isMaxed || a.inUseByOther == true)
                    } else {
                        Button(action: onSignIn) {
                            Text("Sign in").padding(.horizontal, 16).frame(minHeight: 44)
                        }
                        .buttonStyle(RedButtonStyle())
                    }
                }
            }
        }
        .padding(14)
        .background(Pit.surface1, in: RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous)
            .strokeBorder(a.active ? Pit.red : Pit.hairline, lineWidth: a.active ? 1.5 : 1))
        .accessibilityElement(children: .contain)
    }

    private var subtitle: String {
        let a = account
        switch a.state {
        case .signedOut: return "Not signed in on this PC"
        case .reauth: return "Needs sign-in again"
        case .limit: return "Maxed until \(a.week?.resetsAt?.formatted(.dateTime.weekday(.abbreviated).hour()) ?? "reset")"
        default:
            var parts = ["\(a.sessionCount) sessions"]
            if let w = a.waitingCount, w > 0 { parts.append("\(w) waiting") }
            if let p = a.plan { parts.append(p) }
            if a.state == .stale { parts.append("usage is stale") }
            return parts.joined(separator: " · ")
        }
    }

    @ViewBuilder
    private var chip: some View {
        let a = account
        if a.active {
            HStack(spacing: 6) {
                Text("Active").font(.pitCaption).foregroundStyle(Pit.redInk)
                    .padding(.horizontal, 8).padding(.vertical, 4).background(Pit.redWash, in: Capsule())
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Pit.red)
            }
            .accessibilityElement(children: .ignore).accessibilityLabel("Active account")
        } else if a.inUseByOther == true {
            Text("In use by someone else").font(.pitCaption).foregroundStyle(Pit.ink2)
        } else if a.peakPct >= 90 {
            Text("\(Int(a.peakPct))% week").font(.pitCaption).foregroundStyle(Pit.onAmber)
                .padding(.horizontal, 8).padding(.vertical, 4).background(Pit.amber, in: Capsule())
        }
    }
}

/// The plan before anything moves: idle sessions now, busy ones after their turn.
struct SwitchPlanSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    let target: AgentAccount

    var body: some View {
        let moving = store.sessions.filter { $0.tool == target.tool && $0.accountId == store.activeAccount(target.tool)?.id }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(Pit.onRed)
                    .frame(width: 44, height: 44).background(Pit.red, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Switch \(target.tool.title) to \(store.label(target))").font(.pitHeadline).foregroundStyle(Pit.ink)
                    Text("From \(store.activeAccount(target.tool).map(store.label) ?? "the active account")")
                        .font(.pitFootnote).foregroundStyle(Pit.ink2)
                }
            }
            VStack(spacing: 0) {
                ForEach(moving) { s in
                    HStack {
                        StatusDot(color: s.isBusy ? Pit.go : Pit.idle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).font(.pitTitle).foregroundStyle(Pit.ink)
                            Text(s.isBusy ? "Working · moves after this turn" : "Idle · moves now")
                                .font(.pitFootnote).foregroundStyle(Pit.ink2)
                        }
                        Spacer()
                        Text(s.isBusy ? "wait" : "resume").font(.pitMono).foregroundStyle(Pit.ink2)
                            .padding(.horizontal, 8).padding(.vertical, 4).background(Pit.surface3, in: Capsule())
                    }
                    .padding(12)
                    if s.id != moving.last?.id { Divider().overlay(Pit.hairline) }
                }
            }
            .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 16))
            Text("Each session stops at a prompt, then continues the same conversation in the same tab on the new account. New sessions start on \(store.label(target)) right away.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
            Button {
                store.send(.setActive(tool: target.tool, accountId: target.id))
                Haptics.success()
                dismiss()
            } label: {
                Text("Only new sessions use \(store.label(target))").font(.pitSubhead).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain).foregroundStyle(Pit.ink2)
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .font(.pitTitle).frame(maxWidth: .infinity, minHeight: 52)
                    .buttonStyle(PressStyle())
                Button {
                    store.send(.switchAll(tool: target.tool, toAccountId: target.id))
                    Haptics.success()
                    dismiss()
                } label: {
                    Text("Switch \(moving.count) sessions").frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(RedButtonStyle())
            }
        }
        .padding(20)
        .presentationDetents([.medium, .large])
        .presentationBackground(Pit.surface1)
    }
}

/// One-time sign-in, run on the PC with the account's own folder. Claude:
/// open the page on this iPhone, then paste the code it shows. Codex: type
/// the device code on the provider's page. Tokens stay on the PC.
struct SignInSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let account: AgentAccount
    @State private var pasted = ""
    @State private var sentCode = false

    var body: some View {
        let flow = store.signIn?.accountId == account.id ? store.signIn : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image(systemName: account.tool.symbol).frame(width: 40, height: 40)
                        .background(Pit.surface3, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(Pit.ink)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign in to \(account.tool.title)").font(.pitHeadline).foregroundStyle(Pit.ink)
                        Text(store.label(account)).font(.pitFootnote).foregroundStyle(Pit.ink2)
                    }
                    Spacer()
                    Button {
                        if let id = flow?.signInId, flow?.isOpen == true { store.send(.cancelSignIn(signInId: id)) }
                        dismiss()
                    } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .buttonStyle(PressStyle(fill: Pit.surface3, radius: 22))
                    .accessibilityLabel("Cancel sign-in")
                }
                if account.tool == .codex { codexSteps(flow) } else { claudeSteps(flow) }
                status(flow)
                if let m = flow?.message { Text(m).font(.pitFootnote).foregroundStyle(Pit.amberInk) }
                Text(account.tool == .codex
                     ? "The PC runs codex login --device-auth with this account's own folder. Tokens stay on the PC; this \(deviceName) only sees the code. If device-code sign-in is off for the workspace, sign in on the Screen instead."
                     : "The PC runs Claude's sign-in with this account's own folder. Tokens stay on the PC; this \(deviceName) only opens the page and passes the code back.")
                    .font(.pitFootnote).foregroundStyle(Pit.ink3)
            }
            .padding(20)
        }
        .presentationDetents([.large])
        .presentationBackground(Pit.surface1)
        .onChange(of: flow?.state) { _, state in
            if state == "done" {
                Haptics.success()
                Task { try? await Task.sleep(for: .seconds(1)); dismiss() }
            }
        }
    }

    @ViewBuilder
    private func codexSteps(_ flow: SignInFlow?) -> some View {
        Text("1  Your code").font(.pitTitle).foregroundStyle(Pit.ink)
        VStack(spacing: 12) {
            Text(flow?.code ?? "····-····").font(.pitCode).tracking(4).foregroundStyle(Pit.ink)
                .minimumScaleFactor(0.6).lineLimit(1)
                .accessibilityLabel(flow?.code.map { "Code \($0.map(String.init).joined(separator: " "))" } ?? "Waiting for the code")
            Button {
                UIPasteboard.general.string = flow?.code
                Haptics.success()
            } label: {
                Label("Copy code", systemImage: "doc.on.doc").font(.pitTitle).padding(.horizontal, 16).frame(minHeight: 44)
            }
            .buttonStyle(PressStyle(fill: Pit.surface3))
            .disabled(flow?.code == nil)
        }
        .frame(maxWidth: .infinity).padding(20).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 20))
        Text("2  Approve it on this \(deviceName)").font(.pitTitle).foregroundStyle(Pit.ink)
        openButton(flow)
    }

    @ViewBuilder
    private func claudeSteps(_ flow: SignInFlow?) -> some View {
        Text("1  Open the sign-in page").font(.pitTitle).foregroundStyle(Pit.ink)
        openButton(flow)
        Text("2  Paste the code it shows").font(.pitTitle).foregroundStyle(Pit.ink)
        HStack(spacing: 10) {
            TextField("Code from the page", text: $pasted)
                .font(.pitMono).textInputAutocapitalization(.never).autocorrectionDisabled()
                .textContentType(.oneTimeCode)
                .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
            Button {
                guard let id = flow?.signInId else { return }
                store.send(.signInInput(signInId: id, text: pasted.trimmingCharacters(in: .whitespacesAndNewlines)))
                pasted = ""
                sentCode = true
                Haptics.success()
            } label: { Image(systemName: "arrow.up").font(.headline).frame(width: 48, height: 48) }
            .buttonStyle(RedButtonStyle(radius: 24))
            .disabled(pasted.trimmingCharacters(in: .whitespaces).isEmpty || flow?.signInId == nil)
            .accessibilityLabel("Send the code to the PC")
        }
        if flow?.needsInput == false {
            Text("No code needed if the page says you're signed in.").font(.pitFootnote).foregroundStyle(Pit.ink3)
        }
    }

    private func openButton(_ flow: SignInFlow?) -> some View {
        Button {
            if let s = flow?.url, let url = URL(string: s), url.scheme == "https" { openURL(url) }
        } label: {
            Label("Open sign-in on this \(deviceName)", systemImage: "arrow.up.right.square").frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(RedButtonStyle())
        .disabled(flow?.url == nil)
    }

    private func status(_ flow: SignInFlow?) -> some View {
        HStack(spacing: 12) {
            switch flow?.state {
            case "done":
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Pit.goInk)
                Text("Signed in").font(.pitTitle).foregroundStyle(Pit.ink)
            case "failed", "cancelled":
                Image(systemName: "xmark.octagon").foregroundStyle(Pit.redInk)
                Text(flow?.state == "failed" ? "Sign-in failed" : "Cancelled").font(.pitTitle).foregroundStyle(Pit.ink)
            default:
                ProgressView().tint(Pit.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(flow == nil ? "Starting sign-in on the PC…" : (sentCode ? "Checking the code…" : "Waiting for approval"))
                        .font(.pitTitle).foregroundStyle(Pit.ink)
                    if let exp = flow?.expiresAt {
                        Text("Expires in \(Text(exp, style: .timer).monospacedDigit())")
                            .font(.pitFootnote).foregroundStyle(Pit.ink2)
                    }
                }
            }
            Spacer()
        }
        .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct RenameSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    let account: AgentAccount
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename \(store.label(account))").font(.pitHeadline).foregroundStyle(Pit.ink)
            TextField(AccountLabels.defaultLabel(tool: account.tool, index: account.index), text: $name)
                .font(.pitBody).padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
            Text("Shown on this phone only. Leave it empty to use \(AccountLabels.defaultLabel(tool: account.tool, index: account.index)). Never an email.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
            Button {
                store.renameAccount(account.id, to: name)
                dismiss()
            } label: { Text("Save name").frame(maxWidth: .infinity, minHeight: 52) }
            .buttonStyle(RedButtonStyle())
            Spacer()
        }
        .padding(20)
        .presentationDetents([.medium])
        .presentationBackground(Pit.surface1)
        .onAppear { name = store.label(account) }
    }
}

/// "iPhone" or "iPad", for sign-in steps that name this device.
@MainActor private var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
