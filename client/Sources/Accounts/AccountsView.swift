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
    @State private var orderFor: AgentTool?
    @State private var showLog = false
    @AppStorage("accountsPage") private var page: Page = .cards

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // A narrow window (Slide Over, a third of a Split View) puts
                    // the Cards / Usage switch under the title instead of clipping it.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) {
                            title.fixedSize()
                            Spacer(minLength: 12)
                            pagePicker
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            title
                            pagePicker
                        }
                    }
                    .padding(.top, 8)
                    ForEach(AgentTool.allCases) { tool in
                        if let plan = store.switchPlans[tool], plan.running { SwitchProgressCard(plan: plan) }
                        else { SwitchBanner(tool: tool) }
                    }
                    if !store.accounts(.claude).isEmpty, store.switchPlans[.claude]?.running != true {
                        SwitchAllCard(tool: .claude, onOrder: { orderFor = .claude }, onLog: { showLog = true })
                    }
                    if page == .usage {
                        ForEach(AgentTool.allCases) { tool in UsageSection(tool: tool, onSignIn: startSignIn).id(tool) }
                    } else {
                        ForEach(AgentTool.allCases) { tool in section(tool).id(tool) }
                    }
                    RemoteLinksSection()
                    Text("Names come from this \(deviceName) or the PC's config. Long-press a card to rename it. Tokens never leave the PC.")
                        .font(.pitFootnote).foregroundStyle(Pit.ink3)
                }
                .padding(.horizontal, Pit.margin)
                .padding(.bottom, 120)
            }
            .scrollIndicators(.hidden)
            #if DEBUG
            // Simulator screenshots: `-pitAccountsTool codex` scrolls to that tool.
            .task {
                let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
                if let raw = args["pitAccountsTool"] as? String, let tool = AgentTool(rawValue: raw) {
                    try? await Task.sleep(for: .milliseconds(600))
                    proxy.scrollTo(tool, anchor: .top)
                }
                // `-pitPin c9`: pin an account first (mock), to show the pinned words.
                if let pin = args["pitPin"] as? String { store.send(.setPin(tool: .claude, accountId: pin)) }
                if args["pitOrder"] != nil || args["pitAutoSwitch"] != nil || args["pitLog"] != nil {
                    try? await Task.sleep(for: .milliseconds(800))   // presented once on screen
                }
                if args["pitOrder"] != nil { orderFor = .claude }
                if args["pitAutoSwitch"] != nil { settingsFor = .claude }
                if args["pitLog"] != nil { showLog = true }
                if args["pitLinks"] != nil {
                    try? await Task.sleep(for: .milliseconds(600))
                    proxy.scrollTo("remoteLinks", anchor: .top)
                }
            }
            #endif
        }
        .refreshable { store.send(.refreshAccounts) }
        .background(Pit.canvas.ignoresSafeArea())
        .sheet(item: $planFor) { SwitchPlanSheet(target: $0) }
        .sheet(item: $signInFor) { SignInSheet(account: $0) }
        .sheet(item: $renaming) { RenameSheet(account: $0) }
        .sheet(item: $settingsFor) { AutoSwitchSheet(tool: $0) }
        .sheet(item: $orderFor) { OrderSheet(tool: $0) }
        .sheet(isPresented: $showLog) { SwitchLogSheet() }
        // A sign-in can start before the accounts list arrives (a fresh
        // connection): keep looking for its account for a few seconds.
        .task(id: store.signIn?.signInId) {
            for _ in 0..<50 {
                guard let f = store.signIn, f.isOpen, signInFor == nil else { return }
                if let a = store.account(f.accountId) { signInFor = a; return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private var title: some View {
        Text("Accounts").font(.pitTitleXL).foregroundStyle(Pit.ink)
    }

    private var pagePicker: some View {
        PitSegmented(options: [(Page.cards, "Cards"), (Page.usage, "Usage")], selection: $page)
            .frame(width: 160)
            .accessibilityLabel("Accounts view")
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
        let empty = UsageText.emptyReason(a)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if a.active {
                    Circle().fill(Pit.red).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                // An email label wraps to a second line, then loses its middle:
                // the start and the domain always show.
                Text(store.label(a)).font(.pitTitle).foregroundStyle(Pit.ink)
                    .lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                let canSignIn = a.state == .signedOut || a.state == .reauth
                // The Sign in button says it already; no "Sign in" chip beside it.
                if !canSignIn { StatusChip(account: a).fixedSize() }
                if a.isSignedIn {
                    Label("\(a.sessionCount)", systemImage: "square.stack.3d.up").font(.pitMono).foregroundStyle(Pit.ink2)
                        .fixedSize()
                        .accessibilityLabel("\(a.sessionCount) sessions")
                } else if canSignIn {
                    Button("Sign in", action: onSignIn).font(.pitCaption.weight(.semibold)).foregroundStyle(Pit.redInk)
                        .fixedSize()
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
            }
            if let empty {
                Text(empty).font(.pitFootnote).foregroundStyle(Pit.ink2)
                if let r = a.reason, r != empty { Text(r).font(.pitFootnote).foregroundStyle(Pit.ink3) }
            } else {
                ForEach(UsageText.windows(a)) { w in bar(w) }
                if let src = UsageText.source(a) {
                    Text(src).font(.pitCaption).foregroundStyle(UsageText.sourceIsOld(a) ? Pit.amberInk : Pit.ink3)
                }
            }
            if a.hasRoom && !a.active && a.isSignedIn {
                Label("Has room", systemImage: "checkmark.seal.fill").font(.pitCaption).foregroundStyle(Pit.goInk)
            }
            if let warn = UsageText.loginWarning(a) {
                HStack(spacing: 8) {
                    Label(warn, systemImage: "clock.badge.exclamationmark").font(.pitCaption).foregroundStyle(Pit.amberInk)
                    Spacer(minLength: 4)
                    Button("Sign in again", action: onSignIn).font(.pitCaption.weight(.semibold)).foregroundStyle(Pit.redInk)
                        .fixedSize().frame(minHeight: 44).contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(a.active ? .isSelected : [])
    }

    private func bar(_ w: UsageWindow) -> some View {
        let title = UsageText.title(w)
        let reset = UsageText.resetDate(w, account: account).map { UsageText.reset($0) }
        let maxed = w.pct >= 100
        let gauge = HStack(spacing: 8) {
            Text(title).font(.pitCaption).foregroundStyle(Pit.ink2).lineLimit(1).frame(width: 40, alignment: .leading)
            UsageBar(pct: w.pct, height: 5).frame(minWidth: 80)
            Text("\(Int(w.pct))%").font(.pitMono).foregroundStyle(w.pct >= 90 ? Pit.amberInk : Pit.ink)
                .fixedSize().frame(minWidth: 40, alignment: .trailing)
        }
        let resetLabel = Text(reset ?? (maxed ? "reset time unknown" : ""))
            .font(.pitCaption).foregroundStyle(maxed ? Pit.amberInk : Pit.ink3)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                gauge
                // One width for every row, so the bars line up.
                resetLabel.fixedSize().frame(minWidth: 124, alignment: .leading)
            }
            VStack(alignment: .trailing, spacing: 2) {
                gauge
                resetLabel.lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(w.label): \(Int(w.pct)) percent used\(reset.map { ", " + $0 } ?? "")")
    }
}

/// Words for the Usage page, kept out of the views so they can be tested.
enum UsageText {
    /// Why a row has no bars, or nil when it has some to show.
    static func emptyReason(_ a: AgentAccount) -> String? {
        switch a.state {
        case .signedOut: return "Sign in to use"
        case .reauth: return "Sign in again to use"
        case .pending: return a.windows.isEmpty ? "Checking usage…" : nil
        default: return a.windows.isEmpty ? "No usage data yet" : nil
        }
    }

    /// The 5-hour window first, then the week, then any other (a model's cap).
    static func windows(_ a: AgentAccount) -> [UsageWindow] {
        func rank(_ w: UsageWindow) -> Int { w.key == "5h" ? 0 : (w.key == "week" ? 1 : 2) }
        return a.windows.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// Where the numbers came from and how old they are: "From the PC · 3m
    /// ago", "From the tracker · 2d ago", or per window when they differ.
    /// Nil when the host does not say (older host, Codex).
    static func source(_ a: AgentAccount, now: Date = Date()) -> String? {
        let said = windows(a).filter { $0.from != nil }
        guard !said.isEmpty else { return nil }
        func name(_ f: String?) -> String { f == "pc" ? "the PC" : "the tracker" }
        func age(_ d: Date?) -> String { d.map { " · \($0.shortAge(now: now)) ago" } ?? "" }
        if Set(said.map(\.from)).count == 1 {
            let oldest = said.compactMap(\.at).min()
            return "From \(name(said[0].from))\(age(oldest))"
        }
        return said.map { "\(title($0)) from \(name($0.from))\(age($0.at))" }.joined(separator: " · ")
    }

    /// A tracker number older than a day: shown in amber.
    static func sourceIsOld(_ a: AgentAccount, now: Date = Date()) -> Bool {
        a.windows.contains { $0.from == "tracker" && ($0.at.map { now.timeIntervalSince($0) > 86400 } ?? false) }
    }

    /// "Sign-in ends in 6 days" when the login ends within 10 days.
    static func loginWarning(_ a: AgentAccount, now: Date = Date()) -> String? {
        guard let end = a.loginExpiresAt, a.loginWarn || end.timeIntervalSince(now) < 10 * 86400 else { return nil }
        let s = end.timeIntervalSince(now)
        if s <= 0 { return "Sign-in has ended" }
        let days = Int(s / 86400)
        if days == 0 { return "Sign-in ends today" }
        return "Sign-in ends in \(days) day\(days == 1 ? "" : "s")"
    }

    static func title(_ w: UsageWindow) -> String {
        switch w.key {
        case "5h": return "5 h"
        case "week": return "Week"
        default: return w.label
        }
    }

    /// The window's own reset time; for a maxed account without one, when
    /// the helper says it has room again.
    static func resetDate(_ w: UsageWindow, account: AgentAccount) -> Date? {
        w.resetsAt ?? (w.pct >= 100 ? account.backAt : nil)
    }

    /// "resets in 42m" and "resets in 5h 10m" within a day, then
    /// "resets Thu 2 PM" (minutes only when not on the hour).
    static func reset(_ d: Date, now: Date = Date(), locale: Locale = .autoupdatingCurrent,
                      timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let s = d.timeIntervalSince(now)
        if s <= 60 { return "resets now" }
        if s < 3600 { return "resets in \(Int(s / 60))m" }
        if s < 86400 { return "resets in \(Int(s / 3600))h \(Int(s.truncatingRemainder(dividingBy: 3600) / 60))m" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let base = Date.FormatStyle(locale: locale, calendar: cal, timeZone: timeZone)
        // Day and time apart: together ICU writes "Thu, 2 PM".
        let day = d.formatted(base.weekday(.abbreviated))
        let time = d.formatted(cal.component(.minute, from: d) != 0 ? base.hour().minute() : base.hour())
        // ICU puts a narrow no-break space before AM/PM; a plain space reads the same.
        return "resets \(day) \(time)".replacingOccurrences(of: "\u{202F}", with: " ")
    }
}

/// Words for the next account, kept out of the views so they can be tested.
enum SwitchText {
    /// "Next: Claude 4 (resets Fri 6 PM, 100% left)"; "Next: Claude 4,
    /// pinned (…)" when the person pinned it.
    static func next(label: String, pinned: Bool, resetsAt: Date?, left: Double?, now: Date = Date(),
                     locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let p = nextParts(label: label, pinned: pinned, resetsAt: resetsAt, left: left, now: now, locale: locale, timeZone: timeZone)
        return p.head + (p.detail.map { " (\($0))" } ?? "")
    }

    /// The same words in two pieces, so a long label can be cut without
    /// losing the reset and the room: "Next: Claude 4" and "resets Fri 6 PM, 100% left".
    static func nextParts(label: String, pinned: Bool, resetsAt: Date?, left: Double?, now: Date = Date(),
                          locale: Locale = .autoupdatingCurrent,
                          timeZone: TimeZone = .autoupdatingCurrent) -> (head: String, detail: String?) {
        var parts: [String] = []
        if let resetsAt { parts.append(UsageText.reset(resetsAt, now: now, locale: locale, timeZone: timeZone)) }
        if let left { parts.append("\(Int(max(0, left).rounded()))% left") }
        return ("Next: \(label)\(pinned ? ", pinned" : "")", parts.isEmpty ? nil : parts.joined(separator: ", "))
    }

    /// The order sheet's line under each account: "62% left · resets Fri 6 PM".
    static func orderRow(_ a: AgentAccount, now: Date = Date(), locale: Locale = .autoupdatingCurrent,
                         timeZone: TimeZone = .autoupdatingCurrent) -> String {
        guard a.isSignedIn else { return "Not signed in" }
        var parts: [String] = []
        if let r = NextPick.room(a, now: now) { parts.append("\(Int(r.rounded()))% left") }
        if let d = NextPick.weekReset(a, now: now) {
            parts.append("week " + UsageText.reset(d, now: now, locale: locale, timeZone: timeZone))
        }
        return parts.isEmpty ? "No usage data yet" : parts.joined(separator: " · ")
    }

    static let autoMode = "Auto: moves without asking to the next account (the one whose week resets soonest, so its unused allowance isn't lost), after checking its sign-in. Busy sessions move after their turn."
    static func orderFooter(roomFloor: Int) -> String {
        "Auto-switch picks the signed-in account whose week resets soonest, so its unused allowance isn't lost. It skips accounts with under \(roomFloor)% left or a maxed 5-hour window. A pinned account wins whenever it qualifies. This order only breaks ties."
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
    @State private var idleWait = 10
    @State private var roomFloor = 10

    var body: some View {
        ScrollView {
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
                VStack(alignment: .leading, spacing: 6) {
                    Stepper(value: $idleWait, in: 1...60) {
                        HStack {
                            Text("Wait for busy sessions").font(.pitTitle).foregroundStyle(Pit.ink)
                            Spacer()
                            Text("\(idleWait) min").font(.pitMono).foregroundStyle(Pit.ink).contentTransition(.numericText())
                        }
                    }
                    Text("A switch never cuts a turn. After this long, the other sessions move and busy ones follow as soon as their turn ends.")
                        .font(.pitFootnote).foregroundStyle(Pit.ink2)
                }
                .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 16))
                VStack(alignment: .leading, spacing: 6) {
                    Stepper(value: $roomFloor, in: 0...50, step: 5) {
                        HStack {
                            Text("Skip accounts under").font(.pitTitle).foregroundStyle(Pit.ink)
                            Spacer()
                            Text("\(roomFloor)% left").font(.pitMono).foregroundStyle(Pit.ink).contentTransition(.numericText())
                        }
                    }
                    .accessibilityValue("\(roomFloor) percent left")
                    Text("The next account is the one whose week resets soonest. Accounts with less than this left are passed over.")
                        .font(.pitFootnote).foregroundStyle(Pit.ink2)
                }
                .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 16))
                Button {
                    store.send(.setAutoSwitch(tool: tool, mode: mode))
                    store.send(.setThreshold(tool: tool, threshold: threshold, preArm: preArm))
                    if idleWait != Int(store.meta[tool]?.idleWaitMinutes ?? 10) { store.send(.setIdleWait(tool: tool, minutes: idleWait)) }
                    if roomFloor != Int((store.meta[tool]?.roomFloor ?? 10).rounded()) { store.send(.setRoomFloor(tool: tool, percent: roomFloor)) }
                    Haptics.success()
                    dismiss()
                } label: { Text("Save").frame(maxWidth: .infinity, minHeight: 52) }
                .buttonStyle(RedButtonStyle())
            }
            .padding(20)
        }
        .presentationDetents([.large])
        .presentationBackground(Pit.surface1)
        .onAppear {
            threshold = Int(store.meta[tool]?.threshold ?? 100)
            mode = store.autoSwitch[tool] ?? .ask
            idleWait = max(1, Int((store.meta[tool]?.idleWaitMinutes ?? 10).rounded()))
            roomFloor = min(50, max(0, Int((store.meta[tool]?.roomFloor ?? 10).rounded())))
        }
    }

    /// The warning line: kept, but never above the threshold (5 under it).
    private var preArm: Int {
        min(Int(store.meta[tool]?.preArm ?? 95), max(50, threshold - 5))
    }

    private var modeText: String {
        switch mode {
        case .ask: return "Ask: a banner here and a notification; one tap moves everything."
        case .auto: return SwitchText.autoMode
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
                        .lineLimit(2).truncationMode(.middle)
                    Text(subtitle).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                chip.fixedSize()
            }
            if let warn = UsageText.loginWarning(a) {
                Label(warn, systemImage: "clock.badge.exclamationmark").font(.pitFootnote).foregroundStyle(Pit.amberInk)
            }
            if a.isSignedIn, let empty = UsageText.emptyReason(a) {
                Text(empty).font(.pitFootnote).foregroundStyle(Pit.ink2)
            } else if a.isSignedIn {
                ForEach(UsageText.windows(a)) { w in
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
                    VStack(alignment: .leading, spacing: 2) {
                        if let reset = a.week?.resetsAt {
                            Text("Resets \(reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                                .font(.pitFootnote).foregroundStyle(Pit.ink3)
                        }
                        if let src = UsageText.source(a) {
                            Text(src).font(.pitCaption)
                                .foregroundStyle(UsageText.sourceIsOld(a) ? Pit.amberInk : Pit.ink3)
                        }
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
            Text("First the PC checks that \(store.label(target)) is signed in. Then each session stops when idle and continues the same conversation in the same tab on the new account, with Remote Control back on. New sessions start on \(store.label(target)) right away.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
            Button {
                let t = target, label = store.label(target)
                dismiss()
                Task { await store.setActive(t.tool, accountId: t.id, label: label) }
            } label: {
                Text("Only new sessions use \(store.label(target))").font(.pitSubhead).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain).foregroundStyle(Pit.ink2)
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .font(.pitTitle).frame(maxWidth: .infinity, minHeight: 52)
                    .buttonStyle(PressStyle())
                Button {
                    let t = target, label = store.label(target)
                    dismiss()
                    Task { await store.switchAll(t.tool, to: t.id, label: label) }
                } label: {
                    Label("Switch \(moving.count) sessions", systemImage: "faceid").frame(maxWidth: .infinity, minHeight: 52)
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
            PasteButton(payloadType: String.self) { strings in
                pasted = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            .labelStyle(.iconOnly).buttonBorderShape(.roundedRectangle(radius: 12)).tint(Pit.surface3)
            .frame(minWidth: 44, minHeight: 44)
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
        let url = flow?.url.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        return VStack(spacing: 10) {
            Button {
                if let url { openURL(url) }
            } label: {
                Label("Open sign-in page", systemImage: "arrow.up.right.square").font(.pitHeadline)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
            .buttonStyle(RedButtonStyle())
            .disabled(url == nil)
            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.url = url
                    Haptics.success()
                } label: {
                    Label("Copy link", systemImage: "doc.on.doc").font(.pitTitle).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PressStyle(fill: Pit.surface3))
                .disabled(url == nil)
                if let url {
                    ShareLink(item: url, subject: Text("Sign-in link"),
                              message: Text("Please sign in with your account on this page, then send me the code it shows.")) {
                        Label("Share", systemImage: "square.and.arrow.up").font(.pitTitle).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(PressStyle(fill: Pit.surface3))
                }
            }
            Text("Not your account? Share the link with whoever owns it. When they approve it, this turns to Signed in by itself (or paste the code they send you).")
                .font(.pitFootnote).foregroundStyle(Pit.ink3)
        }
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
                    if flow != nil && !sentCode {
                        Text("Checking every few seconds").font(.pitFootnote).foregroundStyle(Pit.ink3)
                    }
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
                .lineLimit(2).truncationMode(.middle)
            TextField(AccountLabels.defaultLabel(tool: account.tool, index: account.index), text: $name)
                .font(.pitBody).padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
            Text("Shown on this \(deviceName) only, up to \(AccountLabels.maxLength) characters. Leave it empty to use the PC's name or \(AccountLabels.defaultLabel(tool: account.tool, index: account.index)).")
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

// MARK: - Seamless switching (wave 3)

/// One tap moves every session to the next account (soonest weekly reset).
/// Shows the pre-arm check, Undo for a recent switch, and the order and log.
struct SwitchAllCard: View {
    @EnvironmentObject var store: PitWallStore
    let tool: AgentTool
    let onOrder: () -> Void
    let onLog: () -> Void

    var body: some View {
        let _ = store.labelsVersion
        let m = store.meta[tool]
        let best = store.bestAccount(tool)
        let bestLabel = best.map(store.label) ?? "the best account"
        VStack(alignment: .leading, spacing: 12) {
            if let ls = m?.lastSwitch, ls.canUndo, let from = ls.from {
                let fromLabel = store.account(from).map(store.label) ?? ls.fromLabel ?? from
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Pit.goInk)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Moved \(ls.moved) session\(ls.moved == 1 ? "" : "s") to \(store.account(ls.to).map(store.label) ?? ls.toLabel ?? ls.to)")
                            .font(.pitSubhead).foregroundStyle(Pit.ink).lineLimit(2).truncationMode(.middle)
                        if let until = ControlCoding.date(iso: ls.undoUntil) {
                            Text("Undo until \(until.formatted(date: .omitted, time: .shortened))").font(.pitFootnote).foregroundStyle(Pit.ink3)
                        }
                    }
                    Spacer(minLength: 6)
                    Button {
                        Task { await store.undoSwitch(tool, label: fromLabel) }
                    } label: {
                        Label("Switch back", systemImage: "arrow.uturn.backward").font(.pitCaption.weight(.semibold))
                            .padding(.horizontal, 12).frame(minHeight: 44)
                    }
                    .buttonStyle(PressStyle(fill: Pit.surface3))
                    .accessibilityHint("Needs Face ID. Every session moves back to \(fromLabel).")
                }
                Divider().overlay(Pit.hairline)
            }
            Button {
                Task { await store.switchAll(tool, to: nil, label: bestLabel) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.left.arrow.right").font(.headline)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Switch all \(tool.title) sessions").font(.pitTitle)
                        if let p = store.nextParts(tool) {
                            Text(p.head).font(.pitFootnote).opacity(0.85).lineLimit(1).truncationMode(.middle)
                            if let d = p.detail { Text(d).font(.pitFootnote).opacity(0.85).lineLimit(1).minimumScaleFactor(0.8) }
                        } else {
                            Text("No signed-in account has room").font(.pitFootnote).opacity(0.85).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "faceid").accessibilityHidden(true)
                }
                .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 60)
            }
            .buttonStyle(RedButtonStyle())
            .disabled(best == nil || store.activeAccount(tool) == nil)
            .accessibilityHint("Needs Face ID. Idle sessions move now; busy ones after their turn.")
            if let p = m?.prearm, let best, p.account == best.id {
                Label(p.ok ? "Sign-in of \(store.label(best)) checked \(ControlCoding.date(iso: p.at)?.shortAge() ?? "") ago"
                           : "Sign-in check of \(store.label(best)) failed: \(p.error ?? "unknown error")",
                      systemImage: p.ok ? "checkmark.shield" : "exclamationmark.shield")
                    .font(.pitFootnote).foregroundStyle(p.ok ? Pit.goInk : Pit.amberInk).lineLimit(2)
            }
            HStack(spacing: 10) {
                Button(action: onOrder) {
                    Label("Order", systemImage: "arrow.up.arrow.down").font(.pitCaption.weight(.semibold))
                        .padding(.horizontal, 12).frame(minHeight: 44)
                }
                .buttonStyle(PressStyle(fill: Pit.surface2))
                .accessibilityLabel("Auto-switch order")
                Button(action: onLog) {
                    Label("Log", systemImage: "list.bullet.rectangle").font(.pitCaption.weight(.semibold))
                        .padding(.horizontal, 12).frame(minHeight: 44)
                }
                .buttonStyle(PressStyle(fill: Pit.surface2))
                .accessibilityLabel("Switch log")
                Spacer()
                if let w = m?.idleWaitMinutes {
                    Text("Waits up to \(Int(w.rounded())) min for busy ones").font(.pitCaption).foregroundStyle(Pit.ink3)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }
        .padding(14)
        .pitCard()
    }
}

/// Every live Claude session's Remote Control link, grouped by the account
/// it runs on: the Claude app lists a session only while it is signed in to
/// that account.
struct RemoteLinksSection: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.openURL) private var openURL

    var body: some View {
        let _ = store.labelsVersion
        let groups = Dictionary(grouping: store.remoteLinks) { $0.account ?? "" }
        let keys = groups.keys.sorted { (store.account($0)?.index ?? 99, $0) < (store.account($1)?.index ?? 99, $1) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Remote Control").font(.pitHeadline).foregroundStyle(Pit.ink)
                Spacer()
                Text("\(store.remoteLinks.filter(\.remoteControl).count) of \(store.remoteLinks.count) on")
                    .font(.pitCaption).foregroundStyle(Pit.ink3)
            }
            Text("The Claude app shows a session only while it is signed in to that session's account. Open a link, or sign the app in to the account named here.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2)
            if store.remoteLinks.isEmpty {
                Text("No Claude sessions running.").font(.pitSubhead).foregroundStyle(Pit.ink2)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading).pitCard()
            }
            ForEach(keys, id: \.self) { key in
                let list = groups[key] ?? []
                let label = store.account(key).map(store.label) ?? list.first?.accountLabel ?? "Unknown account"
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle").foregroundStyle(Pit.ink2)
                        Text("On \(label)").font(.pitTitle).foregroundStyle(Pit.ink)
                            .lineLimit(2).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if store.account(key)?.active == true {
                            Text("Active").font(.pitCaption).foregroundStyle(Pit.redInk)
                                .padding(.horizontal, 7).padding(.vertical, 3).background(Pit.redWash, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    ForEach(list) { link in
                        Divider().overlay(Pit.hairline)
                        row(link, account: label)
                    }
                }
                .background(Pit.surface1, in: RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous).strokeBorder(Pit.hairline))
            }
        }
        .id("remoteLinks")
    }

    private func row(_ link: RemoteLink, account: String) -> some View {
        let url = link.url.flatMap(URL.init(string:))
        return HStack(spacing: 10) {
            StatusDot(color: link.status == "busy" ? Pit.go : (link.status == "waiting" ? Pit.amber : Pit.idle))
            VStack(alignment: .leading, spacing: 2) {
                Text(link.name.isEmpty ? "session" : link.name).font(.pitSubhead).foregroundStyle(Pit.ink).lineLimit(1)
                Text(url == nil ? "Remote Control is off" : "Remote Control on").font(.pitFootnote)
                    .foregroundStyle(url == nil ? Pit.amberInk : Pit.ink3)
            }
            Spacer(minLength: 6)
            if let url {
                Button {
                    openURL(url)
                } label: {
                    Label("Open", systemImage: "arrow.up.right.square").font(.pitCaption.weight(.semibold))
                        .padding(.horizontal, 12).frame(minHeight: 44)
                }
                .buttonStyle(PressStyle(fill: Pit.surface3))
                .accessibilityLabel("Open \(link.name) in the Claude app")
                .accessibilityHint("The Claude app must be signed in to \(account)")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .contextMenu {
            if let url {
                Button { UIPasteboard.general.url = url } label: { Label("Copy link", systemImage: "doc.on.doc") }
                ShareLink(item: url) { Label("Share link", systemImage: "square.and.arrow.up") }
            }
        }
    }
}

/// Pin the account auto-switch should always pick while it qualifies, and
/// drag the order that breaks ties (the soonest weekly reset wins first).
struct OrderSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    let tool: AgentTool
    @State private var ids: [String] = []
    @State private var pin: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ids, id: \.self) { id in
                        let a = store.account(id)
                        HStack(spacing: 10) {
                            Text("\((ids.firstIndex(of: id) ?? 0) + 1)").font(.pitMono).foregroundStyle(Pit.ink3)
                                .frame(width: 24, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.map(store.label) ?? id).font(.pitSubhead).foregroundStyle(Pit.ink)
                                    .lineLimit(2).truncationMode(.middle)
                                if let a {
                                    Text(SwitchText.orderRow(a)).font(.pitFootnote).foregroundStyle(Pit.ink3)
                                }
                            }
                            Spacer(minLength: 6)
                            Button {
                                pin = pin == id ? nil : id
                                Haptics.selection()
                            } label: {
                                Image(systemName: pin == id ? "pin.fill" : "pin")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(pin == id ? Pit.redInk : Pit.ink3)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(pin == id ? "Unpin \(a.map(store.label) ?? id)" : "Pin \(a.map(store.label) ?? id)")
                            .accessibilityHint("A pinned account is picked whenever it qualifies")
                        }
                        .listRowBackground(Pit.surface2)
                    }
                    .onMove { ids.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text(SwitchText.orderFooter(roomFloor: Int((store.meta[tool]?.roomFloor ?? 10).rounded())))
                        .font(.pitFootnote).foregroundStyle(Pit.ink3)
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .background(Pit.surface1)
            .navigationTitle("\(tool.title) order")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.send(.setOrder(tool: tool, order: ids))
                        if pin != store.meta[tool]?.pin { store.send(.setPin(tool: tool, accountId: pin)) }
                        Haptics.success()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Pit.surface1)
        .onAppear {
            ids = store.ordered(tool).map(\.id)
            pin = store.meta[tool]?.pin
        }
    }
}

/// Every switch and every session move, newest first (the PC's moves.jsonl).
struct SwitchLogSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.accountsLog.isEmpty {
                    Text("No switches yet.").font(.pitSubhead).foregroundStyle(Pit.ink2).listRowBackground(Pit.surface2)
                }
                ForEach(store.accountsLog.reversed()) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(SwitchLogText.title(e, label: name)).font(.pitSubhead).foregroundStyle(Pit.ink)
                                .lineLimit(2).truncationMode(.middle)
                            Spacer(minLength: 6)
                            if let d = ControlCoding.date(iso: e.ts) {
                                Text(d.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                                    .font(.pitCaption).foregroundStyle(Pit.ink3).fixedSize()
                            }
                        }
                        if let detail = SwitchLogText.detail(e) {
                            Text(detail).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(3)
                        }
                    }
                    .listRowBackground(Pit.surface2)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Pit.surface1)
            .navigationTitle("Switch log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .refreshable { store.send(.requestLog) }
        }
        .presentationDetents([.large])
        .presentationBackground(Pit.surface1)
        .onAppear { store.send(.requestLog) }
    }

    private func name(_ id: String?) -> String {
        guard let id else { return "?" }
        return store.account(id).map(store.label) ?? id
    }
}

/// Words for the switch log, kept apart so they can be tested.
enum SwitchLogText {
    static func title(_ e: AccountsLogEntry, label: (String?) -> String) -> String {
        switch e.event ?? "" {
        case "switchStart": return "Switch to \(label(e.to)) started"
        case "switchEnd": return "Switch to \(label(e.to)): \(e.state ?? "done")"
        default: break
        }
        switch e.result ?? "" {
        case "active": return "New sessions use \(label(e.to))"
        case "moved": return "\(e.session ?? "Session") moved to \(label(e.to))"
        case "failed": return "\(e.session ?? "Session") did not move"
        case "gone": return "\(e.session ?? "Session") ended before it moved"
        case "left-busy": return "\(e.session ?? "Session") stayed (busy too long)"
        case let r where !r.isEmpty: return "\(e.session ?? "Session"): \(r)"
        default: return e.event ?? "Entry"
        }
    }

    static func detail(_ e: AccountsLogEntry) -> String? {
        var parts: [String] = []
        if let r = e.reason, !r.isEmpty { parts.append(r == "limit" ? "usage limit" : r) }
        if let i = e.initiator, !i.isEmpty { parts.append("by \(i)") }
        if let s = e.seconds { parts.append("\(Int(s.rounded())) s") }
        if let c = e.checks, !c.isEmpty {
            let names = [("process", "process"), ("transcript", "transcript"), ("remoteControl", "Remote Control")]
            parts.append(names.compactMap { k, n in c[k].map { ($0 ? "✓ " : "✗ ") + n } }.joined(separator: " "))
        }
        if let n = e.note, !n.isEmpty { parts.append(n) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The banner across the top after a switch (also a notification in the
/// background), with Switch back while the undo window is open.
struct AccountsBannerView: View {
    @EnvironmentObject var store: PitWallStore
    let banner: AccountsBanner

    var body: some View {
        let failed = banner.kind == "switchFailed"
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: failed ? "exclamationmark.triangle.fill" : (banner.kind == "autoSwitching" ? "arrow.left.arrow.right" : "checkmark.circle.fill"))
                .font(.headline).foregroundStyle(failed ? Pit.amberInk : Pit.goInk)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(banner.message).font(.pitSubhead).foregroundStyle(Pit.ink).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if banner.canUndo, let from = banner.from, let tool = AgentTool(rawValue: banner.provider) {
                    let label = store.account(from).map(store.label) ?? from
                    Button {
                        Task { await store.undoSwitch(tool, label: label) }
                    } label: {
                        Label("Switch back", systemImage: "arrow.uturn.backward").font(.pitCaption.weight(.semibold))
                            .padding(.horizontal, 12).frame(minHeight: 44)
                    }
                    .buttonStyle(PressStyle(fill: Pit.surface3))
                    .accessibilityHint("Needs Face ID. Every session moves back to \(label).")
                }
            }
            Spacer(minLength: 4)
            Button {
                withAnimation(Motion.snap) { store.banner = nil }
            } label: { Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 44, height: 44) }
            .buttonStyle(.plain).foregroundStyle(Pit.ink2)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 12).padding(.vertical, 8)
        .pitGlass(RoundedRectangle(cornerRadius: Pit.rContainer, style: .continuous))
        .frame(maxWidth: 560)
        .transition(.move(edge: .top).combined(with: .opacity))
        .task(id: banner) {
            // Stays while Undo is offered (up to 2 minutes here; Undo stays on
            // the Accounts page longer), otherwise 8 seconds.
            try? await Task.sleep(for: .seconds(banner.canUndo ? 120 : 8))
            if store.banner == banner { withAnimation(Motion.snap) { store.banner = nil } }
        }
    }
}

/// "iPhone" or "iPad", for sign-in steps that name this device.
@MainActor private var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
