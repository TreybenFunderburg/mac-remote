import Foundation
import Network
import SwiftUI
import UIKit

/// A saved host as the switcher shows it.
struct SwitcherHost: Identifiable, Equatable {
    let id: UUID
    var name: String
    var platform: HostPlatform
    /// "PC", "Mac", or "PC 2" when two of a kind are saved.
    var label: String
    /// Protocol v2 (can peek over a control channel).
    var v2: Bool
}

/// The other machines' state, from a control channel (no video).
struct PeekSummary: Equatable {
    enum State: Equatable { case unknown, connecting, online, offline, rejected }
    var state: State = .unknown
    var name: String?
    var waiting = 0
    var busy = 0
    var sessions = 0
    var cpuPct: Double?
    var ramUsedGB: Double?
    var ramTotalGB: Double?
    var locked: Bool?
    var alerts: [String] = []

    mutating func apply(status s: StatusSnapshotWire) {
        if let n = s.pc?.name { name = n }
        cpuPct = s.pc?.cpuPercent
        ramUsedGB = s.pc?.ramUsedBytes.map { $0 / 1_073_741_824 }
        ramTotalGB = s.pc?.ramTotalBytes.map { $0 / 1_073_741_824 }
        locked = s.pc?.locked
        alerts = s.alerts
    }

    mutating func apply(sessions l: SessionListWire) {
        waiting = l.claude.filter { $0.status == "waiting" }.count
        busy = l.claude.filter { $0.status == "busy" }.count + l.codex.filter { $0.status == "busy" }.count
        sessions = l.claude.count + l.codex.count
    }

    /// One line for the Wall card: "2 need you · 3 busy · CPU 12%".
    var line: String {
        switch state {
        case .unknown: return "Not checked yet"
        case .connecting: return "Checking…"
        case .offline: return "Offline"
        case .rejected: return "Pairing no longer valid: scan its QR again"
        case .online:
            var parts: [String] = []
            if waiting > 0 { parts.append("\(waiting) need\(waiting == 1 ? "s" : "") you") }
            if busy > 0 { parts.append("\(busy) busy") }
            if waiting == 0 && busy == 0 { parts.append(sessions == 0 ? "No sessions" : "\(sessions) idle") }
            if let cpu = cpuPct { parts.append("CPU \(Int(cpu.rounded()))%") }
            if locked == true { parts.append("Locked") }
            return parts.joined(separator: " · ")
        }
    }
}

/// Watches one machine that isn't on screen.
@MainActor
protocol HostPeer: AnyObject {
    var onUpdate: ((PeekSummary) -> Void)? { get set }
    func start()
    func stop()
}

/// Saved hosts, which one is on screen, and switching between them (plan:
/// PC and Mac now, more later). The active host uses RemoteClient as
/// before; every other v2 host gets a control channel so the Wall can show
/// it too. Pairing (link, TLS pin, key) stays per host in the Keychain.
@MainActor
final class HostSwitcher: ObservableObject {
    @Published private(set) var hosts: [SwitcherHost] = []
    @Published private(set) var activeId: UUID?
    /// Set while connecting to another host; the Pit Wall stays up.
    @Published private(set) var switchingTo: UUID?
    @Published private(set) var peeks: [UUID: PeekSummary] = [:]
    @Published var notice: String?
    /// Goes up with every fresh connection (not a reconnect): the Pit Wall is
    /// rebuilt for it, so one machine's sessions never show under another.
    @Published private(set) var serial = 0
    /// The last connected host's capabilities, used while switching (when
    /// the client has no helloOK yet).
    @Published private(set) var activeCaps: HostCapabilities?

    /// Connects the app's one RemoteClient to a favorite. Tests replace it.
    var connect: (Favorite) -> Bool
    /// Makes the control-channel watcher for a non-active host. Tests replace it.
    var makePeer: (Favorite) -> HostPeer?
    var loadFavorites: () -> [Favorite] = FavoritesStore.load

    private var favorites: [Favorite] = []
    private var peers: [UUID: HostPeer] = [:]
    private var revertTo: UUID?
    private var peeking = false
    private var lastStatus: RemoteClient.Status = .idle

    init(connect: @escaping (Favorite) -> Bool, makePeer: @escaping (Favorite) -> HostPeer?) {
        self.connect = connect
        self.makePeer = makePeer
    }

    convenience init(client: RemoteClient) {
        self.init(connect: { [weak client] fav in client?.connect(favorite: fav) ?? false },
                  makePeer: { fav in ControlPeer(favorite: fav) })
    }

    // MARK: Hosts

    func reload() {
        favorites = loadFavorites()
        hosts = Self.order(favorites)
        if peeking { syncPeers() }
    }

    /// PCs first, then Macs, each in the order they were saved; two of a kind
    /// are numbered ("PC", "PC 2").
    static func order(_ favorites: [Favorite]) -> [SwitcherHost] {
        let sorted = favorites.enumerated().sorted { a, b in
            let pa = a.element.platform == .windows ? 0 : 1, pb = b.element.platform == .windows ? 0 : 1
            return pa != pb ? pa < pb : a.offset < b.offset
        }.map(\.element)
        var seen: [HostPlatform: Int] = [:]
        return sorted.map { f in
            let n = (seen[f.platform] ?? 0) + 1
            seen[f.platform] = n
            return SwitcherHost(id: f.id, name: f.name, platform: f.platform,
                                label: n == 1 ? f.platform.noun : "\(f.platform.noun) \(n)", v2: f.kind == .windowsV2)
        }
    }

    func host(_ id: UUID?) -> SwitcherHost? { hosts.first { $0.id == id } }
    var active: SwitcherHost? { host(activeId) }

    // MARK: Switching

    func select(_ id: UUID) {
        guard id != activeId, switchingTo == nil, let fav = favorites.first(where: { $0.id == id }) else { return }
        revertTo = activeId
        switchingTo = id
        stopPeer(id)
        if !connect(fav) {
            switchingTo = nil
            notice = "\(host(id)?.label ?? "That machine") has no saved pairing. Scan its QR again."
            if peeking { syncPeers() }
        }
    }

    /// Feed every client status change, the favorite it belongs to and the
    /// host's helloOK.
    func connectionChanged(_ status: RemoteClient.Status, favoriteID: UUID?, info: HostInfo? = nil) {
        defer { lastStatus = status }
        switch status {
        case .connected:
            if case .reconnecting = lastStatus {} else { serial += 1 }
            if let favoriteID { activeId = favoriteID }
            if let info { activeCaps = HostCapabilities(info) }
            switchingTo = nil
            revertTo = nil
            reload()
        case .failed(let why):
            guard let target = switchingTo else { return }
            switchingTo = nil
            let label = host(target)?.label ?? "That machine"
            if let back = revertTo, back != target, let fav = favorites.first(where: { $0.id == back }) {
                notice = "Couldn't reach the \(label): \(why) Back on the \(host(back)?.label ?? "last machine")."
                revertTo = nil
                switchingTo = back
                if !connect(fav) { switchingTo = nil }
            } else {
                notice = "Couldn't reach the \(label): \(why)"
            }
        case .idle:
            // A user disconnect: nothing is on screen any more.
            if switchingTo == nil {
                activeId = nil
                activeCaps = nil
                stopPeeking()
            }
        default:
            break
        }
    }

    // MARK: Peeking at the others

    func startPeeking() {
        peeking = true
        syncPeers()
    }

    func stopPeeking() {
        peeking = false
        for id in Array(peers.keys) { stopPeer(id) }
    }

    private func syncPeers() {
        let want = Set(hosts.filter { $0.v2 && $0.id != activeId && $0.id != switchingTo }.map(\.id))
        for id in peers.keys where !want.contains(id) { stopPeer(id) }
        for id in want where peers[id] == nil {
            guard let fav = favorites.first(where: { $0.id == id }), let peer = makePeer(fav) else { continue }
            peer.onUpdate = { [weak self] s in self?.peeks[id] = s }
            peers[id] = peer
            peeks[id] = PeekSummary(state: .connecting)
            peer.start()
        }
    }

    private func stopPeer(_ id: UUID) {
        peers.removeValue(forKey: id)?.stop()
    }

    /// Total waits on machines that aren't on screen (for a badge).
    var waitingElsewhere: Int { peeks.filter { $0.key != activeId }.values.reduce(0) { $0 + $1.waiting } }

    #if DEBUG
    /// `-pitMockHosts YES`: a made-up PC and Mac for screenshots, the one of
    /// `active`'s kind on screen and the other peeked.
    func applyMock(active: HostPlatform) {
        let pc = UUID(), mac = UUID()
        hosts = [SwitcherHost(id: pc, name: "pc", platform: .windows, label: "PC", v2: true),
                 SwitcherHost(id: mac, name: "mac", platform: .mac, label: "Mac", v2: true)]
        activeId = active == .windows ? pc : mac
        let other = active == .windows ? mac : pc
        var peek = PeekSummary(state: .online)
        peek.waiting = 1
        peek.busy = 2
        peek.sessions = 4
        peek.cpuPct = 14
        peeks = [other: peek]
    }
    #endif

    // MARK: Pairing another machine

    /// Saves a scanned pairing link as a new host (or updates the same one)
    /// and switches to it.
    @discardableResult
    func addPaired(_ text: String) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = PairingLink(trimmed) else { return nil }
        let id = FavoritesStore.upsert(name: link.host, host: link.host, port: link.port, kind: .windowsV2,
                                       secret: trimmed, os: link.os)
        reload()
        if id == activeId {
            notice = "Paired again"
        } else {
            select(id)
        }
        return id
    }
}

extension RemoteClient {
    /// Connects to a saved host with its own pairing (link and pin, or the
    /// old Mac code). False if its secret is missing or unreadable.
    @discardableResult
    func connect(favorite fav: Favorite) -> Bool {
        guard let secret = FavoritesStore.secret(for: fav.id) else { return false }
        switch fav.kind {
        case .windowsV2:
            guard let link = PairingLink(secret) else { return false }
            connect(toHost: fav.host, link: link, fallbackIP: fav.lastIP)
        case .macV1:
            connect(toHost: fav.host, port: fav.port, token: secret)
        }
        favoriteID = fav.id
        return true
    }

    var capabilities: HostCapabilities { HostCapabilities(hostInfo) }
    /// "PC" or "Mac", for UI text.
    var hostNoun: String { capabilities.noun }
}

// MARK: - Control channel to a machine that isn't on screen

/// A second, video-free connection (clientCaps.control) to a v2 host:
/// authenticated with that host's own pairing key and TLS pin, it asks for
/// status and sessions and nothing else. Retries with backoff while the
/// Wall is on screen; the host displaces nobody for it.
@MainActor
final class ControlPeer: HostPeer {
    var onUpdate: ((PeekSummary) -> Void)?
    private let favorite: Favorite
    private let link: PairingLink?
    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "cwbr.peer")
    private var rx = Data()
    private var generation = 0
    private var stopped = true
    private var attempt = 0
    private var lastRx = Date()
    private var watchdog: Timer?
    private var summary = PeekSummary()

    init(favorite: Favorite) {
        self.favorite = favorite
        self.link = FavoritesStore.secret(for: favorite.id).flatMap(PairingLink.init)
    }

    func start() {
        stopped = false
        open()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.stopped, self.summary.state == .online else { return }
                // Hosts ping every second: 8 s of silence means the link is gone.
                if Date().timeIntervalSince(self.lastRx) > 8 { self.lost() }
            }
        }
    }

    func stop() {
        stopped = true
        generation += 1
        watchdog?.invalidate()
        watchdog = nil
        conn?.cancel()
        conn = nil
    }

    private func update(_ state: PeekSummary.State) {
        summary.state = state
        onUpdate?(summary)
    }

    private func open() {
        guard !stopped, let link else {
            update(.rejected)
            return
        }
        generation += 1
        let gen = generation
        conn?.cancel()
        rx.removeAll()
        if summary.state != .online { update(.connecting) }
        let params = NWParameters(tls: link.tlsOptions(queue: queue))
        params.includePeerToPeer = false
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = 8
        }
        let host = attempt % 2 == 1 ? (favorite.lastIP ?? favorite.host) : favorite.host
        guard let port = NWEndpoint.Port(rawValue: link.port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch st {
                case .failed, .waiting: self.lost()
                default: break
                }
            }
        }
        c.start(queue: queue)
        receive(c, gen)
    }

    private func receive(_ c: NWConnection, _ gen: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                if let data, !data.isEmpty {
                    self.lastRx = Date()
                    self.rx.append(data)
                    for (raw, payload) in Framing.drainRaw(&self.rx) { self.handle(raw, payload) }
                }
                if done || error != nil { self.lost(); return }
                self.receive(c, gen)
            }
        }
    }

    private func send(_ raw: UInt8, _ payload: Data) {
        conn?.send(content: Framing.encode(rawType: raw, payload), completion: .idempotent)
    }

    private func handle(_ raw: UInt8, _ p: Data) {
        guard let type = MessageType(rawValue: raw) else { return }
        switch type {
        case .authChallenge:
            guard let hello = link?.helloPayload(challenge: p, caps: ClientCaps.control) else { return }
            send(MessageType.hello.rawValue, hello)
        case .helloOK:
            attempt = 0
            if let info = try? JSONDecoder().decode(HostInfo.self, from: p) {
                summary.name = info.hostName
                FavoritesStore.setOS(info.os, for: favorite.id)
            }
            update(.online)
            let sub = PowerWire.subscribe(true)
            send(MessageType.statusSubscribe.rawValue, sub.subdata(in: (sub.startIndex + 5)..<sub.endIndex))
        case .helloFail:
            stopped = true
            conn?.cancel()
            update(.rejected)
        case .ping:
            send(MessageType.pong.rawValue, p.prefix(8))
        case .statusSnapshot:
            if let s = PowerWire.decode(StatusSnapshotWire.self, p) { summary.apply(status: s); onUpdate?(summary) }
        case .sessionList:
            if let l = PowerWire.decode(SessionListWire.self, p) { summary.apply(sessions: l); onUpdate?(summary) }
        default:
            break
        }
    }

    /// Backoff 5, 10, 20, 40, then 60 s.
    private func lost() {
        guard !stopped else { return }
        generation += 1
        conn?.cancel()
        conn = nil
        update(.offline)
        attempt += 1
        let delay = min(60, 5 * pow(2, Double(min(attempt - 1, 4))))
        let gen = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !self.stopped, gen == self.generation else { return }
            self.open()
        }
    }
}
