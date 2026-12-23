import SwiftUI
import UIKit

enum PitTab: String, CaseIterable, Hashable {
    case wall, sessions, screen, actions, files, accounts

    var title: String {
        switch self {
        case .wall: return "Wall"
        case .sessions: return "Sessions"
        case .screen: return "Screen"
        case .actions: return "Actions"
        case .files: return "Files"
        case .accounts: return "Accounts"
        }
    }

    var symbol: String {
        switch self {
        case .wall: return "waveform.path.ecg"
        case .sessions: return "square.stack.3d.up"
        case .screen: return "display"
        case .actions: return "bolt"
        case .files: return "folder"
        case .accounts: return "person.crop.circle"
        }
    }
}

enum SessionFilter: String, CaseIterable, Identifiable {
    case all, waiting, busy, idle
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// Where the composer types: the focused window, or one session's tab.
struct ComposeTarget: Identifiable, Equatable {
    var sessionId: String?
    var id: String { sessionId ?? "focused" }
}

/// Navigation between the tabs and the sheets.
@MainActor
final class PitRouter: ObservableObject {
    @Published var tab: PitTab = .wall
    @Published var sessionFilter: SessionFilter = .all
    @Published var sessionPath: [String] = []
    @Published var showSettings = false
    /// The Away sheet (Power, Before trip, Alerts), on this page.
    @Published var away: AwayPage?
    @Published var composer: ComposeTarget?
    @Published var confirmAction: ActionItem?
    @Published var toast: String?
    /// An action result with output lines to show.
    @Published var resultSheet: ActionResult?
    /// A routine's steps, confirm and live progress.
    @Published var routineSheet: RoutineSheetTarget?
    /// A widget, control, Shortcut or Siri command waiting for a tap.
    @Published var command: CommandTarget?

    weak var store: PitWallStore?

    func jumpIn(_ s: AgentSession) {
        store?.jumpIn(s)
        withAnimation(Motion.hero) { tab = .screen }
    }

    func openSession(_ s: AgentSession) {
        tab = .sessions
        sessionPath = [s.id]
    }

    func reply(_ s: AgentSession) { composer = ComposeTarget(sessionId: s.id) }
    func compose(_ s: AgentSession?) { composer = ComposeTarget(sessionId: s?.id) }

    func showSessions(_ f: SessionFilter) {
        sessionFilter = f
        sessionPath = []
        tab = .sessions
    }

    /// Low-risk actions run at once; others open the confirmation sheet.
    func runAction(_ id: String) {
        guard let store, let action = store.actions.first(where: { $0.id == id }) else {
            toast = "The host hasn't listed that action"
            return
        }
        run(action)
    }

    func run(_ action: ActionItem) {
        if action.risk == .low && !action.params.contains(where: \.required) {
            store?.run(action)
            toast = "\(action.label): sent"
            Haptics.light()
        } else {
            confirmAction = action
        }
    }
}

/// Wall, Sessions, Screen, Actions and Accounts, with the floating glass tab
/// bar (hidden on the Screen, where the puck takes over).
struct PitWallRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var switcher: HostSwitcher
    @Environment(\.hostCaps) private var caps
    @EnvironmentObject var files: FilesModel
    @StateObject private var router = PitRouter()
    @StateObject private var screen = ScreenModel()
    let videoLayer: CALayer
    let grabber: FrameGrabber?
    let contentSize: CGSize

    var body: some View {
        ZStack(alignment: .bottom) {
            Pit.canvas.ignoresSafeArea()
            content
                // iPad reports no top inset under its status bar; keep the
                // panel headers clear of it. The Screen uses the full height.
                .padding(.top, Pit.isPad && router.tab != .screen ? 24 : 0)
            // Hidden on the Screen (the puck takes over) and on a pushed session
            // page, whose composer sits at the bottom.
            if router.tab != .screen && !(router.tab == .sessions && !router.sessionPath.isEmpty) {
                PitTabBar()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let toast = router.toast {
                ToastView(text: toast) { router.toast = nil }
                    .padding(.bottom, router.tab == .screen ? 140 : 96)
            }
        }
        // An account switch happened: a banner across the top, with Switch back.
        .overlay(alignment: .top) {
            if let b = store.banner {
                AccountsBannerView(banner: b)
                    .padding(.horizontal, Pit.margin)
                    .padding(.top, Pit.isPad ? 28 : 4)
            }
        }
        .animation(Motion.snap, value: store.banner)
        // Connecting to another machine: a pill across the top.
        .overlay(alignment: .top) {
            if let id = switcher.switchingTo {
                SwitchingBanner(label: switcher.host(id)?.label ?? "other machine").padding(.top, 8)
            }
        }
        .animation(Motion.std, value: switcher.switchingTo)
        .onChange(of: switcher.notice) { _, text in
            guard let text else { return }
            router.toast = text
            switcher.notice = nil
        }
        // A tab the machine has nothing behind (no accounts on the Mac) is
        // never left on screen.
        .onChange(of: caps) { _, c in
            if !c.shows(router.tab) { router.tab = .wall }
            screen.mac = !c.isWindows
        }
        // Sheets sit inside the environment objects so their content gets them.
        .sheet(isPresented: $router.showSettings) { SettingsView() }
        .sheet(item: $router.away) { page in AwayView(initial: page) }
        .sheet(item: $router.composer) { target in ComposerSheet(target: target) }
        .sheet(item: $router.confirmAction) { action in ConfirmActionSheet(action: action) }
        .sheet(item: $store.pendingConfirm) { p in PendingConfirmSheet(pending: p) }
        .sheet(item: $router.routineSheet) { t in RoutineSheet(target: t) }
        .sheet(item: $router.command) { t in CommandConfirmSheet(target: t) }
        .sheet(item: $router.resultSheet) { r in
            ActionResultSheet(result: r, title: store.actions.first { $0.id == r.actionId }?.label ?? r.actionId)
        }
        .onChange(of: files.notice) { _, text in
            guard let text else { return }
            router.toast = text
            files.notice = nil
        }
        .onChange(of: store.notice) { _, text in
            guard let text else { return }
            router.toast = text
            store.notice = nil
        }
        .onChange(of: store.lastResult) { _, r in
            guard let r else { return }
            if r.state == "failed" {
                router.toast = "\(store.actions.first { $0.id == r.actionId }?.label ?? "Action") failed: \(r.message ?? "no reason given")"
                Haptics.error()
            } else if r.state == "done", !r.lines.isEmpty, store.actions.contains(where: { $0.id == r.actionId }) {
                router.resultSheet = r
            }
        }
        .environmentObject(router)
        .environmentObject(screen)
        .preferredColorScheme(.dark)
        // The status bar (time, battery) shows on the panels; the Screen uses
        // the whole height. Info.plist hides it at launch.
        .statusBarHidden(router.tab == .screen)
        .onAppear {
            router.store = store
            screen.client = client
            screen.grabber = grabber
            screen.mac = !caps.isWindows
            store.send(.subscribe(true))
            #if DEBUG
            // After PitWallHost has attached the source (its onAppear runs later).
            DispatchQueue.main.async { applyDebugTab() }
            #endif
            // A widget tap, link or Siri request that opened the app.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { consumeInbox() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cwbPendingCommand)) { _ in consumeInbox() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { consumeInbox() } }
        .onChange(of: store.routines) { _, _ in
            // A command that arrived before the PC's routines: look again.
            if router.command == nil { consumeInbox() }
        }
        .onChange(of: router.tab) { _, tab in
            if tab != .screen { screen.releaseAll(); screen.keyboardUp = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pitShortcut)) { n in
            guard let raw = n.object as? String, let s = AppShortcut(rawValue: raw) else { return }
            switch s {
            case .sessions: router.tab = .sessions
            case .actions: router.tab = .actions
            case .wall: router.tab = .wall
            case .monitor1: client.selectDisplay(0)
            case .monitor2: client.selectDisplay(1)
            case .monitor3: client.selectDisplay(2)
            case .keys, .fitFill: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pitNotificationOpen)) { n in
            guard let sid = n.object as? String, let s = store.sessions.first(where: { $0.id == sid }) else { return }
            router.openSession(s)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pitNotificationOpenRef)) { n in
            // A remote push names the session by the host's ref.
            guard let ref = n.object as? String, let s = store.sessions.first(where: { $0.ref == ref }) else {
                router.tab = .sessions
                return
            }
            router.openSession(s)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pitOpenAway)) { n in
            guard let raw = n.object as? String, let page = AwayPage(rawValue: raw) else { return }
            router.showSettings = false
            router.away = page
        }
        .onReceive(NotificationCenter.default.publisher(for: .pitNotificationAnswer)) { n in
            guard let info = n.object as? [String: String], let sid = info["session"], let roleRaw = info["role"],
                  let role = AnswerRole(rawValue: roleRaw) else { return }
            // Answers only the prompt the notification showed. In the
            // background the connection may be gone: the store keeps the
            // answer and sends it on reconnect if that prompt is still open,
            // else tells the user.
            store.notificationAnswer(sessionId: sid, role: role, since: info["since"].flatMap(Double.init))
        }
    }

    /// Opens what a widget link asked for, and shows the confirm sheet for a
    /// command from a control, Shortcut or Siri. Never runs one by itself.
    private func consumeInbox() {
        if let link = AppInbox.link {
            AppInbox.link = nil
            switch link {
            case .tab(let t):
                switch t {
                case .wall: router.tab = .wall
                case .sessions: router.showSessions(.all)
                case .waiting: router.showSessions(.waiting)
                case .screen: router.tab = .screen
                case .actions: router.tab = .actions
                case .accounts: router.tab = .accounts
                }
            case .session(let id):
                if let s = store.sessions.first(where: { $0.id == id }) { router.openSession(s) } else { router.showSessions(.waiting) }
            case .command(let c):
                PendingCommand.post(c)
            }
        }
        guard router.command == nil, router.routineSheet == nil, let c = PendingCommand.take() else { return }
        if case .runRoutine = c { router.tab = .actions }
        router.command = CommandTarget(command: c)
    }

    @ViewBuilder
    private var content: some View {
        switch caps.shows(router.tab) ? router.tab : .wall {
        case .wall: WallView()
        case .sessions: SessionsView()
        case .screen: ScreenTab(videoLayer: videoLayer, grabber: grabber, contentSize: contentSize)
        case .actions: ActionsView()
        case .files: FilesView()
        case .accounts: AccountsView()
        }
    }

    #if DEBUG
    /// Launch arguments for simulator screenshots (mock data only):
    /// `-pitTab wall|sessions|screen|actions|files|accounts`, `-pitSession <id>`,
    /// `-pitKeys`, `-pitStrip`, `-pitTray`, `-pitShelf`, `-pitFit`,
    /// `-pitSettings`, `-pitLandscape`, `-pitSwitchPlan` (each with a value, e.g. YES),
    /// `-pitSignIn claude|codex` (the one-time sign-in sheet),
    /// `-pitIsland <id>` (hide every other wait from the Thumb Island),
    /// `-pitAway power|trip|alerts` (the Away sheet on that page).
    private func applyDebugTab() {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let raw = args["pitTab"] as? String, let t = PitTab(rawValue: raw), caps.shows(t) { router.tab = t }
        if args["pitMockHosts"] != nil { switcher.applyMock(active: caps.platform) }
        if let sid = args["pitSession"] as? String { router.sessionPath = [sid] }
        if args["pitKeys"] != nil { screen.keyboardUp = true }
        if args["pitStrip"] != nil { screen.stripOnly = true }
        if args["pitTray"] != nil { screen.trayOpen = true }
        if args["pitShelf"] != nil { screen.shelfOpen = true }
        if args["pitFit"] != nil { screen.fit = .fit }
        if args["pitSettings"] != nil { router.showSettings = true }
        if let sid = args["pitIsland"] as? String {
            for s in store.waiting where s.id != sid { store.dismissIsland(s) }
        }
        if args["pitLandscape"] != nil,
           let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
        }
        if args["pitSwitchPlan"] != nil, let to = store.bestAccount(.claude) {
            let steps = ["moved", "moved", "moving", "still-busy", "queued"]
            let ok = ["process": true, "transcript": true, "remoteControl": true]
            let plan = SwitchPlan(tool: .claude, fromAccountId: store.activeAccount(.claude)?.id ?? "", toAccountId: to.id,
                                  items: store.sessions.filter { $0.tool == .claude }.prefix(5).enumerated().map {
                                      SwitchPlan.Item(sessionId: $0.element.id, name: $0.element.name, step: steps[$0.offset],
                                                      checks: steps[$0.offset] == "moved" ? ok : [:],
                                                      remoteControlUrl: steps[$0.offset] == "moved" ? "https://claude.ai/code/session_01DEMO\($0.offset)" : nil,
                                                      account: steps[$0.offset] == "moved" ? to.id : nil) },
                                  running: true, toLabel: store.label(to), state: "running", prearmOk: true)
            store.apply(.switchPlans([.claude: plan]))
        }
        if let kind = args["pitBanner"] as? String {
            store.apply(.banner(AccountsBanner(provider: "claude", kind: kind == "failed" ? "switchFailed" : "autoSwitched",
                                               to: "c6", toLabel: "Claude 6", from: "c2", moved: 5, canUndo: kind != "failed",
                                               message: kind == "failed"
                                                   ? "Nothing moved: Claude 6's sign-in check failed. Sign in again from Accounts."
                                                   : "Claude 2 reached its limit: moved 5 sessions to Claude 6.")))
        }
        if let which = args["pitSignIn"] as? String {
            if which == "claude" {
                store.apply(.signIn(SignInFlow(accountId: "c7", url: "https://example.com/oauth/authorize?code=true", code: nil,
                                               expiresAt: Date().addingTimeInterval(9 * 60), state: "code", message: nil,
                                               signInId: "si-demo", tool: .claude, needsInput: true, label: "Claude 7")))
            } else {
                store.apply(.signIn(SignInFlow(accountId: "x2", url: "https://example.com/device", code: "K7QD-9WXF",
                                               expiresAt: Date().addingTimeInterval(14 * 60 + 32), state: "code", message: nil,
                                               signInId: "si-demo", tool: .codex, needsInput: false, label: "Codex 2")))
            }
        }
        if args["pitUsage"] != nil { router.tab = .accounts }
        if let raw = args["pitAway"] as? String, let page = AwayPage(rawValue: raw) { router.away = page }
        // `-pitRoutine <id>` opens that routine's sheet; `-pitRoutineRun <id>` runs it (mock).
        if let id = args["pitRoutine"] as? String, let r = store.routine(id) {
            router.tab = .actions
            router.routineSheet = RoutineSheetTarget(routine: r)
        }
        if let id = args["pitRoutineRun"] as? String, let r = store.routine(id) {
            router.tab = .actions
            Task {
                if let runId = await store.runRoutine(r) { router.routineSheet = RoutineSheetTarget(routine: r, runId: runId) }
            }
        }
        // `-pitCommand <deep link path>`, e.g. do/lock, routine/away, do/answer-yes.
        if let path = args["pitCommand"] as? String, let url = URL(string: "cwbremote://" + path),
           case .command(let c)? = DeepLink(url: url) {
            router.command = CommandTarget(command: c)
        }
    }
    #endif
}

/// Floating Liquid Glass tab bar, 64 pt tall, 8 pt above the home inset. The
/// Screen tab is the red one in the middle. Fits windows down to 320 pt.
struct PitTabBar: View {
    @EnvironmentObject var router: PitRouter
    @EnvironmentObject var store: PitWallStore
    @Environment(\.hostCaps) private var caps

    var body: some View {
        HStack(spacing: 4) {
            ForEach(caps.tabs, id: \.self) { tab in
                Button {
                    withAnimation(Motion.snap) { router.tab = tab }
                    Haptics.selection()
                } label: { item(tab) }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibility(tab))
                .accessibilityAddTraits(router.tab == tab ? .isSelected : [])
            }
        }
        .padding(4)
        .frame(height: 64)
        .frame(maxWidth: 560)
        .pitGlass(Capsule())
        .padding(.horizontal, Pit.margin)
        .padding(.bottom, 8)
    }

    private func item(_ tab: PitTab) -> some View {
        let selected = router.tab == tab
        let isScreen = tab == .screen
        return VStack(spacing: 3) {
            Image(systemName: tab.symbol).font(.system(size: 18, weight: .semibold))
            Text(tab.title).font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(isScreen ? Pit.onRed : (selected ? Pit.redInk : Pit.ink2))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Narrow enough for a 320 pt Slide Over window: 5 x 40 + 54 + gaps.
        .frame(minWidth: isScreen ? 54 : 40)
        .background {
            if isScreen { Capsule().fill(Pit.red).shadow(color: Pit.red.opacity(0.5), radius: 8, y: 4) }
            else if selected { Capsule().fill(Color.white.opacity(0.08)) }
        }
        .overlay(alignment: .topTrailing) {
            if tab == .sessions, store.waiting.count > 0 {
                Text("\(store.waiting.count)").font(.system(size: 11, weight: .bold)).foregroundStyle(Pit.onRed)
                    .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                    .background(Pit.red, in: Capsule())
                    .offset(x: -6, y: 2)
            }
            if tab == .accounts, store.switchPlan?.running == true {
                Circle().fill(Pit.red).frame(width: 8, height: 8).offset(x: -12, y: 6)
            }
        }
        .contentShape(Capsule())
    }

    private func accessibility(_ tab: PitTab) -> String {
        if tab == .sessions, store.waiting.count > 0 { return "Sessions, \(store.waiting.count) need you" }
        return tab.title
    }
}

struct ToastView: View {
    let text: String
    let onDone: () -> Void

    var body: some View {
        Text(text)
            .font(.pitFootnote.weight(.medium)).foregroundStyle(Pit.ink)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .pitGlass(Capsule())
            .task(id: text) {
                try? await Task.sleep(for: .seconds(2))
                onDone()
            }
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}
