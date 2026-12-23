import Foundation
import Network

/// A second connection to the PC just for files: same pinned TLS 1.3 and key
/// challenge as the main one, but hello sets ClientCaps.control, so the host
/// starts no video and displaces nobody. Big transfers here never queue
/// behind (or slow down) the picture. Opened on demand, closed after a
/// minute with nothing to do.
@MainActor
final class FileTransferChannel: FilesTransport {
    var onMessage: ((UInt8, Data) -> Void)?
    /// Called when the connection drops (FilesClient fails what is waiting).
    var onLost: (() -> Void)?

    private weak var client: RemoteClient?
    private var conn: NWConnection?
    private var ready = false
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var buffer = Data()
    private var gen = 0
    private let queue = DispatchQueue(label: "cwb.files")
    private var lastUse = Date()
    private var idleTask: Task<Void, Never>?

    init(client: RemoteClient) { self.client = client }

    func ensureReady() async throws {
        lastUse = Date()
        if ready, conn != nil { return }
        if conn == nil {
            try open()
            let g = gen
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, g == self.gen, !self.ready else { return }
                self.lost()   // never got past the handshake
            }
        }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            if ready { k.resume() } else { waiters.append(k) }
        }
    }

    func send(_ type: UInt8, _ payload: Data) {
        lastUse = Date()
        conn?.send(content: Framing.encode(rawType: type, payload), completion: .contentProcessed { _ in })
    }

    func close() {
        gen += 1
        conn?.cancel()
        conn = nil
        ready = false
        buffer.removeAll()
        idleTask?.cancel()
        idleTask = nil
    }

    private func open() throws {
        guard let client, client.status == .connected, let route = client.transferRoute else { throw FilesFailure.notConnected }
        gen += 1
        let g = gen
        let params = NWParameters(tls: route.link.tlsOptions(queue: queue))
        params.includePeerToPeer = false
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.connectionTimeout = 8 }
        let c = NWConnection(to: route.endpoint, using: params)
        conn = c
        let link = route.link
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, g == self.gen else { return }
                switch state {
                case .failed, .waiting: self.lost()
                case .cancelled: break
                default: break
                }
            }
        }
        c.start(queue: queue)
        receive(c, g, link)
        idleTask?.cancel()
        idleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, g == self.gen else { return }
                if self.ready && Date().timeIntervalSince(self.lastUse) > 60 && self.busy?() != true { self.close(); return }
            }
        }
    }

    /// True while transfers run (keeps the channel open past the idle minute).
    var busy: (() -> Bool)?

    private func lost() {
        close()
        let w = waiters
        waiters = []
        for k in w { k.resume(throwing: FilesFailure.notConnected) }
        onLost?()
    }

    private func receive(_ c: NWConnection, _ g: Int, _ link: PairingLink) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, g == self.gen else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    for (type, payload) in Framing.drainRaw(&self.buffer) { self.handle(type, payload, link) }
                }
                if complete || error != nil { self.lost(); return }
                self.receive(c, g, link)
            }
        }
    }

    private func handle(_ type: UInt8, _ payload: Data, _ link: PairingLink) {
        switch type {
        case MessageType.authChallenge.rawValue:
            if let hello = link.helloPayload(challenge: payload, caps: ClientCaps.control) { send(MessageType.hello.rawValue, hello) }
        case MessageType.helloOK.rawValue:
            ready = true
            let w = waiters
            waiters = []
            for k in w { k.resume() }
        case MessageType.helloFail.rawValue:
            lost()
        case MessageType.ping.rawValue:
            // The host closes a control channel that stays silent for 10 s.
            conn?.send(content: Framing.encode(rawType: MessageType.pong.rawValue, payload.prefix(8)), completion: .contentProcessed { _ in })
        case 0x78...0x7F:
            onMessage?(type, payload)
        default:
            break   // the catalog and status the host sends every control channel
        }
    }
}
