import Foundation
import Combine
import SwiftUI

/// What a data source reports. ControlWire turns host messages into these;
/// the DEBUG mock makes them up.
enum PitWallEvent {
    case pc(PCStatus)
    case sessions([AgentSession])
    case sessionUpdated(AgentSession)
    case sessionGone(String)
    case transcript(TranscriptTail)
    case accounts([AgentAccount])
    case autoSwitch(AgentTool, AutoSwitchMode)
    case accountsMeta(AgentTool, AccountsMeta)
    case switchPlan(SwitchPlan?)
    case switchPlans([AgentTool: SwitchPlan])
    case suggestions([AgentTool: SwitchSuggestion])
    case signIn(SignInFlow?)
    case actions([ActionItem])
    case actionResult(ActionResult)
    /// The host wants the Face ID proof for this request.
    case needsConfirm(PendingConfirm)
    /// Folders and accounts the host can start sessions with.
    case catalogRefs(dirs: [PowerNamed], accounts: [PowerNamed], apps: [PowerNamed])
    /// A one-line notice for the toast (an accounts alert or a refused request).
    case notice(String)
    /// Every live session's Remote Control link and account.
    case remoteLinks([RemoteLink])
    /// The switch log (answer to `.requestLog`).
    case accountsLog([AccountsLogEntry])
    /// A switch happened (or failed): the top banner, with Undo.
    case banner(AccountsBanner)
    /// Health, before-trip checklist, push and alert settings (0x74).
    case away(AwaySnapshotWire)
    /// An alert the host just pushed (0x75), for the toast.
    case awayAlert(AwayAlertWire)
    /// The host's routines (0x84) and why any in its routines.json were skipped.
    case routines([RoutineItem], errors: [String])
    /// A routine run's live progress or result (0x85).
    case routineRun(RoutineRun)
}

/// What the phone asks the host to do. All of these are typed verbs.
enum PitWallRequest: Equatable {
    /// Start or stop the pushed updates (only while a panel is on screen).
    case subscribe(Bool)
    /// Answer a waiting prompt by meaning (yes / always / no), or with free
    /// text. `promptSince` lets the host refuse if the prompt has changed or
    /// the session is no longer waiting (spike: a digit sent with no prompt
    /// open is typed into the input box).
    /// `option` is the number shown on the screen, for questions whose
    /// options have no yes/always/no meaning.
    case answer(sessionId: String, role: AnswerRole, option: Int?, promptSince: Date?)
    case answerText(sessionId: String, text: String, promptSince: Date?)
    /// Type into that session's tab and press Enter.
    case reply(sessionId: String, text: String)
    /// Focus that session's tab on the PC (and the stream follows its monitor).
    case focus(sessionId: String)
    case transcript(sessionId: String)
    /// Stop at the prompt (medium risk: the phone confirmed first).
    case stop(sessionId: String)
    /// `folder` is a folder id from the host's catalog.
    case newSession(tool: AgentTool, folder: String?, accountId: String?)
    /// A catalog action. `confirm` = the user slid to confirm (medium and high).
    case runAction(requestId: String, actionId: String, params: [String: JSONValue], confirm: Bool)
    /// The same request again with the host's nonce and the Face ID proof.
    case confirm(PendingConfirm)
    /// Account switches need Face ID: the store runs it first, then sends
    /// these with that request id; the proof follows the host's nonce.
    case switchAll(requestId: String, tool: AgentTool, toAccountId: String?)
    case setActive(requestId: String, tool: AgentTool, accountId: String)
    case cancelSwitch(tool: AgentTool)
    case answerSuggestion(requestId: String, tool: AgentTool, accept: Bool)
    /// Switch back to the account active before the last switch.
    case undoSwitch(requestId: String, tool: AgentTool)
    /// Auto-switch preference order (account ids, first choice first).
    case setOrder(tool: AgentTool, order: [String])
    case setIdleWait(tool: AgentTool, minutes: Int)
    /// Skip accounts with less than this percent left (0-50).
    case setRoomFloor(tool: AgentTool, percent: Int)
    /// Pin an account (picked whenever it qualifies); nil clears it.
    case setPin(tool: AgentTool, accountId: String?)
    /// Check an account's sign-in now.
    case prearm(tool: AgentTool, accountId: String)
    /// Ask for the switch log (arrives as `.accountsLog`).
    case requestLog
    /// Move one busy session now (cuts its turn). Needs Face ID.
    case forceMove(requestId: String, tool: AgentTool, sessionId: String)
    case setAutoSwitch(tool: AgentTool, mode: AutoSwitchMode)
    /// The helper refuses a warning line above the threshold, so both go together.
    case setThreshold(tool: AgentTool, threshold: Int, preArm: Int)
    case refreshAccounts
    case signIn(tool: AgentTool, accountId: String)
    case cancelSignIn(signInId: String)
    /// The code the provider page showed, pasted back (Claude sign-in).
    case signInInput(signInId: String, text: String)
    /// Cheap Upright: the host resizes the focused Windows Terminal window to
    /// a phone shape (and back when false). No virtual display driver.
    case upright(Bool)
    /// Health and checklist updates while the Wall or the Away pages show.
    case awaySubscribe(Bool)
    /// Push alert settings (quiet hours, kinds).
    case awaySettings(AwaySettings)
    /// This phone's APNs token, sent on every connect.
    case pushRegister(PushRegisterWire)
    /// Run a routine. `confirm` = the user slid (medium) or passed Face ID (high).
    case runRoutine(requestId: String, routineId: String, params: [String: String], confirm: Bool)
    case cancelRoutine(requestId: String)
    case refreshRoutines
}

/// A source of Wall data: the live control channel, or the DEBUG mock.
@MainActor
protocol PitWallSource: AnyObject {
    var onEvent: ((PitWallEvent) -> Void)? { get set }
    /// True when the host advertises the power-tools messages.
    var isAvailable: Bool { get }
    /// True while connected: requests sent now reach the PC.
    var isConnected: Bool { get }
    func send(_ request: PitWallRequest)
}

/// Face ID before a proof is made. Tests swap it.
@MainActor
protocol ConfirmGate {
    /// True if the user passed Face ID (or the passcode) for this request.
    func authenticate(reason: String, requestId: String) async -> Bool
}

/// The ViewModel behind Wall, Sessions, Actions and Accounts.
@MainActor
final class PitWallStore: ObservableObject {
    @Published private(set) var pc: PCStatus?
    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var accounts: [AgentAccount] = []
    @Published private(set) var autoSwitch: [AgentTool: AutoSwitchMode] = [.claude: .ask, .codex: .ask]
    @Published private(set) var switchPlan: SwitchPlan?
    @Published private(set) var switchPlans: [AgentTool: SwitchPlan] = [:]
    @Published private(set) var suggestions: [AgentTool: SwitchSuggestion] = [:]
    @Published private(set) var meta: [AgentTool: AccountsMeta] = [:]
    @Published private(set) var signIn: SignInFlow?
    @Published private(set) var dirs: [PowerNamed] = []
    @Published private(set) var startAccounts: [PowerNamed] = []
    @Published private(set) var apps: [PowerNamed] = []
    /// A proof the host asked for that the user still has to confirm.
    @Published var pendingConfirm: PendingConfirm?
    @Published var notice: String?
    /// Notification answers given while the PC was not connected.
    @Published private(set) var queuedAnswers: [QueuedAnswer] = []
    @Published private(set) var actions: [ActionItem] = []
    @Published private(set) var transcripts: [String: [String]] = [:]
    @Published private(set) var lastResult: ActionResult?
    @Published private(set) var updatedAt: Date?
    /// Session ids whose island the user dismissed for the current wait.
    @Published var dismissedWaits: Set<String> = []
    /// Bumped when the account labels change, so views re-read them.
    @Published private(set) var labelsVersion = 0
    /// Every live Claude session's Remote Control link and account.
    @Published private(set) var remoteLinks: [RemoteLink] = []
    @Published private(set) var accountsLog: [AccountsLogEntry] = []
    /// The latest switch banner (dismissed by the user or after its undo window).
    @Published var banner: AccountsBanner?
    /// Health, checklist, push and alert settings (host-win/README-away.md).
    @Published private(set) var away: AwaySnapshotWire?
    /// The token this phone last sent the PC in this connection.
    @Published private(set) var pushTokenSent: String?
    /// Screens showing away data (Wall, Away pages); subscribed while > 0.
    private var awayWanted = 0
    /// Where the watchdog's address is remembered (tests use their own).
    var watchdogDefaults: UserDefaults = .standard
    /// The host's routines, in its order.
    @Published private(set) var routines: [RoutineItem] = []
    @Published private(set) var routineErrors: [String] = []
    /// Runs this phone started or saw, by request id.
    @Published private(set) var routineRuns: [String: RoutineRun] = [:]
    /// The run on screen (the newest one).
    @Published private(set) var currentRunId: String?

    let labels: AccountLabels
    private(set) var source: PitWallSource?
    var gate: ConfirmGate?
    /// Requests the user already confirmed with Face ID: when the host's
    /// nonce comes back, the proof goes out without a second prompt.
    private var preAuthorized: [String: Date] = [:]
    private let queueStore: UserDefaults
    /// New waits since the last check, for notifications and the haptic.
    var onNewWait: ((AgentSession) -> Void)?
    /// A switch banner arrived (a local notification for the background).
    var onBanner: ((AccountsBanner) -> Void)?
    /// Every routine update (the Live Activity follows it).
    var onRoutineRun: ((RoutineRun) -> Void)?
    private var knownWaits: [String: Date] = [:]
    /// The first session list after connecting only primes `knownWaits`:
    /// prompts already open then are on the Wall, not re-notified.
    private var primed = false
    /// A session list arrived since connecting (queued answers wait for it).
    private var primedList = false

    init(labels: AccountLabels = AccountLabels(), queueStore: UserDefaults = .standard) {
        self.labels = labels
        self.queueStore = queueStore
        queuedAnswers = QueuedAnswer.load(queueStore)
    }

    func attach(_ source: PitWallSource?) {
        self.source?.onEvent = nil
        self.source = source
        primed = false
        knownWaits = [:]
        source?.onEvent = { [weak self] event in self?.apply(event) }
    }

    var isAvailable: Bool { source?.isAvailable ?? false }
    /// The control connection is up (the mock counts as up).
    var isConnected: Bool { source?.isConnected ?? false }

    // MARK: Derived

    /// Waiting sessions, oldest wait first.
    var waiting: [AgentSession] {
        sessions.filter(\.isWaiting).sorted { ($0.waitStart ?? .distantFuture) < ($1.waitStart ?? .distantFuture) }
    }
    var busy: [AgentSession] { sessions.filter(\.isBusy) }
    var idle: [AgentSession] { sessions.filter { !$0.isWaiting && !$0.isBusy } }

    /// The wait the Thumb Island shows: the oldest one not dismissed.
    var islandSession: AgentSession? {
        waiting.first { !dismissedWaits.contains($0.id) }
    }

    func activeAccount(_ tool: AgentTool) -> AgentAccount? {
        accounts.first { $0.tool == tool && $0.active }
    }

    func accounts(_ tool: AgentTool) -> [AgentAccount] {
        accounts.filter { $0.tool == tool }.sorted { $0.index < $1.index }
    }

    func account(_ id: String?) -> AgentAccount? {
        guard let id else { return nil }
        return accounts.first { $0.id == id }
    }

    func label(_ account: AgentAccount) -> String { labels.label(for: account) }

    func accountLabel(for session: AgentSession) -> String? {
        account(session.accountId).map(label) ?? session.accountLabel
    }

    /// The session's place in a running switch, if any.
    func switchItem(for session: AgentSession) -> SwitchPlan.Item? {
        guard let plan = switchPlans[session.tool], plan.running else { return nil }
        return plan.items.first { $0.sessionId == session.id }
    }

    func renameAccount(_ id: String, to name: String) {
        labels.rename(id, to: name)
        labelsVersion += 1
    }

    /// The account a switch moves to: the host's `next` when it sent one,
    /// else the same rule worked out here (see `NextPick`). The host decides
    /// for real (and checks the sign-in first); this is for the words.
    func bestAccount(_ tool: AgentTool) -> AgentAccount? {
        if let next = meta[tool]?.next, let a = account(next) { return a }
        return NextPick.best(accounts(tool), roomFloor: meta[tool]?.roomFloor ?? 10, pin: meta[tool]?.pin)
    }

    /// "Next: Claude 4 (resets Fri 6 PM, 100% left)", or nil when no account qualifies.
    func nextLine(_ tool: AgentTool, now: Date = Date()) -> String? {
        nextParts(tool, now: now).map { $0.head + ($0.detail.map { " (\($0))" } ?? "") }
    }

    /// The same in two pieces ("Next: Claude 4", "resets Fri 6 PM, 100% left").
    func nextParts(_ tool: AgentTool, now: Date = Date()) -> (head: String, detail: String?)? {
        guard let a = bestAccount(tool) else { return nil }
        let m = meta[tool]
        let reason = m?.nextReason?.account == a.id ? m?.nextReason : nil
        let pinned = reason.map { $0.why == "pinned" } ?? (m?.pin == a.id)
        let resets = reason.map { ControlCoding.date(iso: $0.resetsAt) } ?? NextPick.weekReset(a, now: now)
        let left = reason?.left ?? NextPick.room(a, now: now)
        return SwitchText.nextParts(label: label(a), pinned: pinned, resetsAt: resets, left: left, now: now)
    }

    /// Accounts in the auto-switch order (the host's order, then the rest).
    func ordered(_ tool: AgentTool) -> [AgentAccount] {
        accounts(tool).sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
    }

    /// The pre-arm line: the active account is at 95% or more.
    func needsSwitch(_ tool: AgentTool) -> Bool {
        (activeAccount(tool)?.peakPct ?? 0) >= (meta[tool]?.preArm ?? 95)
    }

    // MARK: Requests

    func send(_ request: PitWallRequest) { source?.send(request) }

    func answer(_ session: AgentSession, _ role: AnswerRole) {
        send(.answer(sessionId: session.id, role: role, option: nil, promptSince: session.waitStart))
        PitNotifierHook.clear?(session.id)
    }

    func answer(_ session: AgentSession, option: PromptOption) {
        let role = option.role == .other ? AnswerRole.other : option.role
        send(.answer(sessionId: session.id, role: role, option: role == .other ? option.number : nil,
                     promptSince: session.waitStart))
        PitNotifierHook.clear?(session.id)
    }

    // MARK: Notification answers

    /// An answer picked on a notification. Sent now if connected, else kept
    /// (on disk) and sent on the next connect, only if that session still
    /// waits on the same prompt; otherwise the user is told.
    func notificationAnswer(sessionId: String, role: AnswerRole, since: Double?) {
        let q = QueuedAnswer(sessionId: sessionId, role: role, since: since, at: Date())
        if source?.isConnected == true, deliver(q) { return }
        queuedAnswers.removeAll { $0.sessionId == sessionId }
        queuedAnswers.append(q)
        QueuedAnswer.save(queuedAnswers, queueStore)
    }

    /// Called after each session list while connected.
    func flushQueuedAnswers() {
        guard source?.isConnected == true, primedList, !queuedAnswers.isEmpty else { return }
        let pending = queuedAnswers
        queuedAnswers = []
        QueuedAnswer.save([], queueStore)
        var missed: [String] = []
        for q in pending where !deliver(q) {
            missed.append(sessions.first { $0.id == q.sessionId }?.name ?? "a session")
        }
        if !missed.isEmpty {
            notice = "Not sent: \(missed.joined(separator: ", ")) moved on before the PC was back"
            PitNotifierHook.notSent?(missed)
        }
    }

    /// True if sent. Old answers (over 30 min) and changed prompts are not.
    private func deliver(_ q: QueuedAnswer) -> Bool {
        guard Date().timeIntervalSince(q.at) < 30 * 60,
              let s = sessions.first(where: { $0.id == q.sessionId }), s.isWaiting,
              let notified = q.since, let current = s.waitStart?.timeIntervalSince1970,
              abs(notified - current) < 0.001 else { return false }
        answer(s, q.role)
        return true
    }

    // MARK: Face ID proofs

    /// Face ID now; the request it unlocks goes out after (high-risk actions,
    /// Move anyway). Returns false if the user didn't confirm.
    func authorize(_ requestId: String, reason: String) async -> Bool {
        guard let gate, await gate.authenticate(reason: reason, requestId: requestId) else { return false }
        preAuthorized[requestId] = Date()
        return true
    }

    /// Runs Face ID for a proof the host asked for and sends it.
    func confirmPending(_ p: PendingConfirm) async {
        pendingConfirm = nil
        if let at = preAuthorized.removeValue(forKey: p.requestId), Date().timeIntervalSince(at) < 90 {
            send(.confirm(p))
            return
        }
        guard await authorize(p.requestId, reason: "Confirm \(p.title) on the PC") else {
            notice = "Face ID didn't confirm. Nothing was sent."
            return
        }
        preAuthorized[p.requestId] = nil
        send(.confirm(p))
    }

    /// Account switches: Face ID first, then the request (the host asks for
    /// the proof; it goes out without a second prompt).
    func switchAll(_ tool: AgentTool, to accountId: String?, label: String) async {
        let id = UUID().uuidString
        guard await authorize(id, reason: "Switch every \(tool.title) session to \(label)") else {
            notice = "Face ID didn't confirm. Nothing was sent."
            return
        }
        send(.switchAll(requestId: id, tool: tool, toAccountId: accountId))
    }

    func setActive(_ tool: AgentTool, accountId: String, label: String) async {
        let id = UUID().uuidString
        guard await authorize(id, reason: "Start new \(tool.title) sessions on \(label)") else {
            notice = "Face ID didn't confirm. Nothing was sent."
            return
        }
        send(.setActive(requestId: id, tool: tool, accountId: accountId))
    }

    func answerSuggestion(_ tool: AgentTool, accept: Bool, label: String) async {
        let id = UUID().uuidString
        if accept {
            guard await authorize(id, reason: "Switch every \(tool.title) session to \(label)") else {
                notice = "Face ID didn't confirm. Nothing was sent."
                return
            }
        }
        send(.answerSuggestion(requestId: id, tool: tool, accept: accept))
    }

    func undoSwitch(_ tool: AgentTool, label: String) async {
        let id = UUID().uuidString
        guard await authorize(id, reason: "Switch every \(tool.title) session back to \(label)") else {
            notice = "Face ID didn't confirm. Nothing was sent."
            return
        }
        banner = nil
        send(.undoSwitch(requestId: id, tool: tool))
    }

    /// The Remote Control link of a session, if it has one.
    func remoteLink(for session: AgentSession) -> RemoteLink? {
        remoteLinks.first { $0.sessionId == session.id }
    }

    func forceMove(_ tool: AgentTool, sessionId: String, name: String) async {
        let id = UUID().uuidString
        guard await authorize(id, reason: "Move \(name) now, even though it is busy") else {
            notice = "Face ID didn't confirm. Nothing was sent."
            return
        }
        send(.forceMove(requestId: id, tool: tool, sessionId: sessionId))
    }

    func reply(_ session: AgentSession, text: String) {
        if session.isWaiting, session.waiting?.kind == .input {
            send(.answerText(sessionId: session.id, text: text, promptSince: session.waiting?.since))
        } else {
            send(.reply(sessionId: session.id, text: text))
        }
    }

    func jumpIn(_ session: AgentSession) { send(.focus(sessionId: session.id)) }

    func dismissIsland(_ session: AgentSession) { dismissedWaits.insert(session.id) }

    @discardableResult
    func run(_ action: ActionItem, params: [String: JSONValue] = [:], confirmed: Bool = false, requestId: String? = nil) -> String {
        let id = requestId ?? UUID().uuidString
        send(.runAction(requestId: id, actionId: action.id, params: params, confirm: confirmed || action.risk != .low))
        return id
    }

    // MARK: Away

    /// A screen with away data appeared (true) or went (false).
    func wantAway(_ on: Bool) {
        let before = awayWanted
        awayWanted = max(0, awayWanted + (on ? 1 : -1))
        if (before == 0) != (awayWanted == 0) { send(.awaySubscribe(awayWanted > 0)) }
    }

    /// After a (re)connect: the host forgot the subscription and the token.
    func resubscribeAway() {
        if awayWanted > 0 { send(.awaySubscribe(true)) }
    }

    /// Sends this phone's APNs token if connected and not sent on this connection yet.
    func registerPush(_ r: PushRegisterWire) {
        guard source?.isConnected == true, pushTokenSent != r.token, !r.token.isEmpty else { return }
        send(.pushRegister(r))
        pushTokenSent = r.token
    }

    func updateAwaySettings(_ s: AwaySettings) {
        if var a = away { a.settings = s; away = a }
        send(.awaySettings(s))
    }

    /// The PC pushes "Claude needs you" itself once it has this phone's token
    /// and an APNs key, so the app's own local notifications would double up.
    var remotePushActive: Bool {
        guard let push = away?.push, push.keyPresent, push.devices > 0 else { return false }
        return pushTokenSent != nil
    }

    var shouldPostLocalWait: Bool { !remotePushActive }
    // MARK: Routines

    var currentRun: RoutineRun? { currentRunId.flatMap { routineRuns[$0] } }
    /// A run still going on the PC (one at a time there).
    var runningRoutine: RoutineRun? { routineRuns.values.first { !$0.isFinished } }

    func routine(_ id: String) -> RoutineItem? { routines.first { $0.id == id } }

    /// Starts a routine. Low: sent now. Medium: the caller showed the slide.
    /// High: Face ID first, then the host's nonce is answered with the proof.
    /// Returns the request id, or nil if Face ID didn't confirm.
    @discardableResult
    func runRoutine(_ r: RoutineItem, params: [String: String] = [:]) async -> String? {
        let id = UUID().uuidString
        if r.risk == .high {
            guard await authorize(id, reason: "Run \(r.label) on the PC") else {
                notice = "Face ID didn't confirm. Nothing was sent."
                return nil
            }
        }
        routineRuns[id] = RoutineRun(id: id, routineId: r.id, label: r.label, state: .running, summary: nil, error: nil,
                                     steps: r.steps)
        currentRunId = id
        send(.runRoutine(requestId: id, routineId: r.id, params: params, confirm: r.risk != .low))
        return id
    }

    /// The session's "Reopen after restart" switch (the WSL restart routine
    /// reopens every live session unless this is off). Shown at once; the
    /// next session list from the PC confirms it.
    func setReopen(_ session: AgentSession, on: Bool) {
        guard let action = actions.first(where: { $0.id == "session.reopen" }), let ref = session.ref else {
            notice = "This PC can't change that yet"
            return
        }
        run(action, params: ["session": .string(ref), "on": .bool(on)])
        if let i = sessions.firstIndex(where: { $0.id == session.id }) { sessions[i].reopen = on }
    }

    func cancelRoutine(_ run: RoutineRun) { send(.cancelRoutine(requestId: run.id)) }

    func closeRun() { currentRunId = nil }

    // MARK: Events

    func apply(_ event: PitWallEvent) {
        updatedAt = Date()
        switch event {
        case .pc(let s): pc = s
        case .sessions(let list):
            sessions = list
            noteWaits()
            primedList = true
            flushQueuedAnswers()
        case .sessionUpdated(let s):
            if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s } else { sessions.append(s) }
            noteWaits()
        case .sessionGone(let id):
            sessions.removeAll { $0.id == id }
            noteWaits()
        case .transcript(let t): transcripts[t.sessionId] = t.lines
        case .accounts(let list): accounts = list
        case .autoSwitch(let tool, let mode): autoSwitch[tool] = mode
        case .accountsMeta(let tool, let m):
            meta[tool] = m
            autoSwitch[tool] = m.autoSwitch
        case .switchPlan(let plan): switchPlan = plan
        case .switchPlans(let plans):
            switchPlans = plans
            switchPlan = plans.values.first { $0.running } ?? plans[.claude] ?? plans[.codex]
        case .suggestions(let s): suggestions = s
        case .signIn(let flow): signIn = flow
        case .actions(let list): actions = list
        case .actionResult(let r):
            lastResult = r
            if r.state == "failed" || r.state == "done", r.message != nil { preAuthorized[r.requestId] = nil }
        case .needsConfirm(let p):
            if preAuthorized[p.requestId] != nil {
                Task { await confirmPending(p) }
            } else {
                pendingConfirm = p
            }
        case .catalogRefs(let d, let a, let ap):
            dirs = d
            startAccounts = a
            apps = ap
        case .notice(let text): notice = text
        case .remoteLinks(let l): remoteLinks = l
        case .accountsLog(let l): accountsLog = l
        case .banner(let b):
            banner = b
            onBanner?(b)
        case .away(let a):
            away = a
            if let w = a.watchdog, let host = w.host, !host.isEmpty { WatchdogStore.save(host: host, port: w.port, watchdogDefaults) }
        case .awayAlert(let a):
            notice = a.body.isEmpty ? a.title : "\(a.title): \(a.body)"
        case .routines(let list, let errors):
            routines = list
            routineErrors = errors
        case .routineRun(let run):
            if run.state == .needsConfirm { return }
            // A late refusal (e.g. "nothing to cancel") never overwrites a finished run.
            if let old = routineRuns[run.id], old.isFinished, run.steps.isEmpty { return }
            var r = run
            // Keep the step list we showed if the host's update has none (a refusal).
            if r.steps.isEmpty, let old = routineRuns[r.id] { r.steps = old.steps.map { var s = $0; if s.state == .pending { s.state = .skipped }; return s } }
            routineRuns[r.id] = r
            if currentRunId == nil, !r.isFinished { currentRunId = r.id }
            if r.isFinished { preAuthorized[r.id] = nil }
            onRoutineRun?(r)
        }
    }

    /// Clears the source's state on disconnect so the next list primes again.
    func connectionChanged(connected: Bool) {
        if !connected { primedList = false; pushTokenSent = nil }
    }

    /// Finds sessions that started waiting since the last update. A session
    /// that stops waiting is forgotten, so its next wait shows again.
    private func noteWaits() {
        var now: [String: Date] = [:]
        for s in sessions where s.isWaiting {
            let since = s.waitStart ?? .distantPast
            now[s.id] = since
            if knownWaits[s.id] != since {
                dismissedWaits.remove(s.id)
                if primed { onNewWait?(s) }
            }
        }
        // Waits that ended (answered here, on the PC or elsewhere): their
        // notifications go away.
        for id in knownWaits.keys where now[id] == nil { PitNotifierHook.clear?(id) }
        knownWaits = now
        primed = true
    }
}

extension Date {
    /// "4m", "12m", "2h", "3d".
    func shortAge(now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(self)))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }
}

/// A notification answer waiting for the PC.
struct QueuedAnswer: Codable, Equatable {
    var sessionId: String
    var role: AnswerRole
    /// The notified prompt's start (seconds since 1970).
    var since: Double?
    var at: Date

    private static let key = "pitQueuedAnswers"
    static func load(_ d: UserDefaults) -> [QueuedAnswer] {
        guard let data = d.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([QueuedAnswer].self, from: data)) ?? []
    }
    static func save(_ list: [QueuedAnswer], _ d: UserDefaults) {
        if list.isEmpty { d.removeObject(forKey: key) } else { d.set(try? JSONEncoder().encode(list), forKey: key) }
    }
}

/// Hooks into the notifier, set by the app (none in tests).
@MainActor
enum PitNotifierHook {
    static var clear: ((String) -> Void)?
    static var notSent: (([String]) -> Void)?
}
