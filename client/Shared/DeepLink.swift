import Foundation

/// Something a widget, control, Shortcut or Siri asked the app to do. It
/// never runs by itself: the app shows a confirmation first (the PC changes
/// only after a tap in the app, and Face ID where the action needs it).
enum PendingCommand: Codable, Equatable, Hashable {
    case runRoutine(String)
    case lockPC
    case wakePC
    case answerYes
    case gameMode(Bool)

    struct Stored: Codable { var command: PendingCommand; var at: Date }
    static let key = "cwbPendingCommand.v1"
    /// An intent older than this is dropped (the user moved on).
    static let maxAge: TimeInterval = 5 * 60

    /// Short words for the confirmation sheet's title.
    var title: String {
        switch self {
        case .runRoutine(let id): return id == "away" ? "Run Away mode" : id == "game" ? "Turn Game mode on" : "Run \(id)"
        case .lockPC: return "Lock the PC"
        case .wakePC: return "Wake the PC"
        case .answerYes: return "Answer Yes"
        case .gameMode(let on): return on ? "Turn Game mode on" : "Turn Game mode off"
        }
    }

    static func post(_ c: PendingCommand, to d: UserDefaults = WidgetGroup.store, now: Date = Date()) {
        if let data = try? JSONEncoder().encode(Stored(command: c, at: now)) { d.set(data, forKey: key) }
    }

    /// The waiting command, removed; nil if none or too old.
    static func take(from d: UserDefaults = WidgetGroup.store, now: Date = Date()) -> PendingCommand? {
        guard let data = d.data(forKey: key) else { return nil }
        d.removeObject(forKey: key)
        guard let s = try? JSONDecoder().decode(Stored.self, from: data),
              now.timeIntervalSince(s.at) >= -60, now.timeIntervalSince(s.at) <= maxAge else { return nil }
        return s.command
    }
}

/// cwbremote:// links: widgets open a tab, controls and intents open a
/// confirmation. Anything else is ignored.
///   cwbremote://tab/<wall|sessions|waiting|screen|actions|accounts>
///   cwbremote://session/<id>
///   cwbremote://routine/<id>
///   cwbremote://do/<lock|wake|answer-yes|game-on|game-off>
enum DeepLink: Equatable {
    enum Tab: String, CaseIterable { case wall, sessions, waiting, screen, actions, accounts }
    case tab(Tab)
    case session(String)
    case command(PendingCommand)

    static let scheme = "cwbremote"
    private static let idChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:")

    static func validId(_ s: String) -> Bool {
        (1...64).contains(s.count) && s.unicodeScalars.allSatisfy { idChars.contains($0) }
    }

    var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        switch self {
        case .tab(let t): c.host = "tab"; c.path = "/" + t.rawValue
        case .session(let id): c.host = "session"; c.path = "/" + id
        case .command(let cmd):
            switch cmd {
            case .runRoutine(let id): c.host = "routine"; c.path = "/" + id
            case .lockPC: c.host = "do"; c.path = "/lock"
            case .wakePC: c.host = "do"; c.path = "/wake"
            case .answerYes: c.host = "do"; c.path = "/answer-yes"
            case .gameMode(let on): c.host = "do"; c.path = on ? "/game-on" : "/game-off"
            }
        }
        return c.url ?? URL(string: "cwbremote://tab/wall")!
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let host = url.host?.lowercased() else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 1, let arg = parts.first, url.query == nil, url.fragment == nil else { return nil }
        switch host {
        case "tab":
            guard let t = Tab(rawValue: arg.lowercased()) else { return nil }
            self = .tab(t)
        case "session":
            guard Self.validId(arg) else { return nil }
            self = .session(arg)
        case "routine":
            guard Self.validId(arg) else { return nil }
            self = .command(.runRoutine(arg))
        case "do":
            switch arg.lowercased() {
            case "lock": self = .command(.lockPC)
            case "wake": self = .command(.wakePC)
            case "answer-yes": self = .command(.answerYes)
            case "game-on": self = .command(.gameMode(true))
            case "game-off": self = .command(.gameMode(false))
            default: return nil
            }
        default: return nil
        }
    }
}

extension Notification.Name {
    /// An App Intent ran inside the app's own process: look at the inbox now.
    static let cwbPendingCommand = Notification.Name("cwbPendingCommand")
}
