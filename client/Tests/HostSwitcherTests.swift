import XCTest
@testable import MacRemote

/// Capability gating (which tabs and tools each machine gets) and the host
/// switcher (order, labels, switching, falling back, peeking).
@MainActor
final class HostCapabilitiesTests: XCTestCase {
    private func info(os: String?, version: Int?, features: [String]?) -> HostInfo {
        HostInfo(displayWidth: 1440, displayHeight: 900, hostName: "h", os: os, protocolVersion: version, features: features)
    }

    func testWindowsKeepsEveryTabAndTool() {
        // The PC host doesn't list "accounts" in features; it always had the tab.
        let c = HostCapabilities(info(os: "windows", version: 2, features: ["actions", "status", "sessions"]))
        XCTAssertEqual(c.tabs, PitTab.allCases)
        XCTAssertTrue(c.secureAttention && c.taskbar && c.upright)
        XCTAssertTrue(c.usesPitWall)
        XCTAssertEqual(c.label(.win), "win")
        XCTAssertEqual(c.label(.alt), "alt")
        XCTAssertEqual(c.noun, "PC")
    }

    func testMacHostGetsOnlyWhatItOffers() {
        let c = HostCapabilities(info(os: "macos", version: 2, features: ["actions", "status", "sessions"]))
        XCTAssertEqual(c.platform, .mac)
        XCTAssertEqual(c.tabs, [.wall, .sessions, .screen, .actions])
        XCTAssertFalse(c.shows(.accounts))
        XCTAssertFalse(c.secureAttention || c.taskbar || c.upright)
        XCTAssertEqual(c.label(.win), "cmd")
        XCTAssertEqual(c.label(.alt), "opt")
        XCTAssertEqual(c.label(.ctrl), "ctrl")
        XCTAssertEqual(c.spoken(.win), "Command")
        XCTAssertEqual(c.noun, "Mac")
    }

    func testAMacWithNoPowerToolsShowsWallAndScreenOnly() {
        let c = HostCapabilities(info(os: "macos", version: 2, features: []))
        XCTAssertEqual(c.tabs, [.wall, .screen])
    }

    func testOriginalMacHostKeepsTheOriginalView() {
        let c = HostCapabilities(info(os: nil, version: nil, features: nil))
        XCTAssertEqual(c.platform, .mac)
        XCTAssertFalse(c.usesPitWall)
    }

    func testNoHelloYetBehavesLikeThePC() {
        XCTAssertEqual(HostCapabilities(nil).tabs, PitTab.allCases)
    }

    func testPlatformNames() {
        XCTAssertEqual(HostPlatform(os: "win"), .windows)
        XCTAssertEqual(HostPlatform(os: "MacOS"), .mac)
        XCTAssertNil(HostPlatform(os: "beos"))
        XCTAssertNil(HostPlatform(os: nil))
    }

    func testPairingLinkCarriesTheMacMarker() throws {
        let k = String(repeating: "A", count: 52), pin = String(repeating: "ab", count: 32)
        let mac = try XCTUnwrap(PairingLink("mrw2://mini.example:7788?k=\(k)&pin=\(pin)&os=mac"))
        XCTAssertEqual(mac.os, "mac")
        let pc = try XCTUnwrap(PairingLink("mrw2://pc.example:7788?k=\(k)&pin=\(pin)"))
        XCTAssertNil(pc.os)
    }

    func testControlHelloCarriesTheCapsBit() throws {
        let k = String(repeating: "A", count: 52), pin = String(repeating: "ab", count: 32)
        let link = try XCTUnwrap(PairingLink("mrw2://pc.example:7788?k=\(k)&pin=\(pin)"))
        let challenge = Data([2]) + Data(repeating: 7, count: 32)
        let video = try XCTUnwrap(link.helloPayload(challenge: challenge))
        let control = try XCTUnwrap(link.helloPayload(challenge: challenge, caps: ClientCaps.control))
        XCTAssertEqual(video.count, 37)
        XCTAssertEqual(Array(video.suffix(4)), [0, 0, 0, 0])
        XCTAssertEqual(Array(control.suffix(4)), [0, 0, 0, 1])
        XCTAssertEqual(video.prefix(33), control.prefix(33), "same proof either way")
    }

    func testOldSavedFavoritesStillDecode() throws {
        let old = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"pc","host":"pc","port":7788,"kind":"win-v2"}]"#
        let list = try JSONDecoder().decode([Favorite].self, from: Data(old.utf8))
        XCTAssertNil(list[0].os)
        XCTAssertEqual(list[0].platform, .windows)
        var mac = list[0]
        mac.os = "macos"
        XCTAssertEqual(mac.platform, .mac)
        mac.kind = .macV1
        mac.os = nil
        XCTAssertEqual(mac.platform, .mac)
    }
}

@MainActor
final class FakeHostPeer: HostPeer {
    var onUpdate: ((PeekSummary) -> Void)?
    var started = 0, stopped = 0
    func start() { started += 1 }
    func stop() { stopped += 1 }
}

@MainActor
final class HostSwitcherTests: XCTestCase {
    private var connects: [UUID] = []
    private var connectResult = true
    private var peers: [UUID: FakeHostPeer] = [:]
    private var favorites: [Favorite] = []
    private var switcher: HostSwitcher!

    private let pc = Favorite(name: "pc", host: "pc.example", port: 7788, kind: .windowsV2)
    private let mac = Favorite(name: "mac", host: "mac.example", port: 7788, kind: .windowsV2, os: "macos")
    private let oldMac = Favorite(name: "old", host: "old.example", port: 7788, kind: .macV1)

    override func setUp() {
        connects = []
        connectResult = true
        peers = [:]
        favorites = [mac, pc]
        switcher = HostSwitcher(connect: { [unowned self] f in
            self.connects.append(f.id)
            return self.connectResult
        }, makePeer: { [unowned self] f in
            let p = FakeHostPeer()
            self.peers[f.id] = p
            return p
        })
        switcher.loadFavorites = { [unowned self] in self.favorites }
        switcher.reload()
    }

    private var macInfo: HostInfo {
        HostInfo(displayWidth: 1440, displayHeight: 900, hostName: "mac", os: "macos", protocolVersion: 2,
                 features: ["actions", "status", "sessions"])
    }

    func testPCFirstThenMacWithShortLabels() {
        XCTAssertEqual(switcher.hosts.map(\.label), ["PC", "Mac"])
        favorites = [mac, pc, Favorite(name: "pc2", host: "pc2.example", port: 7788, kind: .windowsV2), oldMac]
        switcher.reload()
        XCTAssertEqual(switcher.hosts.map(\.label), ["PC", "PC 2", "Mac", "Mac 2"])
        XCTAssertEqual(switcher.hosts.map(\.v2), [true, true, true, false])
    }

    func testSwitchingConnectsTheOtherHostAndRebuildsThePitWall() {
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        let first = switcher.serial
        XCTAssertEqual(switcher.activeId, pc.id)

        switcher.select(mac.id)
        XCTAssertEqual(connects, [mac.id])
        XCTAssertEqual(switcher.switchingTo, mac.id)
        switcher.select(pc.id)   // ignored while one switch is running
        XCTAssertEqual(connects, [mac.id])

        switcher.connectionChanged(.connecting, favoriteID: mac.id)
        switcher.connectionChanged(.connected, favoriteID: mac.id, info: macInfo)
        XCTAssertEqual(switcher.activeId, mac.id)
        XCTAssertNil(switcher.switchingTo)
        XCTAssertEqual(switcher.serial, first + 1)
        XCTAssertEqual(switcher.activeCaps?.platform, .mac)
        XCTAssertEqual(switcher.active?.label, "Mac")
    }

    func testAReconnectKeepsThePitWall() {
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        let s = switcher.serial
        switcher.connectionChanged(.reconnecting(1), favoriteID: pc.id)
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        XCTAssertEqual(switcher.serial, s)
    }

    func testAFailedSwitchGoesBackToThePreviousHost() {
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        switcher.select(mac.id)
        switcher.connectionChanged(.failed("Timed out."), favoriteID: mac.id)
        XCTAssertEqual(connects, [mac.id, pc.id])
        XCTAssertEqual(switcher.switchingTo, pc.id)
        XCTAssertTrue(switcher.notice?.contains("Couldn't reach the Mac") == true)
        XCTAssertTrue(switcher.notice?.contains("Back on the PC") == true)
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        XCTAssertEqual(switcher.activeId, pc.id)
        XCTAssertNil(switcher.switchingTo)
    }

    func testIfTheWayBackFailsTooItStops() {
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        switcher.select(mac.id)
        switcher.connectionChanged(.failed("x"), favoriteID: mac.id)
        switcher.connectionChanged(.failed("y"), favoriteID: pc.id)
        XCTAssertEqual(connects, [mac.id, pc.id])
        XCTAssertNil(switcher.switchingTo)
    }

    func testAMissingPairingSaysSo() {
        connectResult = false
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        switcher.select(mac.id)
        XCTAssertNil(switcher.switchingTo)
        XCTAssertTrue(switcher.notice?.contains("Scan its QR again") == true)
    }

    func testOnlyTheOtherV2HostsArePeeked() {
        favorites = [mac, pc, oldMac]
        switcher.reload()
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        switcher.startPeeking()
        XCTAssertEqual(Set(peers.keys), [mac.id], "not the one on screen, not the original Mac host")
        XCTAssertEqual(peers[mac.id]?.started, 1)
        XCTAssertEqual(switcher.peeks[mac.id]?.state, .connecting)

        var s = PeekSummary(state: .online)
        s.waiting = 2
        peers[mac.id]?.onUpdate?(s)
        XCTAssertEqual(switcher.waitingElsewhere, 2)

        // Switching to the Mac stops its peer and starts one for the PC.
        let macPeer = peers[mac.id]
        switcher.select(mac.id)
        XCTAssertEqual(macPeer?.stopped, 1)
        switcher.connectionChanged(.connected, favoriteID: mac.id, info: macInfo)
        XCTAssertEqual(peers[pc.id]?.started, 1)

        switcher.stopPeeking()
        XCTAssertEqual(peers[pc.id]?.stopped, 1)
    }

    func testDisconnectClearsTheActiveHostAndStopsPeeking() {
        switcher.connectionChanged(.connected, favoriteID: pc.id)
        switcher.startPeeking()
        switcher.connectionChanged(.idle, favoriteID: nil)
        XCTAssertNil(switcher.activeId)
        XCTAssertNil(switcher.activeCaps)
        XCTAssertEqual(peers[mac.id]?.stopped, 1)
    }

    func testPeekSummaryLine() {
        var s = PeekSummary(state: .online)
        XCTAssertEqual(s.line, "No sessions")
        s.waiting = 1; s.busy = 3; s.sessions = 5; s.cpuPct = 12.4; s.locked = true
        XCTAssertEqual(s.line, "1 needs you · 3 busy · CPU 12% · Locked")
        XCTAssertEqual(PeekSummary(state: .offline).line, "Offline")
        XCTAssertTrue(PeekSummary(state: .rejected).line.contains("QR"))
    }
}
