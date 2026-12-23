import XCTest
import Network
import LocalAuthentication
@testable import MacRemote

/// The real message numbers and JSON shapes (shared/Protocol.swift), the
/// lenient decoding, and the Face ID proof.
@MainActor
final class ControlWireTests: XCTestCase {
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

    private var sessions: [AgentSession] {
        for e in events.reversed() { if case .sessions(let l) = e { return l } }
        return []
    }

    static let sessionList = """
    {"wsl":"up","claude":[
      {"pid":4101,"procStart":"88123","sessionId":"aaaaaaaa-0000-0000-0000-000000000001","cwd":"/home/u/dev/app","name":"api",
       "status":"waiting","statusUpdatedAt":1766400000123,"waitingFor":"permission prompt","account":"Claude 2","tmux":true,
       "ref":"4101:88123","lastLine":{"role":"assistant","text":"Running the tests"},
       "pending":{"tool":"Bash","preview":"npm test","choices":[{"n":1,"label":"Yes"},{"n":2,"label":"Yes, and don't ask again for npm"},{"n":3,"label":"No"}]}},
      {"pid":4102,"procStart":"88124","sessionId":"aaaaaaaa-0000-0000-0000-000000000002","name":"q","status":"thinking-hard",
       "ref":"4102:88124","someNewField":{"x":1}},
      {"pid":4103,"sessionId":"no-ref-so-dropped"},
      {"pid":4104,"procStart":"1","sessionId":"aaaaaaaa-0000-0000-0000-000000000004","name":"ask","status":"waiting",
       "statusUpdatedAt":1766400001000,"waitingFor":"input needed","ref":"4104:1",
       "pending":{"question":"Which color?","options":["Red","Blue"]}}
    ],"codex":[{"pid":5001,"procStart":"9","ref":"5001:9","sessionId":"cccccccc-0000-0000-0000-000000000001","status":"busy","account":"Codex 1"}]}
    """

    func testSessionListUsesTheRealIdAndShape() {
        XCTAssertEqual(MessageType.sessionList.rawValue, 0x53)
        ingest(.sessionList, Self.sessionList)
        let list = sessions
        XCTAssertEqual(list.count, 4, "the item with no ref is dropped alone")
        let api = list[0]
        XCTAssertEqual(api.ref, "4101:88123")
        XCTAssertEqual(api.statusAt, 1766400000123)
        XCTAssertEqual(api.accountLabel, "Claude 2")
        XCTAssertEqual(api.waiting?.kind, .permission)
        XCTAssertEqual(api.waiting?.option(.always)?.number, 2)
        XCTAssertEqual(api.waiting?.option(.no)?.number, 3)
        XCTAssertEqual(api.tab, .tmux)
        XCTAssertEqual(list[1].status, .unknown, "an unknown status decodes softly")
        XCTAssertEqual(list[2].waiting?.options.map(\.label), ["Red", "Blue"])
        XCTAssertEqual(list[3].tool, .codex)
    }

    func testBadPayloadIsDroppedNotFatal() {
        source.ingest(type: MessageType.sessionList.rawValue, payload: Data("{oops".utf8))
        source.ingest(type: 0x7F, payload: Data())
        XCTAssertTrue(events.isEmpty)
    }

    func testAnswerGoesOutAsClaudeAnswerWithThePromptTime() throws {
        ingest(.sessionList, Self.sessionList)
        let api = sessions[0]
        source.send(.answer(sessionId: api.id, role: .always, option: nil, promptSince: api.waitStart))
        let (type, body) = try XCTUnwrap(sent.last)
        XCTAssertEqual(type, 0x40)
        XCTAssertEqual(body["action"] as? String, "claude.answer")
        let p = try XCTUnwrap(body["params"] as? [String: Any])
        XCTAssertEqual(p["session"] as? String, "4101:88123")
        XCTAssertEqual(p["statusAt"] as? Int64, 1766400000123)
        XCTAssertEqual(p["choice"] as? String, "always")
        XCTAssertNil(p["option"], "the phone sends the meaning, never a fixed digit")

        let ask = sessions[2]
        source.send(.answer(sessionId: ask.id, role: .other, option: 2, promptSince: ask.waitStart))
        let q = try XCTUnwrap(sent.last?.1["params"] as? [String: Any])
        XCTAssertEqual(q["choice"] as? String, "option")
        XCTAssertEqual(q["option"] as? Int, 2)
    }

    func testRequestsUseTheRealTypes() throws {
        ingest(.sessionList, Self.sessionList)
        let sid = sessions[0].id
        source.send(.subscribe(true))
        XCTAssertEqual(sent.map(\.0), [0x42, 0x60])
        sent = []
        source.send(.reply(sessionId: sid, text: "go on\nplease"))
        XCTAssertEqual(sent.last?.1["action"] as? String, "claude.send")
        XCTAssertEqual((sent.last?.1["params"] as? [String: Any])?["text"] as? String, "go on please", "one line for the helper")
        source.send(.stop(sessionId: sid))
        XCTAssertEqual(sent.last?.1["action"] as? String, "claude.stop")
        XCTAssertEqual(sent.last?.1["confirm"] as? Bool, true, "medium risk carries confirm")
        source.send(.transcript(sessionId: sid))
        XCTAssertEqual(sent.last?.1["action"] as? String, "claude.tail")
        source.send(.upright(true))
        XCTAssertEqual(sent.last?.1["action"] as? String, "upright.on")
        source.send(.switchAll(requestId: "sw-1", tool: .claude, toAccountId: "claude-3"))
        XCTAssertEqual(sent.last?.0, 0x61)
        XCTAssertEqual(sent.last?.1["id"] as? String, "sw-1")
        XCTAssertEqual(sent.last?.1["op"] as? String, "switchAll")
        XCTAssertEqual(sent.last?.1["target"] as? String, "claude-3")
        source.send(.setThreshold(tool: .codex, threshold: 30, preArm: 95))
        XCTAssertEqual(sent.last?.1["threshold"] as? Int, 50, "clamped to 50-100")
        XCTAssertEqual(sent.last?.1["preArm"] as? Int, 50, "never above the threshold (the helper refuses that)")
        source.send(.signInInput(signInId: "si-1", text: "abc"))
        XCTAssertEqual(sent.last?.0, 0x62)
        XCTAssertTrue(sent.allSatisfy { (0x40...0x8F).contains($0.0) })
    }

    func testTailResultBecomesTranscript() {
        ingest(.sessionList, Self.sessionList)
        source.send(.transcript(sessionId: sessions[0].id))
        let id = sent.last?.1["id"] as? String ?? ""
        ingest(.actionUpdate, #"{"id":"\#(id)","action":"claude.tail","state":"done","result":{"sessionId":"x","lines":[{"role":"user","text":"hi"},{"role":"assistant","text":"Hello"},{"role":"tool","text":"[Bash] ls"}]}}"#)
        guard case .transcript(let t)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(t.lines, ["> hi", "● Hello", "  ⎿ [Bash] ls"])
    }

    func testCatalogMapsAndHidesSessionVerbs() {
        ingest(.actionCatalog, """
        {"version":1,"actions":[
          {"id":"claude.answer","label":"Answer","group":"sessions","risk":"low","params":[]},
          {"id":"pc.shutdown","label":"Shut down PC","group":"power","risk":"high","params":[{"name":"word","type":"enum","required":true,"options":["shutdown"]}]},
          {"id":"future.thing","label":"New","group":"brandNew","risk":"extreme","params":[{"name":"x","type":"weird"}]},
          {"label":"no id: dropped"}],
         "quickGrid":[],"dirs":[{"id":"dev","label":"~/dev","path":"/home/u/dev"}],"accounts":[{"id":"c1","label":"Claude 1"}],"apps":[]}
        """)
        guard case .actions(let list)? = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(list.map(\.id), ["pc.shutdown", "future.thing"])
        XCTAssertEqual(list[0].typedConfirm, "shutdown")
        XCTAssertEqual(list[1].risk, .high, "an unknown risk is treated as high")
        guard case .catalogRefs(let dirs, let accounts, _)? = events.last else { return XCTFail() }
        XCTAssertEqual(dirs.first?.id, "dev")
        XCTAssertEqual(accounts.first?.label, "Claude 1")
    }

    func testAccountsSnapshotIsLenient() {
        XCTAssertEqual(MessageType.accountsSnapshot.rawValue, 0x68)
        ingest(.accountsSnapshot, """
        {"v":1,"claude":{"active":"claude-2","autoSwitch":"auto","threshold":90,"preArm":85,"next":"claude-3",
          "accounts":[
            {"id":"claude-1","label":"Claude 1","kind":"native","status":"ok","windows":[{"key":"5h","label":"5 hours","pct":"41.5","resetsAt":"2026-12-23T10:00:00Z"},{"key":"week","pct":97}],"sessions":2,"chip":"low"},
            {"id":"claude-2","label":"Claude 2","status":"brandNewStatus","chip":"brandNewChip","active":true,"sessions":3},
            {"label":"no id: dropped"},
            {"id":"claude-3","label":"Claude 3","signedIn":false,"status":"reauth"}],
          "attention":1,"sessions":5,"usageSource":{"name":"ccpool","error":"stale","fetchedAt":"2026-12-23T09:00:00Z"}},
         "codex":null,"switch":{"claude":null,"codex":null},"suggestions":{},"signIns":[{"signInId":"s1","provider":"codex","account":"codex-2","state":"code","code":"AB12-CD34","url":"https://example.com/d","future":1}],
         "extra":"ignored"}
        """)
        var accounts: [AgentAccount] = []
        var meta: AccountsMeta?
        var flow: SignInFlow?
        for e in events {
            if case .accounts(let a) = e { accounts = a }
            if case .accountsMeta(.claude, let m) = e { meta = m }
            if case .signIn(let f) = e { flow = f }
        }
        XCTAssertEqual(accounts.map(\.id), ["claude-1", "claude-2", "claude-3"], "a bad card is dropped alone")
        XCTAssertEqual(accounts[0].fiveHour?.pct, 41.5, "numbers sent as strings still read")
        XCTAssertEqual(accounts[0].week?.pct, 97)
        XCTAssertNotNil(accounts[0].fiveHour?.resetsAt)
        XCTAssertEqual(accounts[1].state, .unknown)
        XCTAssertEqual(accounts[1].chip, "brandNewChip")
        XCTAssertTrue(accounts[1].active)
        XCTAssertEqual(accounts[2].state, .signedOut)
        XCTAssertEqual(meta?.autoSwitch, .auto)
        XCTAssertEqual(meta?.threshold, 90)
        XCTAssertEqual(meta?.usageError, "stale")
        XCTAssertEqual(flow?.code, "AB12-CD34")
        XCTAssertEqual(flow?.tool, .codex)

        // Sessions then map their account label to the id.
        ingest(.sessionList, Self.sessionList)
        XCTAssertEqual(sessions[0].accountId, "claude-2")
    }

    func testSwitchUpdate() {
        ingest(.accountsSwitch, """
        {"provider":"claude","state":"running","to":"claude-3","toLabel":"Claude 3","from":["claude-2"],
         "sessions":[{"sessionId":"a","name":"api","from":"claude-2","fromLabel":"Claude 2","state":"waiting-turn"},
                     {"sessionId":"b","name":"web","state":"moved"},{"name":"no id"}]}
        """)
        guard case .switchPlans(let plans)? = events.last, let p = plans[.claude] else { return XCTFail("\(events)") }
        XCTAssertTrue(p.running)
        XCTAssertEqual(p.items.count, 2)
        XCTAssertTrue(p.items[0].canForce)
        XCTAssertEqual(p.doneCount, 1)
    }

    /// Same vector as host-win/Tests/PowerToolsTests.cs.
    func testProofMatchesTheHostVector() {
        let pairKey = Data((1...32).map { UInt8($0) })
        let nonce = Data((100..<132).map { UInt8($0) })
        let ck = ConfirmProof.deriveKey(pairingKey: pairKey)
        let r = ActionRequestWire(id: "req-1", action: "pc.shutdown",
                                  params: ["word": .string("shutdown"), "n": .number(5), "enter": .bool(true), "skip": .null])
        let proof = ConfirmProof.proof(confirmKey: ck, nonce: nonce, id: r.id, action: r.action, params: r.canonicalParams)
        XCTAssertEqual(proof.hexString, "b6bfe1fbcb6d6fda9b279b1c34da963383d44d946f728cab35bded5f0ae1cc4a")
    }

    func testHighRiskSendsTheProofForTheHostNonce() throws {
        let pairKey = Data((1...32).map { UInt8($0) })
        source.keyOverride = ConfirmProof.deriveKey(pairingKey: pairKey)
        source.send(.runAction(requestId: "r-9", actionId: "wsl.restart", params: [:], confirm: true))
        XCTAssertNil(sent.last?.1["proof"], "no proof before the host's nonce")
        let nonceHex = String(repeating: "0f", count: 32)
        ingest(.actionUpdate, #"{"id":"r-9","action":"wsl.restart","state":"needsConfirm","nonce":"\#(nonceHex)","summary":"Restart WSL"}"#)
        guard case .needsConfirm(let p)? = events.last else { return XCTFail("\(events)") }
        source.send(.confirm(p))
        let body = try XCTUnwrap(sent.last?.1)
        XCTAssertEqual(body["id"] as? String, "r-9")
        XCTAssertEqual(body["nonce"] as? String, nonceHex)
        let expect = ConfirmProof.proof(confirmKey: ConfirmProof.deriveKey(pairingKey: pairKey), nonce: Data(hex: nonceHex)!,
                                        id: "r-9", action: "wsl.restart", params: [:])
        XCTAssertEqual(body["proof"] as? String, expect.hexString)
    }

    func testNoProofWithoutAPairingOrFaceIDForThatRequest() {
        // No keyOverride: the key comes only from the Face ID Keychain item.
        source.send(.runAction(requestId: "r-10", actionId: "wsl.restart", params: [:], confirm: true))
        let nonceHex = String(repeating: "0e", count: 32)
        ingest(.actionUpdate, #"{"id":"r-10","action":"wsl.restart","state":"needsConfirm","nonce":"\#(nonceHex)","summary":"Restart WSL"}"#)
        guard case .needsConfirm(let p)? = events.last else { return XCTFail("\(events)") }
        let before = sent.count
        source.send(.confirm(p))
        XCTAssertEqual(sent.count, before, "no proof goes out")
        guard case .notice? = events.last else { return XCTFail("the user is told: \(events)") }
    }

    func testAFaceIDResultIsUsedOnceAndExpires() {
        let ctx = LAContext()
        ConfirmAuthorizations.put("q-1", ctx)
        XCTAssertTrue(ConfirmAuthorizations.take("q-1") === ctx)
        XCTAssertNil(ConfirmAuthorizations.take("q-1"), "taken once")
        XCTAssertNil(ConfirmAuthorizations.take("never-put"))
        XCTAssertNotEqual(ConfirmKeyStore.account(pairingKey: Data(repeating: 1, count: 32)),
                          ConfirmKeyStore.account(pairingKey: Data(repeating: 2, count: 32)), "one item per pairing")
        let name = ConfirmKeyStore.account(pairingKey: Data(repeating: 1, count: 32))
        XCTAssertTrue(name.hasPrefix("confirm.") && name.count == 24, "8 bytes of a hash, never the key: \(name)")
    }

    func testMoveAnywayCarriesItsOwnProof() throws {
        let pairKey = Data((7...38).map { UInt8($0) })
        source.keyOverride = ConfirmProof.deriveKey(pairingKey: pairKey)
        source.send(.forceMove(requestId: "fm-1", tool: .claude, sessionId: "sess-1"))
        XCTAssertEqual(sent.last?.1["op"] as? String, "forceMove")
        XCTAssertNil(sent.last?.1["proof"])
        let nonceHex = String(repeating: "a1", count: 32)
        ingest(.accountsReply, #"{"type":"reply","id":"fm-1","op":"forceMove","ok":false,"needsConfirm":true,"nonce":"\#(nonceHex)","summary":"Move api now"}"#)
        guard case .needsConfirm(let p)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(p.kind, .forceMove)
        source.send(.confirm(p))
        let body = try XCTUnwrap(sent.last?.1)
        XCTAssertEqual(sent.last?.0, 0x61)
        let expect = ConfirmProof.proof(confirmKey: ConfirmProof.deriveKey(pairingKey: pairKey), nonce: Data(hex: nonceHex)!,
                                        id: "fm-1", action: "accounts.forceMove",
                                        params: ["provider": "claude", "sessionId": "sess-1"])
        XCTAssertEqual(body["proof"] as? String, expect.hexString)
        XCTAssertEqual(body["nonce"] as? String, nonceHex)
    }

    func testSwitchingAccountsCarriesItsProof() throws {
        let pairKey = Data((7...38).map { UInt8($0) })
        let key = ConfirmProof.deriveKey(pairingKey: pairKey)
        source.keyOverride = key
        let nonceHex = String(repeating: "b2", count: 32)
        // switchAll to the best account (no target): the proof covers target "".
        source.send(.switchAll(requestId: "sw-2", tool: .claude, toAccountId: nil))
        XCTAssertNil(sent.last?.1["target"])
        ingest(.accountsReply, #"{"type":"reply","id":"sw-2","op":"switchAll","ok":false,"needsConfirm":true,"nonce":"\#(nonceHex)","summary":"Every session moves"}"#)
        guard case .needsConfirm(let p)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(p.kind, .accounts)
        XCTAssertEqual(p.title, "Switch accounts")
        source.send(.confirm(p))
        var expect = ConfirmProof.proof(confirmKey: key, nonce: Data(hex: nonceHex)!, id: "sw-2", action: "accounts.switchAll",
                                        params: ["provider": "claude", "target": ""])
        XCTAssertEqual(sent.last?.1["proof"] as? String, expect.hexString)
        XCTAssertEqual(sent.last?.1["op"] as? String, "switchAll")
        // Undo: provider only.
        source.send(.undoSwitch(requestId: "u-1", tool: .claude))
        XCTAssertEqual(sent.last?.1["op"] as? String, "undoSwitch")
        ingest(.accountsReply, #"{"type":"reply","id":"u-1","op":"undoSwitch","ok":false,"needsConfirm":true,"nonce":"\#(nonceHex)"}"#)
        guard case .needsConfirm(let pu)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(pu.title, "Switch back")
        source.send(.confirm(pu))
        expect = ConfirmProof.proof(confirmKey: key, nonce: Data(hex: nonceHex)!, id: "u-1", action: "accounts.undoSwitch",
                                    params: ["provider": "claude"])
        XCTAssertEqual(sent.last?.1["proof"] as? String, expect.hexString)
        // A proof is made once: a second confirm sends nothing.
        let n = sent.count
        source.send(.confirm(pu))
        XCTAssertEqual(sent.count, n)
        // Accepting a suggestion covers accept "true"; declining needs no proof.
        source.send(.answerSuggestion(requestId: "q-1", tool: .claude, accept: true))
        ingest(.accountsReply, #"{"type":"reply","id":"q-1","op":"answerSuggestion","ok":false,"needsConfirm":true,"nonce":"\#(nonceHex)"}"#)
        guard case .needsConfirm(let pq)? = events.last else { return XCTFail("\(events)") }
        source.send(.confirm(pq))
        expect = ConfirmProof.proof(confirmKey: key, nonce: Data(hex: nonceHex)!, id: "q-1", action: "accounts.answerSuggestion",
                                    params: ["provider": "claude", "accept": "true"])
        XCTAssertEqual(sent.last?.1["proof"] as? String, expect.hexString)
        XCTAssertFalse(AccountsRequest.answerSuggestion("claude", accept: false).needsProof)
        XCTAssertTrue(AccountsRequest.setActive("claude", "claude-2").needsProof)
        XCTAssertEqual(AccountsRequest.setActive("claude", "claude-2").proofParams, ["provider": "claude", "account": "claude-2"])
    }

    func testOrderIdleWaitLogAndPrearmRequests() {
        source.send(.setOrder(tool: .claude, order: ["claude-3", "claude-1"]))
        XCTAssertEqual(sent.last?.1["op"] as? String, "setOrder")
        XCTAssertEqual(sent.last?.1["order"] as? [String], ["claude-3", "claude-1"])
        source.send(.setIdleWait(tool: .claude, minutes: 99))
        XCTAssertEqual(sent.last?.1["op"] as? String, "setAutoSwitch")
        XCTAssertEqual(sent.last?.1["idleWaitMinutes"] as? Int, 60, "clamped to 1-60")
        source.send(.requestLog)
        XCTAssertEqual(sent.last?.1["op"] as? String, "log")
        source.send(.prearm(tool: .claude, accountId: "claude-2"))
        XCTAssertEqual(sent.last?.1["op"] as? String, "prearm")
        XCTAssertTrue(sent.allSatisfy { $0.0 == 0x61 })
    }

    func testRemoteLinksLogAndBannerDecode() throws {
        XCTAssertEqual(MessageType.accountsRemoteLinks.rawValue, 0x8C)
        XCTAssertEqual(MessageType.accountsLog.rawValue, 0x8D)
        XCTAssertEqual(MessageType.accountsBanner.rawValue, 0x8E)
        XCTAssertTrue(PowerWire.isControl(0x8C) && PowerWire.isControl(0x8E) && !PowerWire.isControl(0x90))
        ingest(.accountsRemoteLinks, #"{"type":"remoteLinks","sessions":[{"sessionId":"s1","name":"api","status":"idle","account":"claude-2","accountLabel":"Claude 2","remoteControl":true,"url":"https://claude.ai/code/session_01ABC"},{"sessionId":"s2","name":"evil","remoteControl":true,"url":"https://example.invalid/x"},{"name":"no id"}],"accounts":["claude-2"]}"#)
        guard case .remoteLinks(let links)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(links.count, 2, "the one with no id is dropped alone")
        XCTAssertEqual(links[0].url, "https://claude.ai/code/session_01ABC")
        XCTAssertEqual(links[0].account, "claude-2")
        XCTAssertNil(links[1].url, "only claude.ai links are kept")
        ingest(.accountsLog, #"{"type":"log","entries":[{"ts":"2026-12-23T10:00:00Z","event":"switchStart","to":"claude-2","reason":"limit","initiator":"auto"},{"ts":"2026-12-23T10:00:09Z","result":"moved","session":"api","to":"claude-2","seconds":9,"checks":{"process":true,"transcript":true,"remoteControl":false}}]}"#)
        guard case .accountsLog(let log)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(log.count, 2)
        XCTAssertEqual(SwitchLogText.title(log[0], label: { $0 ?? "?" }), "Switch to claude-2 started")
        XCTAssertEqual(SwitchLogText.title(log[1], label: { $0 ?? "?" }), "api moved to claude-2")
        XCTAssertEqual(SwitchLogText.detail(log[1]), "9 s · ✓ process ✓ transcript ✗ Remote Control")
        ingest(.accountsBanner, #"{"type":"banner","provider":"claude","kind":"autoSwitched","to":"claude-2","from":"claude-1","moved":3,"canUndo":true,"message":"Moved 3 sessions"}"#)
        guard case .banner(let b)? = events.last else { return XCTFail("\(events)") }
        XCTAssertTrue(b.canUndo)
        XCTAssertEqual(b.from, "claude-1")
    }

    func testSnapshotCarriesOrderPrearmUndoAndLoginWarnings() throws {
        ingest(.accountsSnapshot, #"{"type":"snapshot","v":1,"claude":{"active":"claude-1","accounts":[{"id":"claude-1","label":"Claude 1","signedIn":true,"status":"ok","eligible":true,"hasRoom":true,"rank":1,"loginWarn":true,"loginExpiresAt":"2027-01-01T00:00:00Z","chip":"active","active":true},{"id":"claude-2","label":"Claude 2","signedIn":true,"status":"ok","eligible":true,"rank":0}],"order":["claude-2","claude-1"],"idleWaitMinutes":15,"prearm":{"account":"claude-2","ok":true,"at":"2026-12-23T10:00:00Z","method":"message"},"lastSwitch":{"from":"claude-2","to":"claude-1","moved":2,"canUndo":true,"undoUntil":"2026-12-23T12:00:00Z"},"loginWarnings":1},"switch":{"claude":{"provider":"claude","state":"running","to":"claude-1","toLabel":"Claude 1","prearm":{"account":"claude-1","ok":true},"sessions":[{"sessionId":"s1","name":"api","state":"moved","checks":{"process":true,"transcript":true,"remoteControl":true},"remoteControlUrl":"https://claude.ai/code/session_01X","account":"claude-1"},{"sessionId":"s2","name":"b","state":"still-busy"}]}}}"#)
        var accounts: [AgentAccount] = []
        var meta: AccountsMeta?
        var plans: [AgentTool: SwitchPlan] = [:]
        for e in events {
            switch e {
            case .accounts(let l): accounts = l
            case .accountsMeta(.claude, let m): meta = m
            case .switchPlans(let p): plans = p
            default: break
            }
        }
        XCTAssertEqual(accounts.first?.loginWarn, true)
        XCTAssertNotNil(accounts.first?.loginExpiresAt)
        XCTAssertEqual(accounts.first?.hasRoom, true)
        XCTAssertEqual(accounts.map(\.rank), [1, 0])
        XCTAssertEqual(meta?.order, ["claude-2", "claude-1"])
        XCTAssertEqual(meta?.idleWaitMinutes, 15)
        XCTAssertEqual(meta?.prearm?.ok, true)
        XCTAssertEqual(meta?.lastSwitch?.canUndo, true)
        XCTAssertEqual(meta?.loginWarnings, 1)
        let plan = try XCTUnwrap(plans[.claude])
        XCTAssertTrue(plan.items[0].verified)
        XCTAssertEqual(plan.items[0].remoteControlUrl, "https://claude.ai/code/session_01X")
        XCTAssertFalse(plan.items[1].isFinished, "a still-busy session keeps being retried")
        XCTAssertEqual(plan.prearmOk, true)
    }

    func testUsageSourcePerWindowDecodes() {
        ingest(.accountsSnapshot, #"{"type":"snapshot","v":1,"claude":{"accounts":[{"id":"claude-1","label":"Claude 1","signedIn":true,"status":"ok","usageFrom":"mixed","windows":[{"key":"5h","label":"5-hour","pct":10,"resetsAt":null,"from":"tracker","at":"2026-12-21T10:00:00Z"},{"key":"week","label":"Weekly","pct":62,"resetsAt":"2026-12-26T23:00:00Z","from":"pc","at":"2026-12-23T19:00:00Z"}]}]}}"#)
        var accounts: [AgentAccount] = []
        for e in events { if case .accounts(let l) = e { accounts = l } }
        let a = accounts.first
        XCTAssertEqual(a?.usageFrom, "mixed")
        XCTAssertEqual(a?.windows.map { $0.from ?? "-" }, ["tracker", "pc"])
        XCTAssertNotNil(a?.windows.last?.at)
        XCTAssertEqual(a?.week?.pct, 62)
    }

    func testPinAndRoomFloorRequests() {
        source.send(.setPin(tool: .claude, accountId: "claude-4"))
        XCTAssertEqual(sent.last?.1["op"] as? String, "setAutoSwitch")
        XCTAssertEqual(sent.last?.1["pin"] as? String, "claude-4")
        source.send(.setPin(tool: .claude, accountId: nil))
        XCTAssertEqual(sent.last?.1["pin"] as? String, "", "an empty pin clears it (nil would be left out)")
        source.send(.setRoomFloor(tool: .claude, percent: 80))
        XCTAssertEqual(sent.last?.1["roomFloor"] as? Int, 50, "clamped to 0-50")
        XCTAssertNil(sent.last?.1["pin"])
        XCTAssertFalse(AccountsRequest.setPin("claude", "claude-4").needsProof)
    }

    func testNextReasonRoomFloorAndPinDecode() {
        ingest(.accountsSnapshot, #"{"type":"snapshot","v":1,"claude":{"active":"claude-1","next":"claude-4","roomFloor":15,"pin":"claude-4","nextReason":{"account":"claude-4","label":"Claude 4","why":"pinned","resetsAt":"2026-12-25T18:00:00Z","left":100},"accounts":[{"id":"claude-1","signedIn":true,"status":"ok"},{"id":"claude-4","signedIn":true,"status":"ok"}]}}"#)
        var meta: AccountsMeta?
        for e in events { if case .accountsMeta(.claude, let m) = e { meta = m } }
        XCTAssertEqual(meta?.next, "claude-4")
        XCTAssertEqual(meta?.roomFloor, 15)
        XCTAssertEqual(meta?.pin, "claude-4")
        XCTAssertEqual(meta?.nextReason?.why, "pinned")
        XCTAssertEqual(meta?.nextReason?.left, 100)
        XCTAssertEqual(meta?.nextReason?.resetsAt, "2026-12-25T18:00:00Z")
        // An older helper sends none of these: the defaults hold.
        events.removeAll()
        ingest(.accountsSnapshot, #"{"type":"snapshot","v":1,"claude":{"accounts":[]}}"#)
        for e in events { if case .accountsMeta(.claude, let m) = e { meta = m } }
        XCTAssertNil(meta?.nextReason)
        XCTAssertEqual(meta?.roomFloor, 10)
        XCTAssertNil(meta?.pin)
    }

    func testReplyResultField() {
        let r = AccountsWire.decode(AccountsReply.self, Data(#"{"id":"1","op":"moves","ok":true,"result":{"moves":[1,2]}}"#.utf8))
        XCTAssertEqual(r?.result?["moves"]?.array?.count, 2)
    }

    func testRawFramingRoundTrip() {
        var buffer = Framing.encode(rawType: 0x53, Data("{}".utf8)) + Framing.encode(rawType: 0x68, Data("{}".utf8))
        buffer.append(contentsOf: [0, 0, 0])   // a partial header stays for later
        let frames = Framing.drainRaw(&buffer)
        XCTAssertEqual(frames.map(\.0), [0x53, 0x68])
        XCTAssertEqual(buffer.count, 3)
    }

    func testMessageNumbers() {
        XCTAssertEqual(MessageType.secureAttention.rawValue, 0x26)
        XCTAssertEqual(MessageType.actionRequest.rawValue, 0x40)
        XCTAssertEqual(MessageType.displayInfo.rawValue, 0x54)
        XCTAssertEqual(MessageType.accountsRequest.rawValue, 0x61)
        XCTAssertEqual(MessageType.accountsAlert.rawValue, 0x6C)
        XCTAssertEqual(MessageType.accountsBanner.rawValue, 0x8E)
    }

    func testTaskbarBandFromHost() throws {
        let info = try XCTUnwrap(PowerWire.decode(DisplayInfoWire.self, Data(#"{"display":0,"width":3840,"height":2160,"scale":1.5,"taskbar":{"edge":"bottom","px":72,"frac":0.0333}}"#.utf8)))
        XCTAssertEqual(TaskbarShelf.band(info: info, contentHeight: 2160), 0.0333, accuracy: 0.0001)
        XCTAssertEqual(TaskbarShelf.band(info: nil, contentHeight: 1080), 48.0 / 1080, accuracy: 0.0001)
    }

    func testConnectErrorsNameThePCForAWindowsHost() {
        for e in [NWError.posix(.ECONNREFUSED), .posix(.ETIMEDOUT)] {
            let pc = RemoteClient.explain(e, windows: true)
            XCTAssertTrue(pc.contains("PC"), pc)
            XCTAssertFalse(pc.contains("Mac"), pc)
            XCTAssertTrue(RemoteClient.explain(e, windows: false).contains("Mac"))
        }
    }
}
