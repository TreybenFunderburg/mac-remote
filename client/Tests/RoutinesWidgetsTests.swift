import XCTest
@testable import MacRemote

/// Routines on the wire and in the store, the widget snapshot, and the
/// cwbremote:// links and intent inbox.
@MainActor
final class RoutineWireTests: XCTestCase {
    private var client: RemoteClient!
    private var source: LiveControlSource!
    private var events: [PitWallEvent] = []
    private var sent: [(UInt8, [String: Any])] = []

    override func setUp() {
        client = RemoteClient()
        source = LiveControlSource(client: client)
        events = []
        sent = []
        source.onEvent = { [unowned self] in self.events.append($0) }
        source.sink = { [unowned self] type, body in
            self.sent.append((type, (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]))
        }
    }

    private func ingest(_ type: MessageType, _ json: String) { source.ingest(type: type.rawValue, payload: Data(json.utf8)) }

    static let catalog = """
    {"version":1,"routines":[
      {"id":"away","label":"Away mode","summary":"Game mode off, checks, then lock","symbol":"figure.walk.departure","risk":"medium",
       "params":[],"steps":[{"id":"s1","type":"wsl.mode","label":"Game mode off","risk":"low"},{"id":"s2","type":"pc.lock","label":"Lock PC","risk":"low"}],
       "available":true,"reason":null,"futureField":7},
      {"id":"restart-session","label":"Restart stuck session","summary":"","symbol":"arrow.triangle.2.circlepath","risk":"high",
       "params":[{"name":"session","type":"sessionRef","label":"Session"}],"steps":[{"id":"s1","type":"session.restart","label":"Restart","risk":"high"}],
       "available":false,"reason":"Needs the accounts helper's session restart, which this PC doesn't have yet."},
      {"id":"odd","risk":"extreme","steps":"not a list"}
    ],"caps":{"restartSession":false,"wsl":true},"errors":["bad: unknown step type shell"]}
    """

    func testRoutineIdsAreControlMessages() {
        XCTAssertEqual(MessageType.routineRequest.rawValue, 0x80)
        XCTAssertEqual(MessageType.routineCatalog.rawValue, 0x84)
        XCTAssertEqual(MessageType.routineUpdate.rawValue, 0x85)
        for raw: UInt8 in 0x80...0x87 { XCTAssertTrue(PowerWire.isControl(raw), "\(raw)") }
        // 0x88-0x8F are the accounts range (also control); nothing past 0x8F is.
        XCTAssertTrue(PowerWire.isControl(0x88))
        XCTAssertFalse(PowerWire.isControl(0x90))
    }

    func testCatalogDecodesLeniently() throws {
        ingest(.routineCatalog, Self.catalog)
        guard case .routines(let list, let errors)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(list.map(\.id), ["away", "restart-session", "odd"])
        XCTAssertEqual(list[0].risk, .medium)
        XCTAssertEqual(list[0].steps.map(\.type), ["wsl.mode", "pc.lock"])
        XCTAssertFalse(list[1].available)
        XCTAssertEqual(list[1].params.first?.type, "sessionRef")
        XCTAssertEqual(list[2].risk, .high, "an unknown risk is treated as high")
        XCTAssertTrue(list[2].steps.isEmpty)
        XCTAssertEqual(errors, ["bad: unknown step type shell"])
        XCTAssertTrue(source.isAvailable)
    }

    func testRunSendsOnlyTheRoutineIdAndParams() throws {
        source.send(.runRoutine(requestId: "r-1", routineId: "away", params: [:], confirm: true))
        let (type, body) = try XCTUnwrap(sent.last)
        XCTAssertEqual(type, 0x80)
        XCTAssertEqual(Set(body.keys), ["id", "op", "routine", "confirm"])
        XCTAssertEqual(body["op"] as? String, "run")
        XCTAssertEqual(body["routine"] as? String, "away")
        XCTAssertEqual(body["confirm"] as? Bool, true)
        source.send(.runRoutine(requestId: "r-2", routineId: "morning", params: [:], confirm: false))
        XCTAssertNil(sent.last?.1["confirm"], "a low-risk run sends no confirm")
        source.send(.cancelRoutine(requestId: "r-1"))
        XCTAssertEqual(sent.last?.1["op"] as? String, "cancel")
        XCTAssertEqual(sent.last?.1["id"] as? String, "r-1", "the host cancels by the run's id")
        source.send(.refreshRoutines)
        XCTAssertEqual(sent.last?.1["op"] as? String, "catalog")
    }

    func testProgressUpdatesBecomeRuns() throws {
        source.send(.runRoutine(requestId: "r-3", routineId: "away", params: [:], confirm: true))
        ingest(.routineUpdate, #"{"id":"r-3","routine":"away","label":"Away mode","state":"running","steps":[{"id":"s1","type":"wsl.mode","label":"Game mode off","state":"ok","detail":"Night mode","lines":[]},{"id":"s2","type":"pc.lock","label":"Lock PC","state":"running"}]}"#)
        guard case .routineRun(let run)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(run.state, .running)
        XCTAssertEqual(run.doneCount, 1)
        XCTAssertEqual(run.current?.label, "Lock PC")
        XCTAssertEqual(run.progress, 0.5)
        ingest(.routineUpdate, #"{"id":"r-3","routine":"away","state":"partial","summary":"1 of 2 steps OK","steps":[{"id":"s1","type":"wsl.mode","label":"Game mode off","state":"ok"},{"id":"s2","type":"pc.lock","label":"Lock PC","state":"failed","detail":"timed out"}]}"#)
        guard case .routineRun(let done)? = events.last else { return XCTFail("\(events)") }
        XCTAssertTrue(done.isFinished)
        XCTAssertEqual(done.failCount, 1)
        XCTAssertEqual(done.label, "Away mode", "the label comes from the catalog/update")
        ingest(.routineUpdate, #"{"state":"running"}"#)
        XCTAssertEqual(events.count, 2, "an update with no id is dropped")
    }

    func testHighRiskRoutineSendsTheProofForTheHostNonce() throws {
        let pairKey = Data((1...32).map { UInt8($0) })
        let ck = ConfirmProof.deriveKey(pairingKey: pairKey)
        source.keyOverride = ck
        source.send(.runRoutine(requestId: "r-9", routineId: "restart-session", params: ["session": "4101:88123"], confirm: true))
        XCTAssertNil(sent.last?.1["proof"])
        let nonceHex = String(repeating: "1f", count: 32)
        ingest(.routineUpdate, #"{"id":"r-9","routine":"restart-session","label":"Restart stuck session","state":"needsConfirm","nonce":"\#(nonceHex)","steps":[]}"#)
        guard case .needsConfirm(let p)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(p.kind, .routine)
        XCTAssertEqual(p.title, "Restart stuck session")
        source.send(.confirm(p))
        let (type, body) = try XCTUnwrap(sent.last)
        XCTAssertEqual(type, 0x80)
        XCTAssertEqual(body["id"] as? String, "r-9")
        XCTAssertEqual(body["nonce"] as? String, nonceHex)
        XCTAssertEqual(body["params"] as? [String: String], ["session": "4101:88123"])
        let expect = ConfirmProof.proof(confirmKey: ck, nonce: Data(hex: nonceHex)!, id: "r-9", action: "routine.restart-session",
                                        params: ["session": "4101:88123"])
        XCTAssertEqual(body["proof"] as? String, expect.hexString)
        // A proof for another action never matches (the host checks routine.<id>).
        let other = ConfirmProof.proof(confirmKey: ck, nonce: Data(hex: nonceHex)!, id: "r-9", action: "pc.restart",
                                       params: ["session": "4101:88123"])
        XCTAssertNotEqual(other.hexString, expect.hexString)
    }

    func testSessionReopenFlagDecodes() {
        ingest(.sessionList, #"{"claude":[{"ref":"1:2","sessionId":"s1","name":"a","status":"idle","reopen":false},{"ref":"3:4","sessionId":"s2","name":"b","status":"idle"}],"codex":[]}"#)
        guard case .sessions(let list)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(list.first { $0.id == "s1" }?.reopen, false)
        XCTAssertNil(list.first { $0.id == "s2" }?.reopen, "an older host says nothing: no switch shown")
    }

    func testRequestEncodingMatchesTheHostProofAction() {
        let r = RoutineRequestWire(id: "a", routine: "away")
        XCTAssertEqual(r.proofAction, "routine.away")
    }
}

@MainActor
final class RoutineStoreTests: XCTestCase {
    private struct Gate: ConfirmGate {
        var ok: Bool
        func authenticate(reason: String, requestId: String) async -> Bool { ok }
    }

    private func make(_ gate: Bool = true) -> (PitWallStore, MockPitWallSource) {
        let d = UserDefaults(suiteName: "routine.tests")!
        d.removePersistentDomain(forName: "routine.tests")
        let store = PitWallStore(queueStore: d)
        let mock = MockPitWallSource()
        mock.stepDelay = 0
        store.attach(mock)
        store.gate = Gate(ok: gate)
        return (store, mock)
    }

    private func wait(_ cond: () -> Bool) async {
        for _ in 0..<200 where !cond() { await Task.yield() }
    }

    func testMockListsTheRoutines() {
        let (store, _) = make()
        XCTAssertEqual(store.routines.map(\.id), ["away", "game", "morning", "restart-session", "restart-wsl", "cleanup", "wake"])
        XCTAssertFalse(store.routine("restart-session")!.available)
    }

    func testLowRunsAtOnceMediumSendsConfirm() async throws {
        let (store, mock) = make()
        let morningOpt = await store.runRoutine(store.routine("morning")!)
        let morning = try XCTUnwrap(morningOpt)
        guard case .runRoutine(let id, let rid, _, let confirm)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        XCTAssertEqual(id, morning)
        XCTAssertEqual(rid, "morning")
        XCTAssertFalse(confirm)
        await wait { store.routineRuns[morning]?.isFinished == true }
        let run = try XCTUnwrap(store.routineRuns[morning])
        XCTAssertEqual(run.state, .done)
        XCTAssertEqual(run.doneCount, 4)
        XCTAssertTrue(run.summary?.hasPrefix("4 of 4 steps OK") == true, run.summary ?? "")

        _ = await store.runRoutine(store.routine("away")!)
        guard case .runRoutine(_, "away", _, let c2)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        XCTAssertTrue(c2, "medium risk: the slide counts as confirm")
    }

    func testAwayReportsItsWarning() async throws {
        let (store, _) = make()
        let idOpt = await store.runRoutine(store.routine("away")!)
        let id = try XCTUnwrap(idOpt)
        await wait { store.routineRuns[id]?.isFinished == true }
        let run = try XCTUnwrap(store.routineRuns[id])
        XCTAssertEqual(run.warnCount, 1)
        XCTAssertTrue(run.summary?.contains("Sessions up: 2 sessions waiting") == true, run.summary ?? "")
        XCTAssertEqual(run.steps.last?.state, .ok)
    }

    func testHighRiskNeedsFaceIDFirst() async {
        let (store, mock) = make(false)
        var r = store.routine("restart-session")!
        r.available = true
        let id = await store.runRoutine(r, params: ["session": "4101:1"])
        XCTAssertNil(id)
        XCTAssertFalse(mock.sent.contains { if case .runRoutine = $0 { return true }; return false }, "nothing sent without Face ID")
        XCTAssertNotNil(store.notice)
    }

    func testHighRiskWithFaceIDAnswersTheNonceWithoutASecondPrompt() async throws {
        let (store, mock) = make(true)
        var r = store.routine("restart-session")!
        r.available = true
        let idOpt = await store.runRoutine(r, params: ["session": "4101:1"])
        let id = try XCTUnwrap(idOpt)
        await wait { mock.sent.contains { if case .confirm(let p) = $0 { return p.requestId == id }; return false } }
        XCTAssertTrue(mock.sent.contains { if case .confirm(let p) = $0 { return p.requestId == id && p.kind == .routine }; return false })
        XCTAssertNil(store.pendingConfirm)
        await wait { store.routineRuns[id]?.isFinished == true }
        XCTAssertEqual(store.routineRuns[id]?.state, .partial, "the stubbed restart step fails")
    }

    func testALateRefusalDoesNotOverwriteAFinishedRun() async throws {
        let (store, _) = make()
        let idOpt = await store.runRoutine(store.routine("game")!)
        let id = try XCTUnwrap(idOpt)
        await wait { store.routineRuns[id]?.isFinished == true }
        store.apply(.routineRun(RoutineRun(id: id, routineId: "game", label: "Game mode", state: .failed, summary: "nothing to cancel",
                                           error: "nothing to cancel", steps: [])))
        XCTAssertEqual(store.routineRuns[id]?.state, .done)
    }

    func testARefusalKeepsTheStepsAsSkipped() {
        let (store, _) = make()
        let r = store.routine("away")!
        store.apply(.routineRun(RoutineRun(id: "x", routineId: "away", label: "Away mode", state: .running, summary: nil, error: nil, steps: r.steps)))
        store.apply(.routineRun(RoutineRun(id: "x", routineId: "away", label: "Away mode", state: .failed, summary: "busy",
                                           error: "Morning check is still running", steps: [])))
        XCTAssertEqual(store.routineRuns["x"]?.steps.count, 6)
        XCTAssertTrue(store.routineRuns["x"]!.steps.allSatisfy { $0.state == .skipped })
    }

    func testReopenSwitchSendsTheActionAndShowsAtOnce() throws {
        let (store, mock) = make()
        let s = try XCTUnwrap(store.sessions.first { $0.id == "s-api" })
        XCTAssertEqual(s.reopen, true)
        store.setReopen(s, on: false)
        guard case .runAction(_, "session.reopen", let params, _)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        XCTAssertEqual(params["session"], .string("4101:1"))
        XCTAssertEqual(params["on"], .bool(false))
        XCTAssertEqual(store.sessions.first { $0.id == "s-api" }?.reopen, false)
    }

    func testSnapshotFromTheStore() throws {
        let (store, _) = make()
        let snap = store.widgetSnapshot(connected: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(snap.waitingCount, 2)
        XCTAssertEqual(snap.waits.map(\.name), ["ios-build", "api-refactor"], "oldest wait first")
        XCTAssertEqual(snap.waits[0].summary, "Asked a question", "a question's text is never copied")
        XCTAssertEqual(snap.waits[1].summary, "Wants to run npm test -- billing")
        XCTAssertEqual(snap.top?.label, String("first.middle.lastname.longest-example+claude-max@example.com".prefix(31)) + "…")
        XCTAssertTrue(snap.top?.active == true)
        XCTAssertEqual(snap.disks.map(\.label), ["Linux", "M:"])
        XCTAssertEqual(snap.gameMode, false)
        XCTAssertFalse(snap.diskLow)
        XCTAssertLessThanOrEqual(snap.accounts.count, WidgetSnapshot.maxAccounts)
        XCTAssertEqual(snap.accounts.first?.active, true)
    }
}

final class RoutineSlideTitleTests: XCTestCase {
    func testSlideTitleFitsAndKeepsAcronyms() {
        XCTAssertEqual(RoutineSheet.slideTitle("Away mode"), "Slide to run away mode")
        XCTAssertEqual(RoutineSheet.slideTitle("WSL tidy"), "Slide to run WSL tidy")
        XCTAssertEqual(RoutineSheet.slideTitle("Restart WSL + reopen"), "Slide to run")
    }
}

final class WidgetSnapshotTests: XCTestCase {
    func testRoundTrip() throws {
        var s = WidgetSnapshot.sample
        s.updatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        s.routine = .init(label: "Away mode", done: 2, total: 6, state: "running")
        // Whole seconds: JSON doubles don't keep every sub-microsecond bit of "now"-based sample dates.
        for i in s.waits.indices { s.waits[i].since = Date(timeIntervalSince1970: 1_799_999_000 - Double(i) * 60) }
        s.top?.resetsAt = Date(timeIntervalSince1970: 1_800_200_000)
        let data = s.encoded()
        let back = try XCTUnwrap(WidgetSnapshot.decode(data))
        XCTAssertEqual(back, s.clipped())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(json["updatedAt"] as? Double, 1_800_000_000, "seconds since 1970")
        XCTAssertNil(json["pairingKey"])
    }

    func testOtherVersionsAndJunkDecodeToNil() {
        var s = WidgetSnapshot.sample
        s.version = 2
        let data = (try? WidgetSnapshot.encoder.encode(s)) ?? Data()
        XCTAssertNil(WidgetSnapshot.decode(data))
        XCTAssertNil(WidgetSnapshot.decode(Data("{".utf8)))
        XCTAssertNil(WidgetSnapshot.decode(Data()))
    }

    func testClippedCapsListsAndStrings() {
        var s = WidgetSnapshot.sample
        s.waits = (0..<9).map { _ in .init(name: String(repeating: "n", count: 90), summary: String(repeating: "s", count: 200), since: nil) }
        s.accounts = Array(repeating: s.accounts[0], count: 10)
        s.disks = Array(repeating: s.disks[0], count: 6)
        s.waitingCount = -3
        let c = s.clipped()
        XCTAssertEqual(c.waits.count, 3)
        XCTAssertEqual(c.waits[0].name.count, 40)
        XCTAssertEqual(c.waits[0].summary.count, 80)
        XCTAssertTrue(c.waits[0].summary.hasSuffix("…"))
        XCTAssertEqual(c.accounts.count, 4)
        XCTAssertEqual(c.disks.count, 3)
        XCTAssertEqual(c.waitingCount, 0)
    }

    func testSaveAndLoadThroughDefaults() {
        let d = UserDefaults(suiteName: "snapshot.tests")!
        d.removePersistentDomain(forName: "snapshot.tests")
        XCTAssertNil(WidgetSnapshot.load(from: d))
        WidgetSnapshot.sample.save(to: d)
        XCTAssertEqual(WidgetSnapshot.load(from: d)?.waitingCount, 2)
    }

    func testStaleAndDisk() {
        var s = WidgetSnapshot.sample
        let now = Date()
        s.updatedAt = now.addingTimeInterval(-14 * 60)
        XCTAssertFalse(s.isStale(now: now))
        s.updatedAt = now.addingTimeInterval(-16 * 60)
        XCTAssertTrue(s.isStale(now: now))
        s.disks[1].freeGiB = 12
        XCTAssertTrue(s.diskLow)
        XCTAssertEqual(s.tightestDisk?.label, "M:")
    }

    func testSpokenAnswer() {
        let now = Date()
        var s = WidgetSnapshot.sample
        s.updatedAt = now
        XCTAssertEqual(WidgetSnapshot.spoken(s, now: now),
                       "2 sessions are waiting: api-refactor wants to run npm test -- billing; ios-build asked a question.")
        s.waitingCount = 0
        s.waits = []
        s.connected = false
        s.updatedAt = now.addingTimeInterval(-3 * 3600)
        XCTAssertEqual(WidgetSnapshot.spoken(s, now: now), "Nothing is waiting. That was 3 hours ago.")
        XCTAssertTrue(WidgetSnapshot.spoken(nil).contains("Open CWB Remote"))
        s.waitingCount = 5
        s.waits = [.init(name: "a", summary: "Asked a question", since: nil)]
        s.connected = true
        s.updatedAt = now
        XCTAssertEqual(WidgetSnapshot.spoken(s, now: now), "5 sessions are waiting: a asked a question, and 4 more.")
    }

    func testAgeWords() {
        XCTAssertEqual(WidgetSnapshot.ageWords(30), "a minute")
        XCTAssertEqual(WidgetSnapshot.ageWords(12 * 60), "12 minutes")
        XCTAssertEqual(WidgetSnapshot.ageWords(3600), "1 hour")
        XCTAssertEqual(WidgetSnapshot.ageWords(2 * 86400), "2 days")
    }
}

final class DeepLinkTests: XCTestCase {
    func testParse() {
        func p(_ s: String) -> DeepLink? { DeepLink(url: URL(string: s)!) }
        XCTAssertEqual(p("cwbremote://tab/waiting"), .tab(.waiting))
        XCTAssertEqual(p("CWBREMOTE://TAB/Accounts"), .tab(.accounts))
        XCTAssertEqual(p("cwbremote://session/s-api"), .session("s-api"))
        XCTAssertEqual(p("cwbremote://routine/away"), .command(.runRoutine("away")))
        XCTAssertEqual(p("cwbremote://do/lock"), .command(.lockPC))
        XCTAssertEqual(p("cwbremote://do/wake"), .command(.wakePC))
        XCTAssertEqual(p("cwbremote://do/answer-yes"), .command(.answerYes))
        XCTAssertEqual(p("cwbremote://do/game-on"), .command(.gameMode(true)))
        XCTAssertEqual(p("cwbremote://do/game-off"), .command(.gameMode(false)))
    }

    func testRejects() {
        for s in ["mrw2://tab/wall", "cwbremote://tab/settings", "cwbremote://do/shutdown", "cwbremote://do/lock?now=1",
                  "cwbremote://routine/" + String(repeating: "a", count: 65), "cwbremote://routine/a%20b", "cwbremote://tab/wall/extra",
                  "cwbremote://exec/rm", "cwbremote://tab", "https://example.com/tab/wall", "cwbremote://do/lock#x"] {
            XCTAssertNil(DeepLink(url: URL(string: s)!), s)
        }
    }

    func testRoundTrip() {
        let links: [DeepLink] = DeepLink.Tab.allCases.map { .tab($0) } + [
            .session("4101:88123"), .command(.runRoutine("morning")), .command(.lockPC), .command(.wakePC),
            .command(.answerYes), .command(.gameMode(true)), .command(.gameMode(false)),
        ]
        for l in links { XCTAssertEqual(DeepLink(url: l.url), l, l.url.absoluteString) }
        XCTAssertEqual(DeepLink.tab(.waiting).url.absoluteString, "cwbremote://tab/waiting")
    }

    func testPendingCommandIsTakenOnceAndExpires() {
        let d = UserDefaults(suiteName: "inbox.tests")!
        d.removePersistentDomain(forName: "inbox.tests")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        PendingCommand.post(.lockPC, to: d, now: t0)
        XCTAssertEqual(PendingCommand.take(from: d, now: t0.addingTimeInterval(10)), .lockPC)
        XCTAssertNil(PendingCommand.take(from: d, now: t0.addingTimeInterval(11)), "taken once")
        PendingCommand.post(.runRoutine("away"), to: d, now: t0)
        XCTAssertNil(PendingCommand.take(from: d, now: t0.addingTimeInterval(6 * 60)), "older than 5 minutes is dropped")
        PendingCommand.post(.gameMode(true), to: d, now: t0)
        PendingCommand.post(.answerYes, to: d, now: t0)
        XCTAssertEqual(PendingCommand.take(from: d, now: t0), .answerYes, "the newest wins")
        d.set(Data("junk".utf8), forKey: PendingCommand.key)
        XCTAssertNil(PendingCommand.take(from: d, now: t0))
    }

    func testCommandTitles() {
        XCTAssertEqual(PendingCommand.runRoutine("away").title, "Run Away mode")
        XCTAssertEqual(PendingCommand.gameMode(false).title, "Turn Game mode off")
    }
}
