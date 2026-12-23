import XCTest
import UserNotifications
@testable import MacRemote

/// Away-ready (host-win/README-away.md): snapshot decoding, the push
/// registration and settings JSON, notification actions -> claude.answer,
/// the wake HMAC, the one-shot connection's steps, and local-notification
/// suppression.
@MainActor
final class AwayTests: XCTestCase {

    // MARK: Snapshot

    static let snapshot = """
    {"at":1766500000000,
     "health":{"checkedAt":1766499990000,"worst":"warn","items":[
       {"id":"wsl","label":"WSL","state":"ok","value":"up"},
       {"id":"disk.M:","label":"M:","state":"warn","value":"31 GiB free","detail":"floor 25"},
       {"id":"ram","state":"exploded"},
       {"label":"no id, dropped"}]},
     "checklist":[
       {"id":"wu","label":"Windows Update paused","state":"warn","value":"not paused",
        "fix":{"action":"wu.pause","label":"Pause 5 weeks","params":{"days":35},"risk":"medium"}},
       {"id":"bios","label":"Restore on AC loss","state":"manual","manual":"Set it in the BIOS."},
       {"id":"push","label":"Push","state":"ok","futureField":[1,2]}],
     "push":{"keyPresent":true,"keyId":"ABC123DEFG","devices":2,"lastSentAt":1766400000000,"lastError":null},
     "settings":{"quietHours":{"on":true,"start":"22:00","end":"07:00"},"urgentInQuiet":false,
                 "kinds":{"claude":true,"work":false},"tz":"America/Chicago"},
     "watchdog":{"host":"watchdog.example","port":7789,"installed":true,"lastSyncAt":1766499000000,"keyExpiry":null},
     "update":{"available":true,"installed":"1.2","staged":null,"last":{"at":1,"result":"rolledBack","detail":"no answer in 60 s"}}}
    """

    func testSnapshotDecodes() throws {
        let a = try XCTUnwrap(AwayWire.decode(AwaySnapshotWire.self, Data(Self.snapshot.utf8)))
        XCTAssertEqual(a.at, 1_766_500_000_000)
        XCTAssertEqual(a.health?.worst, "warn")
        XCTAssertEqual(a.health?.items.map(\.id), ["wsl", "disk.M:", "ram"], "an item without an id is dropped alone")
        XCTAssertEqual(a.health?.items[2].level, .unknown, "an unknown state reads as unknown")
        XCTAssertEqual(a.health?.items[2].label, "ram", "label falls back to the id")
        XCTAssertEqual(a.health?.items[1].symbol, "internaldrive")
        XCTAssertEqual(a.checklist.count, 3)
        XCTAssertEqual(a.checklist[0].fix?.action, "wu.pause")
        XCTAssertEqual(a.checklist[0].fix?.params["days"], .number(35))
        XCTAssertEqual(a.checklist[0].fix?.risk, "medium")
        XCTAssertEqual(a.checklist[1].level, .manual)
        XCTAssertEqual(a.checklist[1].manual, "Set it in the BIOS.")
        XCTAssertEqual(a.readyCount, 1)
        XCTAssertEqual(a.push, AwayPush(keyPresent: true, keyId: "ABC123DEFG", devices: 2, lastSentAt: 1_766_400_000_000))
        XCTAssertEqual(a.settings?.urgentInQuiet, false)
        XCTAssertEqual(a.settings?.isOn("work"), false)
        XCTAssertEqual(a.settings?.isOn("disk"), true, "a missing kind is on")
        XCTAssertEqual(a.watchdog?.host, "watchdog.example")
        XCTAssertEqual(a.update?.last?.result, "rolledBack")
    }

    func testPartialSnapshotStillDecodes() throws {
        let a = try XCTUnwrap(AwayWire.decode(AwaySnapshotWire.self, Data(#"{"push":{"devices":"many"}}"#.utf8)))
        XCTAssertNil(a.health)
        XCTAssertTrue(a.checklist.isEmpty)
        XCTAssertEqual(a.push?.devices, 0)
        XCTAssertEqual(a.push?.keyPresent, false)
    }

    func testLiveSourceRoutesAwayMessages() {
        let client = RemoteClient()
        let source = LiveControlSource(client: client)
        var events: [PitWallEvent] = []
        var sent: [(UInt8, Data)] = []
        source.onEvent = { events.append($0) }
        source.sink = { sent.append(($0, $1)) }
        source.ingest(type: MessageType.awaySnapshot.rawValue, payload: Data(Self.snapshot.utf8))
        guard case .away(let a)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(a.checklist.count, 3)
        source.ingest(type: MessageType.awayAlert.rawValue, payload: Data(#"{"kind":"disk","title":"Disk low","body":"M: 19 GiB free","at":1}"#.utf8))
        guard case .awayAlert(let alert)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(alert.title, "Disk low")

        source.send(.awaySubscribe(true))
        XCTAssertEqual(sent.last?.0, 0x71)
        XCTAssertEqual(try? JSONSerialization.jsonObject(with: sent.last!.1) as? NSDictionary, ["on": true])
        source.send(.awaySettings(AwaySettings()))
        XCTAssertEqual(sent.last?.0, 0x72)
        source.send(.pushRegister(PushRegisterWire(token: "ab", env: "production", topic: "t", teamId: "T", device: "iPad")))
        XCTAssertEqual(sent.last?.0, 0x70)
    }

    // MARK: Registration and settings JSON

    func testPushRegisterEncoding() throws {
        let r = PushRegistrar.registration(token: "00ff10", idiom: .pad)
        #if DEBUG
        XCTAssertEqual(r.env, "sandbox")
        #else
        XCTAssertEqual(r.env, "production")
        #endif
        XCTAssertEqual(r.topic, Bundle.main.bundleIdentifier)
        XCTAssertEqual(r.device, "iPad")
        XCTAssertEqual(PushRegistrar.registration(token: "x", idiom: .phone).device, "iPhone")
        let framed = AwayWire.register(PushRegisterWire(token: "00ff10", env: "production", topic: "com.example.remote",
                                                        teamId: "ABCDE12345", device: "iPhone"))
        XCTAssertEqual(framed[4], 0x70)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: framed.dropFirst(5)) as? [String: String])
        XCTAssertEqual(json, ["token": "00ff10", "env": "production", "topic": "com.example.remote",
                              "teamId": "ABCDE12345", "device": "iPhone"])
    }

    func testTokenIsStoredAsLowercaseHex() {
        let d = UserDefaults(suiteName: "away.tests.token")!
        d.removePersistentDomain(forName: "away.tests.token")
        let reg = PushRegistrar(defaults: d)
        XCTAssertNil(reg.token)
        reg.update(Data([0x00, 0xAB, 0xFF]), defaults: d)
        XCTAssertEqual(reg.token, "00abff")
        XCTAssertEqual(PushRegistrar(defaults: d).token, "00abff", "remembered across launches")
    }

    func testSettingsEncoding() throws {
        var s = AwaySettings(quietHours: AwayQuietHours(on: true, start: "23:15", end: "06:45"), urgentInQuiet: false, tz: "Europe/Paris")
        s.kinds["work"] = false
        let framed = AwayWire.settings(s)
        XCTAssertEqual(framed[4], 0x72)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: framed.dropFirst(5)) as? [String: Any])
        XCTAssertEqual(json["urgentInQuiet"] as? Bool, false)
        XCTAssertEqual(json["tz"] as? String, "Europe/Paris")
        let q = try XCTUnwrap(json["quietHours"] as? [String: Any])
        XCTAssertEqual(q["on"] as? Bool, true)
        XCTAssertEqual(q["start"] as? String, "23:15")
        XCTAssertEqual(q["end"] as? String, "06:45")
        let kinds = try XCTUnwrap(json["kinds"] as? [String: Bool])
        XCTAssertEqual(Set(kinds.keys), Set(AwaySettings.kindOrder))
        XCTAssertEqual(kinds["work"], false)
        XCTAssertEqual(kinds["claude"], true)
        // Round trip.
        XCTAssertEqual(try JSONDecoder().decode(AwaySettings.self, from: framed.dropFirst(5)), s)
    }

    func testClockText() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ClockText.text(ClockText.date("07:05", calendar: cal), calendar: cal), "07:05")
        XCTAssertEqual(ClockText.text(ClockText.date("25:99", calendar: cal), calendar: cal), "23:59", "clamped")
    }

    // MARK: Notification actions

    private let cwbr: [String: Any] = ["kind": "claude", "session": "4101:88123", "statusAt": NSNumber(value: 1_766_400_000_123 as Int64),
                                       "sessionName": "api"]

    func testYesAnswersThroughTheHost() {
        guard case .answer(let r)? = PushResponse.from(action: PushIDs.yes, cwbr: cwbr, requestId: "r1") else { return XCTFail() }
        XCTAssertEqual(r.id, "r1")
        XCTAssertEqual(r.action, "claude.answer")
        XCTAssertEqual(r.params["session"], .string("4101:88123"))
        XCTAssertEqual(r.params["statusAt"], .number(1_766_400_000_123), "the prompt the push was for")
        XCTAssertEqual(r.params["choice"], .string("yes"))
        XCTAssertEqual(r.params["via"], .string("push"))
        XCTAssertNil(r.proof, "no Face ID proof for a push answer")
        XCTAssertNil(r.confirm)
        // statusAt survives the wire as an integer.
        let json = try? JSONSerialization.jsonObject(with: PowerWire.request(r).dropFirst(5)) as? [String: Any]
        XCTAssertEqual((json?["params"] as? [String: Any])?["statusAt"] as? Int64, 1_766_400_000_123)
    }

    func testNoAnswersNo() {
        guard case .answer(let r)? = PushResponse.from(action: PushIDs.no, cwbr: cwbr) else { return XCTFail() }
        XCTAssertEqual(r.params["choice"], .string("no"))
        XCTAssertEqual(r.params["via"], .string("push"))
    }

    func testOpenAndTapDoNotAnswer() {
        XCTAssertEqual(PushResponse.from(action: PushIDs.open, cwbr: cwbr), .openSession(ref: "4101:88123"))
        XCTAssertEqual(PushResponse.from(action: UNNotificationDefaultActionIdentifier, cwbr: cwbr), .openSession(ref: "4101:88123"))
        XCTAssertNil(PushResponse.from(action: UNNotificationDismissActionIdentifier, cwbr: cwbr))
        var noAt = cwbr
        noAt["statusAt"] = nil
        XCTAssertEqual(PushResponse.from(action: PushIDs.yes, cwbr: noAt), .openSession(ref: "4101:88123"),
                       "without the prompt's time the answer could hit a newer prompt: open instead")
    }

    func testOtherKindsOpenTheRightPage() {
        XCTAssertEqual(PushResponse.from(action: UNNotificationDefaultActionIdentifier, cwbr: ["kind": "pcOffline"]), .openAway(.power))
        XCTAssertEqual(PushResponse.from(action: UNNotificationDefaultActionIdentifier, cwbr: ["kind": "disk"]), .openAway(.trip))
        XCTAssertEqual(PushResponse.from(action: PushIDs.yes, cwbr: ["kind": "work"]), .openApp, "Yes on a non-Claude push answers nothing")
    }

    func testCategories() {
        let cats = Dictionary(uniqueKeysWithValues: PushIDs.categories().map { ($0.identifier, $0) })
        XCTAssertEqual(cats["cwbr.claude"]?.actions.map(\.identifier), ["cwbr.yes", "cwbr.no", "cwbr.open"])
        XCTAssertEqual(cats["cwbr.claudeRisky"]?.actions.map(\.identifier), ["cwbr.no", "cwbr.open"])
        XCTAssertEqual(cats["cwbr.claudeOpen"]?.actions.map(\.identifier), ["cwbr.open"])
        XCTAssertEqual(cats["cwbr.info"]?.actions.count, 0)
        let yes = cats["cwbr.claude"]!.actions[0]
        XCTAssertTrue(yes.options.contains(.authenticationRequired), "unlocked phone needed")
        XCTAssertFalse(yes.options.contains(.foreground), "answers in the background")
        XCTAssertTrue(cats["cwbr.claude"]!.actions[2].options.contains(.foreground))
    }

    func testPushActionsUseTheTransport() async {
        var got: [ActionRequestWire] = []
        let saved = PushActions.transport
        PushActions.transport = { got.append($0); return .done }
        defer { PushActions.transport = saved }
        await PushActions.handle(action: PushIDs.yes, cwbr: cwbr, sessionName: "api")
        await PushActions.handle(action: PushIDs.open, cwbr: cwbr, sessionName: "api")
        XCTAssertEqual(got.count, 1)
        XCTAssertEqual(got.first?.params["choice"], .string("yes"))
    }

    // MARK: Wake

    /// Expected values computed independently with Python's hmac/hashlib:
    /// HKDF-SHA256(ikm = bytes 1...32, salt none, info "cwb-wake"), then
    /// HMAC-SHA256(key, "cwb-wake-v1\0wake\01766500000\000112233445566778899aabbccddeeff").
    func testWakeKeyAndMacVectors() {
        let key = WatchdogClient.wakeKey(pairingKey: Data(1...32))
        XCTAssertEqual(key.hexString, "cdfedaa65aed62075e114564600d4f0ad5b200dbb62eab1aaa6970d6f4408099")
        XCTAssertNotEqual(key, ConfirmProof.deriveKey(pairingKey: Data(1...32)), "not the Face ID confirm key")
        let mac = WatchdogClient.mac(key: key, op: "wake", ts: 1_766_500_000, nonce: "00112233445566778899aabbccddeeff")
        XCTAssertEqual(mac, "fceeccfc74d81610f717548dc609674e519d56a33f3da7afa55933830cfd52c6")
        XCTAssertNotEqual(WatchdogClient.mac(key: key, op: "status", ts: 1_766_500_000, nonce: "00112233445566778899aabbccddeeff"), mac)
    }

    func testWakeRequestAndReply() throws {
        let key = Data(repeating: 7, count: 32)
        let body = WatchdogClient.body(op: "wake", key: key, now: Date(timeIntervalSince1970: 1_766_500_000), nonce: String(repeating: "a", count: 32))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["op"] as? String, "wake")
        XCTAssertEqual(json["ts"] as? Int, 1_766_500_000)
        XCTAssertEqual(json["mac"] as? String, WatchdogClient.mac(key: key, op: "wake", ts: 1_766_500_000, nonce: String(repeating: "a", count: 32)))
        XCTAssertEqual(WatchdogClient.randomNonce().count, 32)
        let req = String(decoding: WatchdogClient.httpRequest(host: "watchdog.example", port: 7789, op: "wake", body: body), as: UTF8.self)
        XCTAssertTrue(req.hasPrefix("POST /v1/wake HTTP/1.1\r\n"))
        XCTAssertTrue(req.contains("Content-Length: \(body.count)\r\n"))
        let reply = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"sent\":true,\"pc\":\"down\",\"since\":1766499000,\"lastUp\":null}".utf8)
        let (code, obj) = try XCTUnwrap(WatchdogClient.parse(reply))
        XCTAssertEqual(code, 200)
        let s = try XCTUnwrap(WatchdogClient.status(from: obj))
        XCTAssertEqual(s.pc, "down")
        XCTAssertEqual(s.sent, true)
        XCTAssertEqual(s.since, Date(timeIntervalSince1970: 1_766_499_000))
        XCTAssertNil(s.lastUp)
        XCTAssertEqual(WatchdogClient.parse(Data("HTTP/1.1 401 Unauthorized\r\n\r\n{\"error\":\"bad auth\"}".utf8))?.0, 401)
        XCTAssertNil(WatchdogClient.parse(Data("garbage".utf8)))
    }

    func testWatchdogAddressIsRemembered() {
        let d = UserDefaults(suiteName: "away.tests.wd")!
        d.removePersistentDomain(forName: "away.tests.wd")
        let store = PitWallStore(labels: AccountLabels(defaults: d), queueStore: d)
        store.watchdogDefaults = d
        XCTAssertNil(WatchdogStore.load(d))
        store.apply(.away(AwaySnapshotWire(watchdog: AwayWatchdog(host: "watchdog.example", port: 7790))))
        XCTAssertEqual(WatchdogStore.load(d)?.host, "watchdog.example")
        XCTAssertEqual(WatchdogStore.load(d)?.port, 7790)
        store.apply(.away(AwaySnapshotWire(watchdog: AwayWatchdog(host: nil))))
        XCTAssertEqual(WatchdogStore.load(d)?.host, "watchdog.example", "a snapshot without an address keeps the last one")
    }

    // MARK: One-shot connection

    static let link = PairingLink("mrw2://pc.example:7788?k=AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYUCULBOGAZDINRYHI6D4QA&pin=" + String(repeating: "ab", count: 32))!

    private func frames(_ d: Data) -> [(UInt8, Data)] { var b = d; return Framing.drainRaw(&b) }

    func testOneShotHappyPath() throws {
        let req = ActionRequestWire(id: "r1", action: "claude.answer", params: ["choice": .string("yes")])
        var m = OneShotMachine(link: Self.link, request: req)
        var challenge = Data([2])
        challenge.append(Data(repeating: 9, count: 32))
        guard case .send(let hello) = m.handle(type: MessageType.authChallenge.rawValue, payload: challenge) else { return XCTFail() }
        let f = try XCTUnwrap(frames(hello).first)
        XCTAssertEqual(f.0, MessageType.hello.rawValue)
        XCTAssertEqual(f.1.count, 37)
        XCTAssertEqual(Array(f.1.suffix(4)), [0, 0, 0, 1], "clientCaps bit 0: control channel, no video")
        XCTAssertEqual(f.1, Self.link.helloPayload(challenge: challenge, caps: ClientCaps.control))
        // Pings are answered at any point.
        let ping = Data((0..<16).map { UInt8($0) })
        guard case .send(let pong) = m.handle(type: MessageType.ping.rawValue, payload: ping) else { return XCTFail() }
        XCTAssertEqual(frames(pong).first?.0, MessageType.pong.rawValue)
        XCTAssertEqual(frames(pong).first?.1, ping.prefix(8))
        guard case .send(let request) = m.handle(type: MessageType.helloOK.rawValue, payload: Data("{}".utf8)) else { return XCTFail() }
        let rf = try XCTUnwrap(frames(request).first)
        XCTAssertEqual(rf.0, MessageType.actionRequest.rawValue)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: rf.1) as? [String: Any])?["id"] as? String, "r1")
        XCTAssertEqual(m.handle(type: MessageType.actionCatalog.rawValue, payload: Data("{}".utf8)), .none)
        XCTAssertEqual(m.handle(type: MessageType.actionUpdate.rawValue, payload: Data(#"{"id":"other","state":"done"}"#.utf8)), .none)
        XCTAssertEqual(m.handle(type: MessageType.actionUpdate.rawValue, payload: Data(#"{"id":"r1","state":"accepted"}"#.utf8)), .none)
        XCTAssertEqual(m.handle(type: MessageType.actionUpdate.rawValue, payload: Data(#"{"id":"r1","state":"done"}"#.utf8)), .finish(.done))
    }

    func testOneShotFailures() {
        let req = ActionRequestWire(id: "r2", action: "claude.answer")
        var m = OneShotMachine(link: Self.link, request: req)
        XCTAssertEqual(m.handle(type: MessageType.authChallenge.rawValue, payload: Data([1, 2])), .finish(.failed("the PC sent a bad challenge")))
        m = OneShotMachine(link: Self.link, request: req)
        var challenge = Data([2]); challenge.append(Data(repeating: 1, count: 32))
        _ = m.handle(type: MessageType.authChallenge.rawValue, payload: challenge)
        XCTAssertEqual(m.handle(type: MessageType.helloFail.rawValue, payload: Data()), .finish(.failed("the PC refused this phone's pairing")))
        m = OneShotMachine(link: Self.link, request: req)
        XCTAssertEqual(m.handle(type: MessageType.helloOK.rawValue, payload: Data()), .none, "no request before the challenge")
        _ = m.handle(type: MessageType.authChallenge.rawValue, payload: challenge)
        _ = m.handle(type: MessageType.helloOK.rawValue, payload: Data())
        XCTAssertEqual(m.handle(type: MessageType.actionUpdate.rawValue, payload: Data(#"{"id":"r2","state":"failed","error":"the prompt changed"}"#.utf8)),
                       .finish(.failed("the prompt changed")))
        m = OneShotMachine(link: Self.link, request: req)
        _ = m.handle(type: MessageType.authChallenge.rawValue, payload: challenge)
        _ = m.handle(type: MessageType.helloOK.rawValue, payload: Data())
        XCTAssertEqual(m.handle(type: MessageType.actionUpdate.rawValue, payload: Data(#"{"id":"r2","state":"needsConfirm","nonce":"ab"}"#.utf8)),
                       .finish(.failed("this answer needs the app")))
    }

    // MARK: Local notifications vs remote push

    private final class FakeSource: PitWallSource {
        var onEvent: ((PitWallEvent) -> Void)?
        var isAvailable = true
        var isConnected = true
        var sent: [PitWallRequest] = []
        func send(_ request: PitWallRequest) { sent.append(request) }
    }

    func testLocalWaitsStopOnceThePCPushes() {
        let d = UserDefaults(suiteName: "away.tests.store")!
        d.removePersistentDomain(forName: "away.tests.store")
        let store = PitWallStore(labels: AccountLabels(defaults: d), queueStore: d)
        store.watchdogDefaults = d
        let src = FakeSource()
        store.attach(src)
        XCTAssertTrue(store.shouldPostLocalWait, "no snapshot yet")
        let reg = PushRegisterWire(token: "abcd", env: "production", topic: "t", teamId: "T", device: "iPhone")
        store.registerPush(reg)
        store.registerPush(reg)
        XCTAssertEqual(src.sent.filter { if case .pushRegister = $0 { return true }; return false }.count, 1, "once per connection")
        store.apply(.away(AwaySnapshotWire(push: AwayPush(keyPresent: false, devices: 1))))
        XCTAssertTrue(store.shouldPostLocalWait, "no APNs key on the PC: the app keeps notifying")
        store.apply(.away(AwaySnapshotWire(push: AwayPush(keyPresent: true, devices: 0))))
        XCTAssertTrue(store.shouldPostLocalWait, "the PC has no device yet")
        store.apply(.away(AwaySnapshotWire(push: AwayPush(keyPresent: true, devices: 1))))
        XCTAssertFalse(store.shouldPostLocalWait, "the PC pushes now")
        store.connectionChanged(connected: false)
        XCTAssertTrue(store.shouldPostLocalWait, "token not confirmed on this connection")
        store.connectionChanged(connected: true)
        store.registerPush(reg)
        XCTAssertEqual(src.sent.filter { if case .pushRegister = $0 { return true }; return false }.count, 2, "sent again after a reconnect")
        // Not connected: nothing is sent.
        src.isConnected = false
        store.connectionChanged(connected: false)
        store.registerPush(reg)
        XCTAssertEqual(src.sent.filter { if case .pushRegister = $0 { return true }; return false }.count, 2)
    }

    func testAwaySubscriptionIsCounted() {
        let d = UserDefaults(suiteName: "away.tests.sub")!
        let store = PitWallStore(labels: AccountLabels(defaults: d), queueStore: d)
        let src = FakeSource()
        store.attach(src)
        store.wantAway(true)   // Wall
        store.wantAway(true)   // Away sheet over it
        store.wantAway(false)  // sheet closed: the Wall still shows
        XCTAssertEqual(src.sent, [.awaySubscribe(true)])
        store.resubscribeAway()
        XCTAssertEqual(src.sent.last, .awaySubscribe(true))
        store.wantAway(false)
        XCTAssertEqual(src.sent.last, .awaySubscribe(false))
        store.wantAway(false)
        XCTAssertEqual(src.sent.count, 3, "never below zero")
    }

    func testAwayAlertBecomesAToast() {
        let d = UserDefaults(suiteName: "away.tests.toast")!
        let store = PitWallStore(labels: AccountLabels(defaults: d), queueStore: d)
        store.apply(.awayAlert(AwayAlertWire(kind: "disk", title: "Disk low", body: "M: 19 GiB free")))
        XCTAssertEqual(store.notice, "Disk low: M: 19 GiB free")
    }

    func testPresetFixSkipsTheForm() {
        let d = UserDefaults(suiteName: "away.tests.fix")!
        let store = PitWallStore(labels: AccountLabels(defaults: d), queueStore: d)
        store.apply(.actions([ActionItem(id: "wu.pause", label: "Pause updates", subtitle: nil, group: "away", risk: .medium,
                                         params: [PowerParam(name: "days", type: "int", min: 1, max: 35)])]))
        let item = store.awayAction("wu.pause", label: "Pause 5 weeks", risk: .medium, preset: ["days": .number(35)])
        XCTAssertEqual(item.label, "Pause 5 weeks")
        XCTAssertEqual(item.risk, .medium, "risk comes from the host's catalog")
        XCTAssertEqual(item.preset["days"], .number(35))
        let unknown = store.awayAction("host.restart", label: "Restart host", risk: .high)
        XCTAssertEqual(unknown.risk, .high, "an action the host hasn't listed keeps its high risk")
    }
}
