import Foundation
import Network
import UIKit
import Combine

/// Discovers hosts on the LAN and maintains the control connection.
@MainActor
final class RemoteClient: ObservableObject {

    enum Status: Equatable {
        case idle
        case connecting
        case connected
        /// The connection dropped; retrying with backoff. RemoteView stays up
        /// with the last frame frozen. The value is the attempt number.
        case reconnecting(Int)
        case failed(String)

        /// Connected, or briefly reconnecting: the remote view stays on screen.
        var showsRemote: Bool {
            switch self {
            case .connected, .reconnecting: return true
            default: return false
            }
        }
    }

    /// Network the phone is on, for the quality ceiling (plan 2, adaptive bitrate).
    enum PathKind: String { case wifi, cellular, constrained, other, none }

    /// Auto: the host adapts below a ceiling set by the network type.
    /// Data saver: always the Low Data Mode ceiling.
    enum QualityMode: String { case auto, dataSaver }

    struct Discovered: Identifiable, Hashable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }

    @Published var status: Status = .idle
    @Published var hosts: [Discovered] = []
    @Published var hostInfo: HostInfo?
    @Published var framesPerSecond: Int = 0
    @Published var hasVideo = false
    /// True when the Mac's focused element accepts typing. Drives the phone's
    /// keyboard automatically so clicking into a field just works.
    @Published var textInputFocused = false

    // Session statistics for the control bar (Windows host).
    @Published var rttMs: Int?
    @Published var hostMbps: Double?
    @Published var rxMbps: Double = 0
    @Published var sessionBytes: Int64 = 0
    @Published var pathKind: PathKind = .other
    @Published var qualityMode: QualityMode =
        QualityMode(rawValue: UserDefaults.standard.string(forKey: "qualityMode") ?? "") ?? .auto {
        didSet {
            UserDefaults.standard.set(qualityMode.rawValue, forKey: "qualityMode")
            sendQualityCeiling()
        }
    }
    /// Short notice for the remote view ("Copied from the PC").
    @Published var notice: String?
    /// The PC's monitors (Windows host), from `displayList`; the picker shows
    /// when there is more than one.
    @Published var displays: [HostDisplay] = []
    @Published var currentDisplay = 0
    /// Last `hostStatus` byte: 1 locked, 2 unlocked, 3 secure desktop,
    /// 4 capture lost, 5 displays changed. nil until the host reports one.
    @Published var hostStatus: UInt8?

    /// Power-tools, accounts and away-ready messages (0x40-0x8F) for LiveControlSource.
    /// Until one is set for this session they wait in `controlBacklog`: the
    /// host sends its catalog right after helloOK, before the Pit Wall for a
    /// new host exists. Setting it replays them on the next main-loop turn,
    /// after the store has attached the source.
    var onControlMessage: ((UInt8, Data) -> Void)? {
        didSet {
            guard onControlMessage != nil, !controlBacklog.isEmpty else { return }
            let gen = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.generation, let deliver = self.onControlMessage else { return }
                let queued = self.controlBacklog
                self.controlBacklog.removeAll()
                for (raw, payload) in queued { deliver(raw, payload) }
            }
        }
    }
    private var controlBacklog: [(UInt8, Data)] = []
    /// The streamed monitor's taskbar and DPI scale (Windows host, 0x54).
    @Published var displayInfo: DisplayInfoWire?

    /// This PC's pairing key (Windows pairings only). Face ID proofs never use
    /// it directly: they read the confirm key from its Face ID Keychain item
    /// (ConfirmKeyStore), which this key only names and, once, fills.
    var pairingKey: Data? {
        guard case .windowsV2(let link) = profile else { return nil }
        return link.key
    }

    /// Where and how to open a second, control-only connection to this PC
    /// (the Files transfer channel). Windows pairings only.
    var transferRoute: (endpoint: NWEndpoint, link: PairingLink)? {
        guard case .windowsV2(let link) = profile, let ep = connection?.endpoint ?? target else { return nil }
        return (ep, link)
    }

    /// The host has the Files tab (hello features).
    var hasFiles: Bool { hostInfo?.features?.contains("files") == true }

    /// Where the PC's pointer is (normalized), from `cursorPos`; nil until the
    /// host reports it. Not @Published: it changes at the video frame rate.
    private(set) var cursor: CGPoint?
    private(set) var cursorFromHost = false
    var onCursor: ((CGPoint) -> Void)?

    /// Owns the display layer the screen view renders into.
    let decoder = H264Decoder()

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var rxBuffer = Data()
    private let queue = DispatchQueue(label: "macremote.client")

    private var frameCount = 0
    private var fpsTimer: Timer?
    private var rxWindowBytes = 0

    // Reconnect state.
    private var target: NWEndpoint?
    private var fallbackTarget: NWEndpoint?
    private var triedFallback = false
    private var everConnected = false
    private var reconnectAttempt = 0
    private var reconnectStarted: Date?
    private var reconnectTask: Task<Void, Never>?
    private var generation = 0
    private var lastRx = Date()
    private var pathChangedAt: Date?
    private var heartbeat: Timer?
    private var viabilityTask: Task<Void, Never>?
    private let pathMonitor = NWPathMonitor()
    private var lastPath: NWPath?
    /// The saved favorite this session belongs to, to remember its last IP.
    var favoriteID: UUID?

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.pathUpdated(path) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "macremote.path"))
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.returnedToForeground() }
        }
    }

    // MARK: - Discovery

    func startDiscovery() {
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(
            for: .bonjour(type: serviceType, domain: nil), using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.hosts = results.compactMap { result in
                    guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                    return Discovered(id: name, name: name, endpoint: result.endpoint)
                }
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    // MARK: - Connection

    /// How to secure and authenticate a connection.
    /// `macV1`: CJ's Mac host, TLS-PSK with the pairing code (unchanged).
    /// `windowsV2`: the Windows host, pinned TLS 1.3 + key challenge (WindowsHost.swift).
    enum ConnectionProfile {
        case macV1(token: String)
        case windowsV2(PairingLink)
    }

    private var profile: ConnectionProfile?

    func connect(to endpoint: NWEndpoint, token: String) {
        connect(to: endpoint, profile: .macV1(token: token))
    }

    /// User-initiated connect: a fresh session (reconnects reuse the target).
    func connect(to endpoint: NWEndpoint, profile: ConnectionProfile, fallback: NWEndpoint? = nil) {
        disconnect()
        // Another host's Pit Wall must not get this one's messages: they
        // queue until the new one attaches.
        onControlMessage = nil
        status = .connecting
        self.profile = profile
        if case .windowsV2(let link) = profile {
            // The Face ID Keychain item for this pairing (adding it needs no Face ID).
            DispatchQueue.global(qos: .utility).async { ConfirmKeyStore.ensure(pairingKey: link.key) }
        }
        target = endpoint
        fallbackTarget = fallback
        triedFallback = false
        everConnected = false
        open(endpoint)
    }

    private func open(_ endpoint: NWEndpoint) {
        guard let profile else { return }
        generation += 1
        let gen = generation
        connection?.cancel()
        rxBuffer.removeAll()

        let tls: NWProtocolTLS.Options
        switch profile {
        case .macV1(let token): tls = Self.tlsOptions(psk: token)
        case .windowsV2(let link): tls = link.tlsOptions(queue: queue)
        }
        let params = NWParameters(tls: tls)
        params.includePeerToPeer = false

        // Input events are tiny; without this Nagle holds them for up to 40ms,
        // which reads as cursor lag no amount of video tuning would fix.
        if let tcp = params.defaultProtocolStack
            .internetProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            // Windows Firewall drops connection attempts to a closed port
            // silently, so a reconnect attempt waits this long before trying again.
            tcp.connectionTimeout = everConnected ? 5 : 8
        }

        let conn = NWConnection(to: endpoint, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch state {
                case .ready:
                    self.lastRx = Date()
                    // v2 is connected only once the key challenge passes and
                    // helloOK arrives; v1 keeps its original behaviour.
                    if case .macV1 = self.profile { self.markConnected() }
                case .waiting(let err):
                    self.connectionLost("waiting: \(err)", error: err)
                case .failed(let err):
                    self.connectionLost("failed: \(err)", error: err)
                case .cancelled:
                    break
                default:
                    break
                }
            }
        }
        conn.viabilityUpdateHandler = { [weak self] viable in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.viabilityTask?.cancel()
                guard !viable else { return }
                // Not viable for 2 s: the path is gone; reconnect.
                self.viabilityTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, gen == self.generation else { return }
                    self.connectionLost("not viable for 2 s", error: nil)
                }
            }
        }

        conn.start(queue: queue)
        receive(on: conn, gen: gen)
    }

    /// A connection ended or stalled. Before the first success it is a connect
    /// failure (try the saved IP once, then report); after it, reconnect.
    private func connectionLost(_ why: String, error: NWError?) {
        debugLog("connection lost: \(why)")
        if everConnected {
            scheduleReconnect()
            return
        }
        if let fallback = fallbackTarget, !triedFallback {
            triedFallback = true
            debugLog("trying the saved address")
            open(fallback)
            return
        }
        connection?.cancel()
        generation += 1
        var windows = false
        if case .windowsV2 = profile { windows = true }
        status = .failed(error.map { Self.explain($0, windows: windows) } ?? "Couldn't reach the host.")
    }

    private func markConnected() {
        status = .connected
        everConnected = true
        reconnectAttempt = 0
        reconnectStarted = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        startFPSCounter()
        startHeartbeat()
        sendQualityCeiling()
        UIApplication.shared.isIdleTimerDisabled = true
        rememberAddress()
        debugLog("connected")
    }

    /// Backoff 0.5, 1, 2, 4, then 8 s; gives up after 2 minutes.
    private func scheduleReconnect() {
        guard everConnected, let target, reconnectTask == nil else { return }
        generation += 1          // ignore the old connection's callbacks
        connection?.cancel()
        connection = nil
        viabilityTask?.cancel()
        if reconnectStarted == nil { reconnectStarted = Date() }
        if Date().timeIntervalSince(reconnectStarted!) > 120 {
            debugLog("gave up reconnecting")
            let name = hostInfo?.hostName ?? "the host"
            disconnect()
            status = .failed("Lost the connection to \(name).")
            return
        }
        reconnectAttempt += 1
        status = .reconnecting(reconnectAttempt)
        let delays: [Double] = [0.5, 1, 2, 4, 8]
        let delay = delays[min(reconnectAttempt - 1, delays.count - 1)]
        debugLog("reconnect attempt \(reconnectAttempt) in \(delay) s")
        reconnectTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.open(target)
        }
    }

    /// v2 hosts ping every second, so 4 s of silence means the path is dead
    /// (1.5 s right after the phone changed networks).
    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.status == .connected, case .windowsV2 = self.profile else { return }
                let silent = Date().timeIntervalSince(self.lastRx)
                let recentSwitch = self.pathChangedAt.map { Date().timeIntervalSince($0) < 10 } ?? false
                if silent > 4 || (recentSwitch && silent > 1.5) {
                    self.connectionLost("no data for \(String(format: "%.1f", silent)) s", error: nil)
                }
            }
        }
    }

    private func returnedToForeground() {
        guard status.showsRemote else { return }
        if Date().timeIntervalSince(lastRx) > 2 {
            reconnectAttempt = 0
            reconnectStarted = nil
            reconnectTask?.cancel()
            reconnectTask = nil
            connectionLost("back in the foreground", error: nil)
        }
    }

    private func pathUpdated(_ path: NWPath) {
        let kind: PathKind
        if path.status != .satisfied { kind = .none }
        else if path.isConstrained { kind = .constrained }
        else if path.usesInterfaceType(.cellular) || path.isExpensive { kind = .cellular }
        else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) { kind = .wifi }
        else { kind = .other }
        let changed = lastPath != nil && kind != pathKind
        lastPath = path
        pathKind = kind
        guard changed else { return }
        debugLog("network is now \(kind.rawValue)")
        pathChangedAt = Date()
        if status == .connected { sendQualityCeiling() }
        // Waiting out a backoff while the network just came back: try now.
        if case .reconnecting = status, kind != .none, let target, reconnectTask != nil {
            reconnectTask?.cancel()
            reconnectTask = nil
            open(target)
        }
    }

    /// Ceiling by network (plan 2): Wi-Fi 12 Mbit/s, 60 fps, 1920 (iPad 2560);
    /// cellular 4 / 30 / 1600; Low Data Mode or Data saver 1.5 / 24 / 1280.
    func qualityCeiling() -> (bps: UInt32, fps: UInt8, width: UInt16) {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if qualityMode == .dataSaver || pathKind == .constrained { return (1_500_000, 24, 1280) }
        if pathKind == .cellular { return (4_000_000, 30, 1600) }
        return (12_000_000, 60, pad ? 2560 : 1920)
    }

    func sendQualityCeiling() {
        guard (hostInfo?.protocolVersion ?? 1) >= 2, status == .connected else { return }
        let c = qualityCeiling()
        send(.setQuality2, Data.from(u32: c.bps) + Data([c.fps]) + Data.from(u16: c.width) + Data([1]))
    }

    private func rememberAddress() {
        guard let id = favoriteID,
              case .hostPort(let host, _)? = connection?.currentPath?.remoteEndpoint else { return }
        if case .ipv4(let addr) = host {
            FavoritesStore.rememberAddress("\(addr)", for: id)
        }
    }

    private func debugLog(_ message: String) {
        #if DEBUG
        print("[mrw \(Self.stamp.string(from: Date()))] \(message)")
        #endif
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func connect(toHost host: String, port: UInt16 = defaultPort, token: String) {
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        connect(to: .hostPort(host: NWEndpoint.Host(host), port: p), token: token)
    }

    /// Windows host by host name or IP (a Tailscale MagicDNS name or 100.x
    /// address). `fallbackIP`: the address that worked last time, tried once
    /// if the name doesn't resolve.
    func connect(toHost host: String, link: PairingLink, fallbackIP: String? = nil) {
        guard let p = NWEndpoint.Port(rawValue: link.port) else { return }
        let fallback = fallbackIP.flatMap { $0 == host ? nil : NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: p) }
        connect(to: .hostPort(host: NWEndpoint.Host(host), port: p), profile: .windowsV2(link), fallback: fallback)
    }

    func disconnect() {
        generation += 1
        connection?.cancel()
        connection = nil
        profile = nil
        target = nil
        fallbackTarget = nil
        everConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectStarted = nil
        reconnectAttempt = 0
        viabilityTask?.cancel()
        heartbeat?.invalidate()
        heartbeat = nil
        rxBuffer.removeAll()
        fpsTimer?.invalidate()
        fpsTimer = nil
        decoder.reset()
        hostInfo = nil
        framesPerSecond = 0
        rttMs = nil
        hostMbps = nil
        rxMbps = 0
        sessionBytes = 0
        cursor = nil
        cursorFromHost = false
        displays = []
        currentDisplay = 0
        displayInfo = nil
        hostStatus = nil
        controlBacklog.removeAll()
        favoriteID = nil
        UIApplication.shared.isIdleTimerDisabled = false
        status = .idle
    }

    private func receive(on conn: NWConnection, gen: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                Task { @MainActor in
                    guard gen == self.generation else { return }
                    self.lastRx = Date()
                    self.sessionBytes += Int64(data.count)
                    self.rxWindowBytes += data.count
                    self.rxBuffer.append(data)
                    for (raw, payload) in Framing.drainRaw(&self.rxBuffer) {
                        if raw == MessageType.displayInfo.rawValue {
                            self.displayInfo = PowerWire.decode(DisplayInfoWire.self, payload)
                        } else if ControlWireID.isControl(raw) {
                            if let deliver = self.onControlMessage, self.controlBacklog.isEmpty {
                                deliver(raw, payload)
                            } else if self.controlBacklog.count < 64 {
                                self.controlBacklog.append((raw, payload))
                            }
                        } else if let type = MessageType(rawValue: raw) {
                            self.handle(type, payload)
                        }
                        // Other unknown types are dropped, not fatal.
                    }
                }
            }
            if isComplete || error != nil {
                conn.cancel()
                Task { @MainActor in
                    guard gen == self.generation else { return }
                    self.connectionLost(isComplete ? "closed by the host" : "receive error", error: error)
                }
                return
            }
            self.receive(on: conn, gen: gen)
        }
    }

    private func handle(_ type: MessageType, _ payload: Data) {
        switch type {
        case .videoConfig:
            decoder.setParameterSets(payload)
        case .videoFrame:
            decoder.decode(payload)
            frameCount += 1
        case .focusState:
            textInputFocused = payload.u8(0) == 1
        case .authChallenge:
            guard case .windowsV2(let link) = profile,
                  let hello = link.helloPayload(challenge: payload) else { return }
            send(.hello, hello)
        case .helloOK:
            hostInfo = try? JSONDecoder().decode(HostInfo.self, from: payload)
            if let id = favoriteID { FavoritesStore.setOS(hostInfo?.os, for: id) }
            if case .windowsV2 = profile, status != .connected {
                markConnected()
            }
        case .ping:
            send(.pong, payload.prefix(8))
            if payload.count >= 16 {
                rttMs = Int(payload.u32(8) / 1000)
                hostMbps = Double(payload.u32(12)) / 1_000_000
            }
        case .hostStatus:
            hostStatus = payload.u8(0)
        case .cursorPos:
            let p = CGPoint(x: CGFloat(payload.f32(0)), y: CGFloat(payload.f32(4)))
            cursor = p
            cursorFromHost = true
            onCursor?(p)
        case .displayList:
            guard payload.count >= 2 else { break }
            let b = [UInt8](payload)
            var list: [HostDisplay] = []
            for i in 0..<Int(b[0]) where 2 + 5 * i + 5 <= b.count {
                let o = 2 + 5 * i
                list.append(HostDisplay(width: Int(b[o]) << 8 | Int(b[o + 1]),
                                        height: Int(b[o + 2]) << 8 | Int(b[o + 3]),
                                        primary: b[o + 4] & 1 != 0))
            }
            displays = list
            currentDisplay = Int(b[1])
        case .clipboardText:
            let text = String(decoding: payload, as: UTF8.self)
            UIPasteboard.general.string = text
            notice = text.isEmpty ? "The PC's clipboard has no text" : "Copied from the PC"
        case .helloFail:
            // A rejected key won't get better by retrying.
            everConnected = false
            reconnectTask?.cancel()
            reconnectTask = nil
            target = nil
            let reason = String(decoding: payload, as: UTF8.self)
            switch reason {
            case "screen-recording-denied":
                status = .failed("The Mac needs Screen Recording permission granted to MacRemote Host.")
            case "auth-failed":
                status = .failed("The \(linkNoun) rejected the pairing key. Pair again with a new link.")
            default:
                status = .failed(reason)
            }
        default:
            break
        }
    }

    /// "PC" or "Mac", from the pairing link, before helloOK says.
    private var linkNoun: String {
        guard case .windowsV2(let link) = profile else { return "Mac" }
        return (HostPlatform(os: link.os) ?? .windows).noun
    }

    private func startFPSCounter() {
        fpsTimer?.invalidate()
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.framesPerSecond = self.frameCount
                self.frameCount = 0
                self.rxMbps = Double(self.rxWindowBytes) * 8 / 1_000_000
                self.rxWindowBytes = 0
            }
        }
    }

    // MARK: - Sending input

    private func send(_ type: MessageType, _ payload: Data = Data()) {
        guard let conn = connection, conn.state == .ready else { return }
        conn.send(content: Framing.encode(type, payload), completion: .idempotent)
    }

    /// For input helpers in other files (WindowsKeys.swift).
    func sendRaw(_ type: MessageType, _ payload: Data) { send(type, payload) }

    /// A control-channel message by raw type (ControlWire.swift).
    func sendRawType(_ type: UInt8, _ payload: Data) {
        guard let conn = connection, conn.state == .ready else { return }
        conn.send(content: Framing.encode(rawType: type, payload), completion: .idempotent)
    }

    /// Ctrl+Alt+Del through the host's secure-desktop service.
    func sendSecureAttention() { send(.secureAttention) }

    /// Reconnect now instead of waiting out the backoff (the reconnect card's
    /// Retry now).
    func retryNow() {
        guard case .reconnecting = status, let target else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        open(target)
    }

    func sendMouseMove(nx: Float, ny: Float) {
        send(.mouseMove, Data.from(f32: nx) + Data.from(f32: ny))
    }

    func sendClick(_ button: MouseButton, nx: Float, ny: Float) {
        let coords = Data.from(f32: nx) + Data.from(f32: ny)
        send(.mouseDown, Data([button.rawValue]) + coords)
        send(.mouseUp, Data([button.rawValue]) + coords)
    }

    func sendMouseDown(_ button: MouseButton, nx: Float, ny: Float) {
        send(.mouseDown, Data([button.rawValue]) + Data.from(f32: nx) + Data.from(f32: ny))
    }

    func sendMouseUp(_ button: MouseButton, nx: Float, ny: Float) {
        send(.mouseUp, Data([button.rawValue]) + Data.from(f32: nx) + Data.from(f32: ny))
    }

    func sendScroll(dx: Float, dy: Float) {
        send(.scroll, Data.from(f32: dx) + Data.from(f32: dy))
    }

    /// Relative cursor delta, in points — trackpad mode.
    func sendMouseMoveRelative(dx: Float, dy: Float) {
        send(.mouseMoveRel, Data.from(f32: dx) + Data.from(f32: dy))
        // A host that doesn't report its pointer (the Mac host): estimate it,
        // so the trackpad-overlay view can still follow the cursor.
        if !cursorFromHost, let info = hostInfo, info.displayWidth > 0 {
            var c = cursor ?? CGPoint(x: 0.5, y: 0.5)
            c.x = min(max(c.x + CGFloat(dx) / CGFloat(info.displayWidth), 0), 1)
            c.y = min(max(c.y + CGFloat(dy) / CGFloat(info.displayHeight), 0), 1)
            cursor = c
            onCursor?(c)
        }
    }

    /// Asks the PC for its clipboard text; the answer lands on this device's
    /// clipboard (handle(.clipboardText)).
    func requestHostClipboard() { send(.clipboardRequest) }

    /// Streams another of the PC's monitors; input follows it.
    func selectDisplay(_ index: Int) {
        guard displays.indices.contains(index), index != currentDisplay else { return }
        send(.selectDisplay, Data([UInt8(index)]))
    }

    /// Puts this device's clipboard text on the PC's clipboard.
    func sendClipboardToHost() {
        guard let text = UIPasteboard.general.string else {
            notice = "This device's clipboard has no text"
            return
        }
        send(.clipboardText, Data(text.utf8))
        notice = "Sent to the PC's clipboard"
    }

    /// phase: 1 began, 2 changed, 4 ended. modifiers: 1=cmd 2=shift 4=opt 8=ctrl
    func sendScrollPhased(dx: Float, dy: Float, phase: UInt8, modifiers: UInt8 = 0) {
        send(.scrollPhased,
             Data.from(f32: dx) + Data.from(f32: dy) + Data([phase, modifiers]))
    }

    /// Click wherever the cursor currently is. Trackpad mode moves the cursor
    /// relatively, so there is no screen coordinate to send — a 1-byte payload
    /// tells the host to leave the cursor where it is rather than warp it.
    func sendClickAtCursor(_ button: MouseButton) {
        send(.mouseDown, Data([button.rawValue]))
        send(.mouseUp, Data([button.rawValue]))
    }

    func sendButtonAtCursor(_ button: MouseButton, down: Bool) {
        send(down ? .mouseDown : .mouseUp, Data([button.rawValue]))
    }

    func sendText(_ text: String) {
        send(.text, Data(text.utf8))
    }

    func sendKey(keyCode: UInt16, modifiers: UInt16) {
        send(.key, Data([1]) + Data.from(u16: keyCode) + Data.from(u16: modifiers))
        send(.key, Data([0]) + Data.from(u16: keyCode) + Data.from(u16: modifiers))
    }

    /// `mbps` is the H.264 target bitrate in Mbit/s.
    func setQuality(mbps: UInt8, fps: UInt8, maxWidth: UInt16) {
        send(.setQuality, Data([mbps, fps]) + Data.from(u16: maxWidth))
    }

    // MARK: - Helpers

    private static func tlsOptions(psk: String) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let key = Data(psk.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("macremote".utf8).withUnsafeBytes { DispatchData(bytes: $0) }

        sec_protocol_options_add_pre_shared_key(
            options.securityProtocolOptions,
            key as __DispatchData,
            identity as __DispatchData)

        sec_protocol_options_append_tls_ciphersuite(
            options.securityProtocolOptions,
            tls_ciphersuite_t.CHACHA20_POLY1305_SHA256)

        return options
    }

    /// `windows`: the saved host is a Windows PC, so the hints name the PC
    /// and its host, not the Mac.
    static func explain(_ error: NWError, windows: Bool) -> String {
        switch error {
        case .tls:
            return windows ? "Handshake failed — pair again with a current link from the PC."
                           : "Handshake failed — check the pairing code."
        case .posix(let code) where code == .ECONNREFUSED:
            return windows ? "Connection refused — is WinRemoteHost running on the PC?"
                           : "Connection refused — is MacRemote Host running?"
        case .posix(let code) where code == .ETIMEDOUT:
            return windows ? "Timed out — is the PC on and on the same network or tailnet?"
                           : "Timed out — is the Mac on this Wi-Fi network?"
        default:
            return error.localizedDescription
        }
    }
}
