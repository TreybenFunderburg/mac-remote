import Foundation
import Network
import UIKit
import UserNotifications

// Remote push (host-win/README-away.md): registration with APNs, the
// notification categories, and answering a prompt from a notification on a
// short control connection of its own (the app may have been closed).

/// UIKit hooks the SwiftUI App can't give: the notification delegate must be
/// set before launch ends, so an action picked while the app was closed is
/// delivered; and the APNs token arrives here.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        PitNotifier.shared.setUp()
        #if DEBUG
        // Simulator screenshots and tests: no APNs.
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["pitwallMock"] != nil { return true }
        #endif
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushRegistrar.shared.update(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // The simulator and builds without the push entitlement land here; the
        // Before-trip page shows no device for this phone.
    }
}

/// Category and action ids shared with the host's push payloads.
enum PushIDs {
    static let claude = "cwbr.claude"
    static let claudeRisky = "cwbr.claudeRisky"
    static let claudeOpen = "cwbr.claudeOpen"
    static let info = "cwbr.info"
    static let yes = "cwbr.yes"
    static let no = "cwbr.no"
    static let open = "cwbr.open"

    static func categories() -> [UNNotificationCategory] {
        // Yes and No need the phone unlocked, but no Face ID: the host only
        // takes them for the same prompt, and Yes only for a low-risk one.
        let yes = UNNotificationAction(identifier: Self.yes, title: "Yes", options: [.authenticationRequired])
        let no = UNNotificationAction(identifier: Self.no, title: "No", options: [.authenticationRequired, .destructive])
        let open = UNNotificationAction(identifier: Self.open, title: "Open", options: [.foreground])
        return [
            UNNotificationCategory(identifier: claude, actions: [yes, no, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: claudeRisky, actions: [no, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: claudeOpen, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: info, actions: [], intentIdentifiers: []),
        ]
    }
}

/// What a tap on a remote notification means.
enum PushResponse: Equatable {
    /// Answer through the host, in the background.
    case answer(ActionRequestWire)
    /// Bring the app forward on that session (by the host's session ref).
    case openSession(ref: String)
    /// Bring the app forward on the Away sheet.
    case openAway(AwayPage)
    /// Bring the app forward, nothing else.
    case openApp

    /// `action` is the notification action id (or the default/dismiss id);
    /// `cwbr` is the payload's "cwbr" dictionary.
    static func from(action: String, cwbr: [String: Any], requestId: String = UUID().uuidString) -> PushResponse? {
        let kind = cwbr["kind"] as? String ?? ""
        if action == UNNotificationDismissActionIdentifier { return nil }
        if kind == "claude", let ref = cwbr["session"] as? String, !ref.isEmpty {
            if action == PushIDs.yes || action == PushIDs.no {
                guard let at = (cwbr["statusAt"] as? NSNumber)?.doubleValue else { return .openSession(ref: ref) }
                let params: [String: JSONValue] = [
                    "session": .string(ref), "statusAt": .number(at.rounded()),
                    "choice": .string(action == PushIDs.yes ? "yes" : "no"), "via": .string("push"),
                ]
                return .answer(ActionRequestWire(id: requestId, action: "claude.answer", params: params))
            }
            return .openSession(ref: ref)
        }
        switch kind {
        case "pcOffline", "pcBack", "hostDown", "update": return .openAway(.power)
        case "disk", "health", "test": return .openAway(.trip)
        default: return .openApp
        }
    }
}

/// The client side of one control connection, as a pure state machine so it
/// is testable: frames in, frames out, then a result.
struct OneShotMachine {
    enum Step: Equatable {
        case send(Data)
        case finish(Result)
        case none
    }
    enum Result: Equatable {
        case done
        case failed(String)
    }
    enum Phase { case challenge, hello, result, finished }

    let link: PairingLink
    let request: ActionRequestWire
    private(set) var phase = Phase.challenge

    init(link: PairingLink, request: ActionRequestWire) { self.link = link; self.request = request }

    mutating func handle(type: UInt8, payload: Data) -> Step {
        switch (phase, type) {
        case (_, MessageType.ping.rawValue):
            // The host drops a client silent for 10 s: echo the timestamp.
            return payload.count >= 8 ? .send(Framing.encode(rawType: MessageType.pong.rawValue, payload.prefix(8))) : .none
        case (.challenge, MessageType.authChallenge.rawValue):
            guard let hello = link.helloPayload(challenge: payload, caps: ClientCaps.control) else {
                phase = .finished
                return .finish(.failed("the PC sent a bad challenge"))
            }
            phase = .hello
            return .send(Framing.encode(rawType: MessageType.hello.rawValue, hello))
        case (.hello, MessageType.helloFail.rawValue), (.challenge, MessageType.helloFail.rawValue):
            phase = .finished
            return .finish(.failed("the PC refused this phone's pairing"))
        case (.hello, MessageType.helloOK.rawValue):
            phase = .result
            return .send(PowerWire.request(request))
        case (.result, MessageType.actionUpdate.rawValue):
            guard let u = PowerWire.decode(ActionUpdateWire.self, payload), u.id == request.id else { return .none }
            switch u.state {
            case "done":
                phase = .finished
                return .finish(.done)
            case "failed":
                phase = .finished
                return .finish(.failed(u.error ?? "the PC refused the answer"))
            case "needsConfirm":
                phase = .finished
                return .finish(.failed("this answer needs the app"))
            default:
                return .none
            }
        default:
            return .none
        }
    }
}

/// One short control connection: authenticate, send one action, wait for its
/// result, close. Used when a notification answer comes in and the app has
/// no live connection of its own.
final class ControlOneShot: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cwbr.oneshot")
    private var machine: OneShotMachine
    private let endpoint: NWEndpoint
    private var connection: NWConnection?
    private var buffer = Data()
    private var continuation: CheckedContinuation<OneShotMachine.Result, Never>?

    init(endpoint: NWEndpoint, link: PairingLink, request: ActionRequestWire) {
        self.endpoint = endpoint
        machine = OneShotMachine(link: link, request: request)
    }

    /// The saved pairing and the address to use, like ConnectView's: the
    /// favorite that holds this link, else the host typed last, else the link's.
    static func savedTarget() -> (NWEndpoint, PairingLink)? {
        guard let text = WindowsPairingStore.load(), let link = PairingLink(text),
              let port = NWEndpoint.Port(rawValue: link.port) else { return nil }
        var host = link.host
        if let fav = FavoritesStore.load().first(where: { $0.kind == .windowsV2 && FavoritesStore.secret(for: $0.id) == text }) {
            host = fav.host
        } else if let typed = UserDefaults.standard.string(forKey: "lastWindowsHost"), !typed.isEmpty {
            host = typed
        }
        return (.hostPort(host: NWEndpoint.Host(host), port: port), link)
    }

    func run(timeout: TimeInterval = 20) async -> OneShotMachine.Result {
        await withCheckedContinuation { cont in
            queue.async {
                self.continuation = cont
                let params = NWParameters(tls: self.machine.link.tlsOptions(queue: self.queue))
                params.includePeerToPeer = false
                if let tcp = params.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options {
                    tcp.noDelay = true
                    tcp.connectionTimeout = 8
                }
                let conn = NWConnection(to: self.endpoint, using: params)
                self.connection = conn
                conn.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .failed(let e): self?.finish(.failed("couldn't reach the PC (\(e.localizedDescription))"))
                    case .waiting(let e): self?.finish(.failed("couldn't reach the PC (\(e.localizedDescription))"))
                    default: break
                    }
                }
                conn.start(queue: self.queue)
                self.receive()
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failed("the PC didn't answer in \(Int(timeout)) s"))
                }
            }
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            for (type, payload) in Framing.drainRaw(&self.buffer) {
                switch self.machine.handle(type: type, payload: payload) {
                case .send(let frame): self.connection?.send(content: frame, completion: .contentProcessed { _ in })
                case .finish(let r): return self.finish(r)
                case .none: break
                }
            }
            if done || error != nil { return self.finish(.failed("the PC closed the connection")) }
            self.receive()
        }
    }

    /// On `queue`. The first result wins.
    private func finish(_ r: OneShotMachine.Result) {
        guard let c = continuation else { return }
        continuation = nil
        connection?.cancel()
        connection = nil
        c.resume(returning: r)
    }
}

/// Handles remote-notification responses. Answers run on a one-shot
/// connection; opening hands over to the app's UI by notification.
@MainActor
enum PushActions {
    /// Test seam: the transport for an answer (default: ControlOneShot).
    static var transport: (ActionRequestWire) async -> OneShotMachine.Result = { request in
        guard let (endpoint, link) = ControlOneShot.savedTarget() else { return .failed("this phone has no saved PC") }
        return await ControlOneShot(endpoint: endpoint, link: link, request: request).run()
    }

    static func handle(action: String, cwbr: [String: Any], sessionName: String?) async {
        guard let response = PushResponse.from(action: action, cwbr: cwbr) else { return }
        switch response {
        case .answer(let request):
            let result = await transport(request)
            if case .failed(let why) = result {
                PitNotifier.shared.postAnswerFailed(name: sessionName ?? (cwbr["sessionName"] as? String), why: why)
            }
        case .openSession(let ref):
            NotificationCenter.default.post(name: .pitNotificationOpenRef, object: ref)
        case .openAway(let page):
            NotificationCenter.default.post(name: .pitOpenAway, object: page.rawValue)
        case .openApp:
            break
        }
    }
}

extension Notification.Name {
    /// A remote notification asked to open a session; object is the host's session ref.
    static let pitNotificationOpenRef = Notification.Name("pitNotificationOpenRef")
    /// Open the Away sheet; object is an AwayPage raw value.
    static let pitOpenAway = Notification.Name("pitOpenAway")
}
