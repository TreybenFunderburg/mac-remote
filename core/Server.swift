import Foundation
import Network

/// Listens on the LAN, advertises via Bonjour, and bridges a single client to
/// the screen capturer and input injector.
final class Server {

    enum State {
        case idle
        case listening
        case connected(String)
        case failed(String)
    }

    private var listener: NWListener?
    private var connection: NWConnection?
    private var rxBuffer = Data()
    /// Replayed to each new client so it can build a decoder immediately rather
    /// than waiting up to a full keyframe interval.
    private var lastParameterSets: Data?
    private let queue = DispatchQueue(label: "macremote.server")

    private let capturer = ScreenCapturer()
    private let injector = InputInjector()
    private let focusMonitor = FocusMonitor()

    let token: String
    var onState: ((State) -> Void)?
    /// Diagnostic tap for input events, so a dead click can be bisected into
    /// "never left the phone" vs "arrived but didn't inject".
    var onInput: ((String) -> Void)?

    init(token: String) {
        self.token = token
    }

    // MARK: - Lifecycle

    func start() {
        do {
            let params = NWParameters(tls: Self.tlsOptions(psk: token))
            params.includePeerToPeer = false
            params.allowLocalEndpointReuse = true

            // Mouse-move payloads are 8 bytes. Nagle's algorithm holds writes
            // that small waiting for more data to coalesce, which showed up as
            // cursor lag entirely unrelated to video bandwidth.
            if let tcp = params.defaultProtocolStack
                .internetProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
            }

            let listener = try NWListener(
                using: params,
                on: NWEndpoint.Port(rawValue: defaultPort)!)

            listener.service = NWListener.Service(
                name: Host.current().localizedName ?? "Mac",
                type: serviceType)

            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:   self?.onState?(.listening)
                case .failed(let e): self?.onState?(.failed(e.localizedDescription))
                default: break
                }
            }

            listener.start(queue: queue)
            self.listener = listener

            capturer.encoder.onParameterSets = { [weak self] sps, pps in
                var payload = Data.from(u16: UInt16(sps.count))
                payload.append(sps)
                payload.append(Data.from(u16: UInt16(pps.count)))
                payload.append(pps)
                self?.lastParameterSets = payload
                self?.send(.videoConfig, payload)
            }
            capturer.encoder.onEncodedFrame = { [weak self] nalData, isKeyframe in
                self?.send(.videoFrame, Data([isKeyframe ? 1 : 0]) + nalData)
            }
            capturer.onError = { [weak self] msg in
                self?.onState?(.failed(msg))
            }

            focusMonitor.onChange = { [weak self] isTextInput in
                self?.onInput?("focus: textInput=\(isTextInput)")
                self?.send(.focusState, Data([isTextInput ? 1 : 0]))
            }
        } catch {
            onState?(.failed(error.localizedDescription))
        }
    }

    func stop() {
        listener?.cancel()
        connection?.cancel()
        listener = nil
        connection = nil
        Task { await capturer.stop() }
        focusMonitor.stop()
        onState?(.idle)
    }

    // MARK: - Connection handling

    private func accept(_ conn: NWConnection) {
        // One client at a time; a second connection displaces the first.
        connection?.cancel()
        connection = conn
        rxBuffer.removeAll()

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let who = Self.describe(conn.endpoint)
                self.onState?(.connected(who))
                self.beginCapture()
            case .failed, .cancelled:
                if self.connection === conn {
                    self.connection = nil
                    Task { await self.capturer.stop() }
                    self.focusMonitor.stop()
                    self.onState?(.listening)
                }
            default: break
            }
        }

        conn.start(queue: queue)
        receive(on: conn)
    }

    private func beginCapture() {
        Task {
            do {
                try await capturer.start()
                let info = HostInfo(
                    displayWidth: Int(capturer.displaySize.width),
                    displayHeight: Int(capturer.displaySize.height),
                    hostName: Host.current().localizedName ?? "Mac")
                if let json = try? JSONEncoder().encode(info) {
                    send(.helloOK, json)
                }
                if let sets = lastParameterSets {
                    send(.videoConfig, sets)
                }
                // A client joining mid-stream can't decode a delta frame, so
                // force a keyframe rather than making it wait for the next one.
                capturer.encoder.requestKeyframe()
                focusMonitor.start()
            } catch {
                // Almost always missing Screen Recording permission.
                send(.helloFail, Data("screen-recording-denied".utf8))
                onState?(.failed("Screen Recording permission required"))
            }
        }
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.rxBuffer.append(data)
                for (type, payload) in Framing.drain(&self.rxBuffer) {
                    self.handle(type, payload)
                }
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receive(on: conn)
        }
    }

    private func handle(_ type: MessageType, _ p: Data) {
        switch type {
        case .mouseMove:
            injector.moveCursor(nx: p.f32(0), ny: p.f32(4))
        // A 1-byte payload means "click where the cursor already is" (trackpad
        // mode, which has no absolute coordinate). 9 bytes carries a position.
        case .mouseDown:
            let button = MouseButton(rawValue: p.u8(0)) ?? .left
            let positioned = p.count >= 9
            onInput?("mouseDown \(button) positioned=\(positioned) bytes=\(p.count)")
            injector.mouseDown(button,
                               nx: positioned ? p.f32(1) : nil,
                               ny: positioned ? p.f32(5) : nil)
        case .mouseUp:
            let button = MouseButton(rawValue: p.u8(0)) ?? .left
            let positioned = p.count >= 9
            onInput?("mouseUp \(button)")
            injector.mouseUp(button,
                             nx: positioned ? p.f32(1) : nil,
                             ny: positioned ? p.f32(5) : nil)
        case .mouseMoveRel:
            injector.nudgeCursor(dx: p.f32(0), dy: p.f32(4))
        case .scroll:
            injector.scroll(dx: p.f32(0), dy: p.f32(4))
        case .scrollPhased:
            injector.scrollPhased(dx: p.f32(0), dy: p.f32(4),
                                  phase: p.u8(8), modifiers: UInt16(p.u8(9)))
        case .key:
            injector.key(down: p.u8(0) == 1, keyCode: p.u16(1), modifiers: p.u16(3))
        case .text:
            injector.type(text: String(decoding: p, as: UTF8.self))
        case .setQuality:
            // [0] bitrate in Mbit/s, [1] fps, [2..3] max width
            var s = capturer.settings
            s.bitrate = Int(p.u8(0)) * 1_000_000
            s.fps = Int(p.u8(1))
            s.maxWidth = Int(p.u16(2))
            Task { await capturer.applySettings(s) }
        default:
            break
        }
    }

    private func send(_ type: MessageType, _ payload: Data,
                      completion: (() -> Void)? = nil) {
        guard let conn = connection, conn.state == .ready else {
            completion?()
            return
        }
        conn.send(content: Framing.encode(type, payload),
                  completion: .contentProcessed { _ in completion?() })
    }

    // MARK: - Helpers

    /// TLS with the pairing token as a pre-shared key. This both authenticates
    /// the client and encrypts the stream, so screen contents aren't readable
    /// by anything else on the Wi-Fi.
    private static func tlsOptions(psk: String) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let keyData = Data(psk.utf8)
        let identityData = Data("macremote".utf8)

        let key = keyData.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = identityData.withUnsafeBytes { DispatchData(bytes: $0) }

        sec_protocol_options_add_pre_shared_key(
            options.securityProtocolOptions,
            key as __DispatchData,
            identity as __DispatchData)

        sec_protocol_options_append_tls_ciphersuite(
            options.securityProtocolOptions,
            tls_ciphersuite_t.CHACHA20_POLY1305_SHA256)

        return options
    }

    private static func describe(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            return "\(host)".components(separatedBy: "%").first ?? "\(host)"
        default:
            return "\(endpoint)"
        }
    }
}
