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
        case failed(String)
    }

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

    /// Owns the display layer the screen view renders into.
    let decoder = H264Decoder()

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var rxBuffer = Data()
    private let queue = DispatchQueue(label: "macremote.client")

    private var frameCount = 0
    private var fpsTimer: Timer?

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

    func connect(to endpoint: NWEndpoint, profile: ConnectionProfile) {
        disconnect()
        status = .connecting
        self.profile = profile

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
        }

        let conn = NWConnection(to: endpoint, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    // v2 is connected only once the key challenge passes and
                    // helloOK arrives; v1 keeps its original behaviour.
                    if case .macV1 = self.profile {
                        self.status = .connected
                        self.startFPSCounter()
                    }
                case .failed(let err):
                    // A PSK mismatch surfaces here as a handshake failure, which
                    // is overwhelmingly the likely cause in practice.
                    self.status = .failed(Self.explain(err))
                case .cancelled:
                    if self.status != .idle { self.status = .idle }
                default:
                    break
                }
            }
        }

        conn.start(queue: queue)
        receive(on: conn)
    }

    func connect(toHost host: String, port: UInt16 = defaultPort, token: String) {
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        connect(to: .hostPort(host: NWEndpoint.Host(host), port: p), token: token)
    }

    /// Windows host by host name or IP (a Tailscale MagicDNS name or 100.x address).
    func connect(toHost host: String, link: PairingLink) {
        guard let p = NWEndpoint.Port(rawValue: link.port) else { return }
        connect(to: .hostPort(host: NWEndpoint.Host(host), port: p), profile: .windowsV2(link))
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        profile = nil
        rxBuffer.removeAll()
        fpsTimer?.invalidate()
        fpsTimer = nil
        decoder.reset()
        hostInfo = nil
        framesPerSecond = 0
        status = .idle
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                Task { @MainActor in
                    self.rxBuffer.append(data)
                    for (type, payload) in Framing.drain(&self.rxBuffer) {
                        self.handle(type, payload)
                    }
                }
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receive(on: conn)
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
            if case .windowsV2 = profile, status != .connected {
                status = .connected
                startFPSCounter()
            }
        case .helloFail:
            let reason = String(decoding: payload, as: UTF8.self)
            switch reason {
            case "screen-recording-denied":
                status = .failed("The Mac needs Screen Recording permission granted to MacRemote Host.")
            case "auth-failed":
                status = .failed("The PC rejected the pairing key. Pair again with a new link.")
            default:
                status = .failed(reason)
            }
        default:
            break
        }
    }

    private func startFPSCounter() {
        fpsTimer?.invalidate()
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.framesPerSecond = self.frameCount
                self.frameCount = 0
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

    private static func explain(_ error: NWError) -> String {
        switch error {
        case .tls:
            return "Handshake failed — check the pairing code (or, for a PC, that the link is current)."
        case .posix(let code) where code == .ECONNREFUSED:
            return "Connection refused — is MacRemote Host running?"
        case .posix(let code) where code == .ETIMEDOUT:
            return "Timed out — is the Mac on this Wi-Fi network?"
        default:
            return error.localizedDescription
        }
    }
}
