import Foundation
import Network
import AppKit
import CoreGraphics

/// One phone connection: a video session, or a control channel (no video,
/// displaces nobody; the phone's second machine on the Wall uses one).
final class HostSession: PowerPeer {
    let id: Int
    let conn: NWConnection
    let who: String
    var authed = false
    var isControl = false
    var nonce = Data()
    var rx = Data()
    var lastRx = Date()
    var rttMicros: UInt32 = 0
    weak var server: HostServer?

    init(id: Int, conn: NWConnection, who: String) {
        self.id = id
        self.conn = conn
        self.who = who
    }

    func sendRaw(_ type: MessageType, _ payload: Data) {
        guard conn.state == .ready else { return }
        conn.send(content: Framing.encode(type, payload), completion: .idempotent)
    }

    func typeText(_ text: String, enter: Bool) { server?.typeText(text, enter: enter) }
}

/// The Mac host, protocol v2. One serial queue owns all state.
public final class HostServer {
    public enum State: Equatable { case starting, listening(UInt16), failed(String) }

    let config: HostConfig
    let pairing: PairingStore
    let queue = DispatchQueue(label: "cwbr.server", qos: .userInitiated)
    let power: PowerTools

    private var listener: NWListener?
    private var sessions: [Int: HostSession] = [:]
    private var nextId = 1
    private var video: HostSession?
    private var controls: [HostSession] = []
    static let maxControls = 2
    static let maxPending = 4

    private let capturer = ScreenCapturer()
    private let injector = InputInjector()
    private let focus = FocusMonitor()
    private var lastParameterSets: Data?
    private var capturing = false
    private var requested = (bitrate: 6_000_000, fps: 30, width: 1920)
    private var lastInput = Date()
    private var idle = false
    private var lockedSent: UInt8 = 0
    private var lastCursor: CGPoint?
    private var tick: DispatchSourceTimer?
    private var cursorTimer: DispatchSourceTimer?
    private var failures: [Date] = []
    private var blockedUntil = Date.distantPast

    public var onState: ((State) -> Void)?
    public var onClients: ((_ video: String?, _ controls: Int) -> Void)?

    public init(config: HostConfig, pairing: PairingStore, paths: HostPaths, dryActions: Bool = false) {
        self.config = config
        self.pairing = pairing
        self.power = PowerTools(config: config, pairingKey: pairing.key, paths: paths, queue: queue, dry: dryActions)
        requested = (min(6_000_000, config.maxBitrate), config.maxFps, 1920)
    }

    // MARK: Lifecycle

    public func start() {
        queue.async { self.startListener() }
    }

    private func startListener() {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        guard let identity = sec_identity_create(pairing.identity) else {
            onState?(.failed("TLS identity unusable"))
            return
        }
        sec_protocol_options_set_local_identity(sec, identity)
        let params = NWParameters(tls: tls)
        params.includePeerToPeer = false
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.internetProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true   // 8-byte mouse moves must not wait for Nagle
        }
        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: config.port)!)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in
                guard let self else { return }
                switch st {
                case .ready: self.onState?(.listening(self.config.port))
                case .failed(let e):
                    self.onState?(.failed(e.localizedDescription))
                    // Port busy right after a restart: try again shortly.
                    self.queue.asyncAfter(deadline: .now() + 5) { self.listener?.cancel(); self.listener = nil; self.startListener() }
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onState?(.failed(error.localizedDescription))
        }
        capturer.encoder.onParameterSets = { [weak self] sps, pps in
            var payload = Data.from(u16: UInt16(sps.count))
            payload.append(sps)
            payload.append(Data.from(u16: UInt16(pps.count)))
            payload.append(pps)
            self?.queue.async {
                self?.lastParameterSets = payload
                self?.video?.sendRaw(.videoConfig, payload)
            }
        }
        capturer.encoder.onEncodedFrame = { [weak self] nal, key in
            // NWConnection.send is thread-safe; skip the hop for frames.
            self?.video?.sendRaw(.videoFrame, Data([key ? 1 : 0]) + nal)
        }
        capturer.onError = { msg in HostLog.info("capture: \(msg)") }
        focus.onChange = { [weak self] text in self?.queue.async { self?.video?.sendRaw(.focusState, Data([text ? 1 : 0])) } }
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection) {
        if Date() < blockedUntil || sessions.values.filter({ !$0.authed }).count >= HostServer.maxPending {
            conn.cancel()
            return
        }
        let s = HostSession(id: nextId, conn: conn, who: HostServer.describe(conn.endpoint))
        s.server = self
        nextId += 1
        sessions[s.id] = s
        conn.stateUpdateHandler = { [weak self, weak s] st in
            guard let self, let s else { return }
            switch st {
            case .ready:
                var nonce = [UInt8](repeating: 0, count: 32)
                _ = SecRandomCopyBytes(kSecRandomDefault, 32, &nonce)
                s.nonce = Data(nonce)
                s.sendRaw(.authChallenge, PairingStore.challenge(nonce: s.nonce))
                // No valid hello in 10 s: drop it.
                self.queue.asyncAfter(deadline: .now() + 10) { [weak s] in
                    if let s, !s.authed { s.conn.cancel() }
                }
            case .failed, .cancelled:
                self.closed(s)
            default: break
            }
        }
        conn.start(queue: queue)
        receive(s)
        ensureTick()
    }

    private func receive(_ s: HostSession) {
        s.conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self, weak s] data, _, done, error in
            guard let self, let s else { return }
            if let data, !data.isEmpty {
                s.lastRx = Date()
                s.rx.append(data)
                // Nothing the phone sends is near 1 MB (the text box is 64 K characters).
                if s.rx.count > 2 * 1024 * 1024 { s.conn.cancel(); return }
                for (raw, payload) in HostServer.drain(&s.rx) {
                    if raw == 0xFF { s.conn.cancel(); return }
                    self.handle(s, raw, payload)
                }
            }
            if done || error != nil { s.conn.cancel(); return }
            self.receive(s)
        }
    }

    /// Frames with their raw type; a frame over 1 MB is fatal (type 0xFF).
    static func drain(_ buffer: inout Data) -> [(UInt8, Data)] {
        var out: [(UInt8, Data)] = []
        while buffer.count >= 5 {
            let b = buffer.startIndex
            let len = Int(buffer[b]) << 24 | Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
            if len > 1024 * 1024 { buffer.removeAll(); return out + [(0xFF, Data())] }
            guard buffer.count >= 5 + len else { break }
            out.append((buffer[b + 4], buffer.subdata(in: (b + 5)..<(b + 5 + len))))
            buffer.removeSubrange(b..<(b + 5 + len))
        }
        return out
    }

    private func closed(_ s: HostSession) {
        guard sessions.removeValue(forKey: s.id) != nil else { return }
        power.detach(s)
        controls.removeAll { $0 === s }
        if video === s {
            video = nil
            stopVideo()
            HostLog.info("video session ended (\(s.who))")
        } else if s.authed {
            HostLog.info("control channel ended (\(s.who))")
        }
        reportClients()
        if sessions.isEmpty { tick?.cancel(); tick = nil }
    }

    private func authFailed(_ s: HostSession) {
        let now = Date()
        failures = failures.filter { now.timeIntervalSince($0) < 60 } + [now]
        if failures.count >= 5 {
            blockedUntil = now.addingTimeInterval(Double(min(300, 10 << min(failures.count - 5, 5))))
            HostLog.info("five failed pairings in a minute: refusing connections until \(blockedUntil)")
        }
        HostLog.info("\(s.who): pairing key rejected")
        s.sendRaw(.helloFail, Data("auth-failed".utf8))
        queue.asyncAfter(deadline: .now() + 0.3) { s.conn.cancel() }
    }

    private func handle(_ s: HostSession, _ raw: UInt8, _ p: Data) {
        guard s.authed else {
            guard raw == MessageType.hello.rawValue,
                  let caps = PairingStore.verifyHello(p, key: pairing.key, nonce: s.nonce, pin: pairing.pin) else {
                return authFailed(s)
            }
            s.authed = true
            if pairing.removeWrittenQR() { HostLog.info("a phone paired: removed the pairing QR from the Desktop") }
            if caps & ClientCaps.control != 0 { startControl(s) } else { startVideo(s) }
            return
        }
        guard let type = MessageType(rawValue: raw) else { return }
        switch type {
        case .pong:
            let sent = p.count >= 8 ? (UInt64(p.u32(0)) << 32 | UInt64(p.u32(4))) : 0
            let now = HostServer.micros()
            if sent > 0, now > sent { s.rttMicros = UInt32(min(now - sent, UInt64(UInt32.max))) }
        case .actionRequest, .statusSubscribe, .actionInput:
            power.handle(s, type, p)
        case .clipboardRequest:
            let text = power.system.clipboardText()
            s.sendRaw(.clipboardText, Data(text.utf8))
        case .clipboardText:
            power.system.setClipboard(String(decoding: p, as: UTF8.self))
        default:
            // Pointer and keys: the video session only (a control channel
            // has no picture), except typed text and keys, which both may send.
            if s.isControl, ![.text, .key].contains(type) { return }
            input(type, p)
        }
    }

    private func startControl(_ s: HostSession) {
        s.isControl = true
        controls.append(s)
        if controls.count > HostServer.maxControls { controls.removeFirst().conn.cancel() }
        sendHello(s)
        power.attach(s)
        HostLog.info("control channel connected (\(s.who)); \(controls.count) open")
        reportClients()
    }

    private func startVideo(_ s: HostSession) {
        if let old = video, old !== s {
            HostLog.info("a new video session replaces \(old.who)")
            old.conn.cancel()
        }
        video = s
        lastInput = Date()
        idle = false
        sendHello(s)
        power.attach(s)
        HostLog.info("video session connected (\(s.who))")
        reportClients()
        if capturing {
            if let sets = lastParameterSets { s.sendRaw(.videoConfig, sets) }
            capturer.refresh()
            return
        }
        capturing = true
        var st = capturer.settings
        st.bitrate = requested.bitrate
        st.fps = requested.fps
        st.maxWidth = requested.width
        capturer.settings = st
        Task {
            do {
                try await capturer.start()
                queue.async {
                    self.focus.start()
                    self.startCursorTimer()
                    // A still screen sends no frames: give the phone one now.
                    self.queue.asyncAfter(deadline: .now() + 0.4) { self.capturer.refresh() }
                }
            } catch {
                HostLog.info("capture failed to start: \(error.localizedDescription)")
                queue.async { self.capturing = false; self.video?.sendRaw(.hostStatus, Data([4])) }
            }
        }
    }

    private func stopVideo() {
        guard capturing else { return }
        capturing = false
        lastParameterSets = nil
        focus.stop()
        cursorTimer?.cancel()
        cursorTimer = nil
        lastCursor = nil
        Task { await capturer.stop() }
    }

    private func sendHello(_ s: HostSession) {
        let b = CGDisplayBounds(CGMainDisplayID())
        let info = HostInfo(displayWidth: Int(b.width), displayHeight: Int(b.height),
                            hostName: Host.current().localizedName ?? "Mac", os: "macos", protocolVersion: 2,
                            features: power.features, channel: s.isControl ? "control" : nil)
        if let json = try? JSONEncoder().encode(info) { s.sendRaw(.helloOK, json) }
        lockedSent = 0
    }

    private func reportClients() {
        onClients?(video?.who, controls.count)
    }

    // MARK: Heartbeat, idle, lock state

    private func ensureTick() {
        guard tick == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.heartbeat() }
        t.resume()
        tick = t
    }

    private func heartbeat() {
        let now = Date()
        let locked: UInt8 = MacSystem.screenLocked ? 1 : 2
        for s in sessions.values where s.authed {
            if now.timeIntervalSince(s.lastRx) > 15 {
                HostLog.info("\(s.who): silent for 15 s, closing")
                s.conn.cancel()
                continue
            }
            var p = Data()
            let us = HostServer.micros()
            p.append(Data.from(u32: UInt32(us >> 32)))
            p.append(Data.from(u32: UInt32(us & 0xFFFF_FFFF)))
            p.append(Data.from(u32: s.rttMicros))
            p.append(Data.from(u32: UInt32(s === video ? capturer.settings.bitrate : 0)))
            s.sendRaw(.ping, p)
        }
        if locked != lockedSent {
            lockedSent = locked
            for s in sessions.values where s.authed { s.sendRaw(.hostStatus, Data([locked])) }
        }
        // Nobody has touched the phone for a while: fewer frames.
        if capturing, !idle, now.timeIntervalSince(lastInput) > config.idleAfterSeconds {
            idle = true
            let fps = min(config.idleFps, requested.fps)
            Task { await capturer.setFrameRate(fps) }
            HostLog.info("idle: \(fps) fps")
        }
    }

    private func wake() {
        lastInput = Date()
        guard idle else { return }
        idle = false
        let fps = requested.fps
        Task { await capturer.setFrameRate(fps) }
    }

    /// The Mac's pointer for the phone (normalized to the main display), at
    /// most 15 times a second and only when it moved.
    private func startCursorTimer() {
        cursorTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 1.0 / 15, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self, let v = self.video, let loc = CGEvent(source: nil)?.location else { return }
            if let last = self.lastCursor, abs(last.x - loc.x) < 0.5, abs(last.y - loc.y) < 0.5 { return }
            self.lastCursor = loc
            let b = CGDisplayBounds(CGMainDisplayID())
            guard b.width > 0, b.height > 0 else { return }
            let nx = Float((loc.x - b.minX) / b.width), ny = Float((loc.y - b.minY) / b.height)
            let visible: UInt8 = (0...1).contains(nx) && (0...1).contains(ny) ? 1 : 0
            v.sendRaw(.cursorPos, Data.from(f32: min(max(nx, 0), 1)) + Data.from(f32: min(max(ny, 0), 1)) + Data([visible]))
        }
        t.resume()
        cursorTimer = t
    }

    static func micros() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000_000) }

    // MARK: Input

    /// Bit 16 (the phone's Win key) is Command on the Mac.
    static func macModifiers(_ m: UInt16) -> UInt16 { (m & 0x0F) | (m & 16 != 0 ? 1 : 0) }
    /// 0xF0 (the phone's Win key) is the left Command key (55).
    static func macKeyCode(_ k: UInt16) -> UInt16 { k == 0xF0 ? 55 : k }

    private func input(_ type: MessageType, _ p: Data) {
        wake()
        switch type {
        case .mouseMove:
            injector.moveCursor(nx: p.f32(0), ny: p.f32(4))
        case .mouseDown, .mouseUp:
            let button = MouseButton(rawValue: p.u8(0)) ?? .left
            let positioned = p.count >= 9
            if type == .mouseDown {
                injector.mouseDown(button, nx: positioned ? p.f32(1) : nil, ny: positioned ? p.f32(5) : nil)
            } else {
                injector.mouseUp(button, nx: positioned ? p.f32(1) : nil, ny: positioned ? p.f32(5) : nil)
            }
        case .mouseMoveRel:
            injector.nudgeCursor(dx: p.f32(0), dy: p.f32(4))
        case .scroll:
            injector.scroll(dx: p.f32(0), dy: p.f32(4))
        case .scrollPhased:
            injector.scrollPhased(dx: p.f32(0), dy: p.f32(4), phase: p.u8(8), modifiers: HostServer.macModifiers(UInt16(p.u8(9))))
        case .key:
            injector.key(down: p.u8(0) == 1, keyCode: HostServer.macKeyCode(p.u16(1)), modifiers: HostServer.macModifiers(p.u16(3)))
        case .text:
            injector.type(text: String(decoding: p, as: UTF8.self))
        case .setQuality:
            apply(bitrate: Int(p.u8(0)) * 1_000_000, fps: Int(p.u8(1)), width: Int(p.u16(2)))
        case .setQuality2:
            apply(bitrate: Int(p.u32(0)), fps: Int(p.u8(4)), width: Int(p.u16(5)))
        default:
            break   // selectDisplay, secureAttention: Windows only
        }
    }

    private func apply(bitrate: Int, fps: Int, width: Int) {
        let r = (bitrate: min(max(bitrate, 500_000), config.maxBitrate),
                 fps: min(max(fps, 5), config.maxFps),
                 width: min(max(width, 640), 2880))
        guard r != requested else { return }
        requested = r
        var s = capturer.settings
        s.bitrate = r.bitrate
        s.fps = idle ? min(config.idleFps, r.fps) : r.fps
        s.maxWidth = r.width
        let settings = s
        Task { await capturer.applySettings(settings) }
    }

    func typeText(_ text: String, enter: Bool) {
        queue.async {
            self.wake()
            self.injector.type(text: text)
            if enter {
                self.injector.key(down: true, keyCode: 36, modifiers: 0)
                self.injector.key(down: false, keyCode: 36, modifiers: 0)
            }
        }
    }

    static func describe(_ endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint { return "\(host)".components(separatedBy: "%").first ?? "\(host)" }
        return "\(endpoint)"
    }
}
