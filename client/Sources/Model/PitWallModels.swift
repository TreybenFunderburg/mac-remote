import Foundation

// Model types for the Wall, Sessions, Actions and Accounts tabs. They follow
// spikes/sessions.md (the session registry on the PC) and PLAN-power-tools.md
// sections 2-4. The wire shapes (0x40-0x5F power tools, 0x60-0x6F accounts)
// live in shared/Protocol.swift; ControlWire.swift is the one place that maps
// those messages onto these types.
//
// Every enum decodes unknown values softly (as `.unknown`), so a new status in
// a CLI update shows up as "unknown" instead of hiding the session.

enum AgentTool: String, Codable, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var title: String { self == .claude ? "Claude" : "Codex" }
    var symbol: String { self == .claude ? "asterisk" : "curlybraces" }
}

/// A session's status, from `<root>/sessions/<pid>.json` (spike section 2).
enum SessionStatus: String, Codable {
    /// A turn is running.
    case busy
    /// At the prompt.
    case idle
    /// At the prompt, but background shells are still running.
    case shell
    /// Blocked on you; see `AgentSession.waiting`.
    case waiting
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SessionStatus(rawValue: raw) ?? .unknown
    }
}

/// What a waiting session is blocked on. The registry's `waitingFor` field is
/// "permission prompt" or "input needed".
enum WaitKind: String, Codable {
    case permission = "permission prompt"
    case input = "input needed"
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = WaitKind(rawValue: raw) ?? .unknown
    }

    var phrase: String {
        switch self {
        case .permission: return "Wants to run"
        case .input: return "Asked you a question"
        case .unknown: return "Needs you"
        }
    }
}

/// The meaning of a prompt option. The spike found that option numbers are
/// not fixed ("No" was option 4 in one test), so the phone sends the meaning
/// and the host picks the digit after re-reading the live prompt.
enum AnswerRole: String, Codable {
    case yes, always, no, other

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AnswerRole(rawValue: raw) ?? .other
    }
}

struct PromptOption: Codable, Hashable, Identifiable {
    /// The option's number as Claude shows it ("1", "2", ...).
    var number: Int
    var label: String
    var role: AnswerRole
    var id: Int { number }
}

/// Read from the transcript: the last tool_use with no tool_result yet.
struct WaitingPrompt: Codable, Hashable {
    var kind: WaitKind
    /// The tool waiting for approval ("Bash"), when known.
    var tool: String?
    /// Its command or main input ("npm test -- billing").
    var command: String?
    /// The question text, for `input needed`.
    var question: String?
    /// Claude's own options, in order. Empty when the host could not read them.
    var options: [PromptOption]
    var since: Date

    /// One line for the island, the pit board and notifications.
    var summary: String {
        if let command, !command.isEmpty { return command }
        if let question, !question.isEmpty { return question }
        return kind.phrase
    }

    func option(_ role: AnswerRole) -> PromptOption? { options.first { $0.role == role } }
}

/// Whether the host can find this session's Windows Terminal tab. Tab titles
/// are a glyph, a space, then the session name; names can repeat, and the
/// host refuses to type into an ambiguous match (spike section 3).
enum TabMatch: String, Codable {
    case unique, ambiguous, none, tmux, unknown
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TabMatch(rawValue: raw) ?? .unknown
    }
}

struct AgentSession: Codable, Identifiable, Hashable {
    /// The registry's `sessionId`.
    var id: String
    var name: String
    var tool: AgentTool
    /// Which account the session runs on (`AgentAccount.id`).
    var accountId: String?
    /// The current folder (not the one it started in).
    var cwd: String?
    var status: SessionStatus
    var statusSince: Date?
    var waiting: WaitingPrompt?
    /// Last assistant line, at most 160 characters.
    var lastLine: String?
    var tab: TabMatch?
    /// The host's handle for actions: "pid:procStart".
    var ref: String? = nil
    /// The registry's statusUpdatedAt (epoch ms), sent back with an answer so
    /// the host refuses if the prompt changed.
    var statusAt: Int64? = nil
    /// The account label as the host names it ("Claude 2").
    var accountLabel: String? = nil
    var remoteControl: Bool? = nil
    /// The WSL restart reopens it (nil: the host doesn't say).
    var reopen: Bool? = nil

    var isWaiting: Bool { status == .waiting }
    var isBusy: Bool { status == .busy }
    var isIdle: Bool { status == .idle || status == .shell }
    /// The time the current wait started, else the status time.
    var waitStart: Date? { waiting?.since ?? statusSince }
}

// MARK: - Accounts

enum AccountState: String, Codable {
    case ok, reauth, stale, pending, limit, signedOut, unknown
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AccountState(rawValue: raw) ?? .unknown
    }
}

struct UsageWindow: Codable, Hashable, Identifiable {
    /// "5h", "week", or a model's own window such as a weekly model cap.
    var key: String
    var label: String
    /// 0...100 (can exceed 100 when maxed).
    var pct: Double
    var resetsAt: Date?
    /// "pc" (read on the PC) or "tracker" (the shared tracker); nil = not said.
    var from: String? = nil
    /// When that source read it.
    var at: Date? = nil
    var id: String { key }
}

struct AgentAccount: Codable, Identifiable, Hashable {
    var id: String
    var tool: AgentTool
    /// 1-based position in the host's list: drives the default label
    /// "Claude 1" ... "Claude 11", "Codex 1" ... "Codex 3".
    var index: Int
    /// The label from the host config, if it set one (may be the account's
    /// email, up to 64 characters).
    var label: String?
    var state: AccountState
    var plan: String?
    var windows: [UsageWindow]
    var sessionCount: Int
    var waitingCount: Int?
    var active: Bool
    /// Someone else on the shared pool is using it right now.
    var inUseByOther: Bool?
    var checkedAt: Date?
    /// The helper's own chip: active, free, maxed, inUse, needsSignIn, stale,
    /// low, excluded (a newer value shows as is).
    var chip: String? = nil
    /// Why it can't take sessions now, in plain words.
    var reason: String? = nil
    /// The helper's pick for the next switch.
    var best: Bool? = nil
    /// When a maxed account has room again.
    var backAt: Date? = nil
    /// native, pool or codex.
    var kind: String? = nil
    /// When the login on the PC ends (Claude accounts with a config folder).
    var loginExpiresAt: Date? = nil
    /// The login ends within 10 days.
    var loginWarn: Bool = false
    /// Could take sessions now (the helper's "eligible").
    var hasRoom: Bool = false
    /// Place in the auto-switch order (0 = first choice).
    var rank: Int = 0
    /// pc, tracker or mixed: where the usage numbers came from.
    var usageFrom: String? = nil

    var week: UsageWindow? { windows.first { $0.key == "week" } }
    var fiveHour: UsageWindow? { windows.first { $0.key == "5h" } }
    /// The highest blocking window: what "maxed" is measured against.
    var peakPct: Double { windows.map(\.pct).max() ?? 0 }
    var isMaxed: Bool { peakPct >= 100 || state == .limit }
    var isSignedIn: Bool { state == .ok || state == .stale || state == .limit }
}

/// Which account a switch moves to, by the person's rule (the same as the
/// PC helper's picker): among signed-in accounts on the PC that are not
/// active, not maxed (a maxed 5-hour window counts) and have at least the
/// room floor left, the one whose WEEKLY window resets soonest, because
/// its unused allowance runs out first. Ties: more room left, then the
/// drag order. A pinned account wins whenever it qualifies. A window whose
/// reset time has passed counts as empty until the next reading.
enum NextPick {
    static let blocking: Set<String> = ["5h", "week"]
    static let period: [String: TimeInterval] = ["5h": 5 * 3600, "week": 7 * 86400]

    /// The windows as of `now`: a passed reset means 0% used, and the next
    /// reset one period later.
    static func windows(_ a: AgentAccount, now: Date) -> [UsageWindow] {
        a.windows.map { w in
            guard let r = w.resetsAt, r <= now else { return w }
            var w = w
            w.pct = 0
            if let p = period[w.key] {
                var n = r
                while n <= now { n += p }
                w.resetsAt = n
            } else {
                w.resetsAt = nil
            }
            return w
        }
    }

    /// Percent left: 100 minus the highest 5-hour or week window; nil when
    /// there are no numbers.
    static func room(_ a: AgentAccount, now: Date = Date()) -> Double? {
        let pcts = windows(a, now: now).filter { blocking.contains($0.key) }.map(\.pct)
        guard let top = pcts.max() else { return nil }
        return max(0, 100 - top)
    }

    static func weekReset(_ a: AgentAccount, now: Date = Date()) -> Date? {
        windows(a, now: now).first { $0.key == "week" }?.resetsAt
    }

    static func qualifies(_ a: AgentAccount, roomFloor: Double, now: Date = Date()) -> Bool {
        guard !a.active, a.isSignedIn, a.state != .limit, a.kind != "pool", a.inUseByOther != true,
              !["excluded", "needsSignIn", "maxed"].contains(a.chip ?? "") else { return false }
        if windows(a, now: now).contains(where: { blocking.contains($0.key) && $0.pct >= 100 }) { return false }
        if let r = room(a, now: now), r < roomFloor { return false }
        return true
    }

    static func best(_ list: [AgentAccount], roomFloor: Double, pin: String?, now: Date = Date()) -> AgentAccount? {
        let cands = list.filter { qualifies($0, roomFloor: roomFloor, now: now) }
        if let pin, let p = cands.first(where: { $0.id == pin }) { return p }
        return cands.min { a, b in
            let ra = weekReset(a, now: now) ?? .distantFuture, rb = weekReset(b, now: now) ?? .distantFuture
            if ra != rb { return ra < rb }
            let la = room(a, now: now) ?? 0, lb = room(b, now: now) ?? 0
            if la != lb { return la > lb }
            return (a.rank, a.index) < (b.rank, b.index)
        }
    }
}

enum AutoSwitchMode: String, Codable, CaseIterable, Identifiable {
    case ask, auto, off
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// A switch of every session to another account (the helper's `switch`).
struct SwitchPlan: Codable, Hashable {
    struct Item: Codable, Hashable, Identifiable {
        var sessionId: String
        var name: String
        /// The helper's state: queued, waiting-turn, waiting-background,
        /// moving, moved, gone, still-busy, failed, skipped, cancelled.
        var step: String
        var note: String? = nil
        /// After a move: process, transcript, remoteControl -> passed.
        var checks: [String: Bool] = [:]
        var remoteControlUrl: String? = nil
        /// The account it is on now.
        var account: String? = nil
        var id: String { sessionId }

        /// Still waiting for a busy turn or background task: "Move anyway" can cut it.
        var canForce: Bool { ["waiting-turn", "waiting-background", "still-busy", "queued"].contains(step) }
        var isFinished: Bool { ["moved", "gone", "failed", "skipped", "cancelled", "left-busy"].contains(step) }
        /// Every check after the move passed (process up, transcript going, Remote Control back).
        var verified: Bool { step == "moved" && !checks.isEmpty && checks.values.allSatisfy { $0 } }
        var phrase: String {
            switch step {
            case "queued": return "Waiting its turn"
            case "waiting-turn": return "Busy · moves after this turn"
            case "waiting-background": return "Background task running"
            case "moving": return "Moving now"
            case "moved": return "Moved"
            case "gone": return "Ended before it moved"
            case "still-busy": return "Still busy · moves when its turn ends"
            case "left-busy": return "Busy too long · left on the old account"
            case "failed": return "Failed · put back"
            case "skipped": return "Skipped"
            case "cancelled": return "Cancelled"
            default: return step
            }
        }
    }
    var tool: AgentTool
    var fromAccountId: String
    var toAccountId: String
    var items: [Item]
    /// true while sessions are still moving.
    var running: Bool
    var toLabel: String? = nil
    /// checking, planning, running, done, partial, cancelled, failed
    var state: String? = nil
    /// The target's sign-in check before any session stopped.
    var prearmOk: Bool? = nil
    var prearmError: String? = nil
    /// This switch is an undo (switch back).
    var undo: Bool = false

    var doneCount: Int { items.filter { $0.step == "moved" || $0.step == "done" }.count }
    var finishedCount: Int { items.filter(\.isFinished).count }
}

/// One-time sign-in run on the PC. Claude: a URL to open and maybe a code
/// to paste back. Codex: a device code to type on the provider's page.
/// Tokens never leave the PC; only the code and URL do.
struct SignInFlow: Codable, Hashable {
    var accountId: String
    var url: String?
    var code: String?
    var expiresAt: Date?
    /// starting, code, done, failed, cancelled.
    var state: String
    var message: String?
    var signInId: String? = nil
    var tool: AgentTool? = nil
    /// Claude: the page shows a code to paste back here.
    var needsInput: Bool? = nil
    var label: String? = nil

    var isOpen: Bool { state == "starting" || state == "code" || state == "waiting" }
}

/// Per-tool settings and facts from the accounts snapshot.
struct AccountsMeta: Hashable {
    var autoSwitch: AutoSwitchMode = .ask
    /// Switch when the active account reaches this (50-100).
    var threshold: Double = 100
    /// Warn (and pick the target) from here.
    var preArm: Double = 95
    /// The account a switch would move to now.
    var next: String?
    var nextBack: (account: String, label: String, at: Date?)?
    var usageError: String?
    var usageAt: Date?
    var attention: Int = 0
    /// Auto-switch preference (account ids, first choice first).
    var order: [String] = []
    /// Minutes a switch waits for a busy session before moving the rest.
    var idleWaitMinutes: Double = 10
    /// The next account's last sign-in check.
    var prearm: AccountsPrearm?
    /// The last finished switch (Undo).
    var lastSwitch: AccountsLastSwitch?
    var loginWarnings: Int = 0
    /// Why the helper picked `next` (soonest weekly reset, or pinned).
    var nextReason: AccountsNextReason?
    /// Accounts with less than this percent left are skipped.
    var roomFloor: Double = 10
    /// The pinned account (picked whenever it qualifies).
    var pin: String?

    static func == (a: Self, b: Self) -> Bool {
        a.autoSwitch == b.autoSwitch && a.threshold == b.threshold && a.preArm == b.preArm && a.next == b.next
            && a.nextBack?.account == b.nextBack?.account && a.usageError == b.usageError && a.attention == b.attention
            && a.order == b.order && a.idleWaitMinutes == b.idleWaitMinutes && a.prearm == b.prearm
            && a.lastSwitch == b.lastSwitch && a.loginWarnings == b.loginWarnings && a.nextReason == b.nextReason
            && a.roomFloor == b.roomFloor && a.pin == b.pin
    }
    func hash(into h: inout Hasher) { h.combine(threshold); h.combine(next) }
}

/// The helper proposes a switch (Ask mode).
struct SwitchSuggestion: Hashable {
    var tool: AgentTool
    var fromLabel: String
    var to: String
    var toLabel: String
    var pct: Double?
    var sessions: Int
}

// MARK: - PC status

enum HealthLevel: String, Codable {
    case ok, warn, bad, unknown
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HealthLevel(rawValue: raw) ?? .unknown
    }
}

struct DiskStatus: Codable, Hashable, Identifiable {
    var id: String
    var label: String
    var freeGiB: Double
    var totalGiB: Double
    /// The machine-wide floor: 25 GiB on both the Linux disk and M:.
    static let floorGiB: Double = 25
    var level: HealthLevel { freeGiB < Self.floorGiB ? .bad : (freeGiB < 50 ? .warn : .ok) }
}

struct ServiceStatus: Codable, Hashable, Identifiable {
    var id: String
    var label: String
    var level: HealthLevel
    var detail: String
}

enum WSLMode: String, Codable { case night, game, unknown
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = WSLMode(rawValue: raw) ?? .unknown
    }
}

/// `statusSnapshot` (PLAN-power-tools section 2). Every field is optional so a
/// partial snapshot still renders.
struct PCStatus: Codable, Hashable {
    var name: String
    /// "awake", "locked", "secure", "signedOut".
    var desktop: String?
    var uptimeSec: Double?
    var cpuPct: Double?
    var cpuModel: String?
    var gpuPct: Double?
    var gpuModel: String?
    var gpuTempC: Double?
    var ramUsedGB: Double?
    var ramTotalGB: Double?
    var disks: [DiskStatus]?
    var wslMemUsedGB: Double?
    var wslMemTotalGB: Double?
    var wslMode: WSLMode?
    var services: [ServiceStatus]?
    var alerts: [String]?
    /// "direct" or "relay" (Tailscale path to this device).
    var path: String?
}

// MARK: - Actions

enum ActionRisk: String, Codable {
    /// One tap.
    case low
    /// Slide to confirm.
    case medium
    /// Slide plus Face ID.
    case high
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ActionRisk(rawValue: raw) ?? .high
    }

    var chip: String {
        switch self {
        case .low: return "One tap"
        case .medium: return "Slide"
        case .high: return "Face ID"
        }
    }
}

/// One verb from the host's action catalog. Never a free command.
struct ActionItem: Hashable, Identifiable {
    var id: String
    var label: String
    var subtitle: String?
    /// "start", "accounts", "send", "pc", "power".
    var group: String
    var risk: ActionRisk
    var symbol: String?
    /// What happens and what you lose, said before a risky action.
    var consequence: String?
    /// Shut down also needs the word typed.
    var typedConfirm: String?
    /// The host's parameters; required ones the phone can't fill by itself
    /// open a form first.
    var params: [PowerParam] = []
    /// Params already chosen (a before-trip fix): sent as is, not asked for.
    var preset: [String: JSONValue] = [:]
}

struct ActionResult: Hashable {
    var actionId: String
    var requestId: String
    /// "accepted", "needsConfirm", "progress", "done", "failed".
    var state: String
    var message: String?
    /// Output lines (proc.top, audit.tail, claude.recent ...).
    var lines: [String] = []
}

extension ActionResult: Identifiable { var id: String { requestId } }

/// The host wants the Face ID proof for a request (high-risk action or
/// accounts "Move anyway").
struct PendingConfirm: Identifiable, Hashable {
    /// action: a catalog action; forceMove: Move anyway; accounts: an
    /// account switch (switchAll, setActive, undoSwitch, accepting a suggestion);
    /// routine: a high-risk routine.
    enum Kind: Hashable { case action, forceMove, accounts, routine }
    var requestId: String
    var kind: Kind
    var title: String
    var summary: String?
    var nonce: String
    var id: String { requestId }
}

/// Last lines of a session's transcript (the helper tails the last 64 KB).
struct TranscriptTail: Codable, Hashable {
    var sessionId: String
    var lines: [String]
}
