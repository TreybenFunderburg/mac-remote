import XCTest
@testable import MacRemote

@MainActor
final class StoreTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: "pitwall.tests")
        defaults.removePersistentDomain(forName: "pitwall.tests")
    }

    private func account(_ id: String, _ tool: AgentTool, _ index: Int, label: String? = nil) -> AgentAccount {
        AgentAccount(id: id, tool: tool, index: index, label: label, state: .ok, plan: nil, windows: [],
                     sessionCount: 0, waitingCount: nil, active: false, inUseByOther: nil, checkedAt: nil)
    }

    func testDefaultLabels() {
        let labels = AccountLabels(defaults: defaults)
        XCTAssertEqual(labels.label(for: account("c7", .claude, 7)), "Claude 7")
        XCTAssertEqual(labels.label(for: account("x3", .codex, 3)), "Codex 3")
    }

    func testHostLabelMayBeAnEmail() {
        let labels = AccountLabels(defaults: defaults)
        XCTAssertEqual(labels.label(for: account("c1", .claude, 1, label: "Night shift")), "Night shift")
        let email = "first.middle.lastname.longest-example+claude-max@example.com"
        XCTAssertEqual(labels.label(for: account("c2", .claude, 2, label: email)), email)
        // Bounded like the host (64), trimmed, no control characters; blank falls back.
        XCTAssertEqual(labels.label(for: account("c3", .claude, 3, label: String(repeating: "a", count: 80))).count, 64)
        XCTAssertEqual(labels.label(for: account("c4", .claude, 4, label: " a@b.example\n")), "a@b.example")
        XCTAssertEqual(labels.label(for: account("c5", .claude, 5, label: "   ")), "Claude 5")
    }

    func testLocalRenameWinsAndClears() {
        let labels = AccountLabels(defaults: defaults)
        labels.rename("c1", to: "  Main  ")
        XCTAssertEqual(labels.label(for: account("c1", .claude, 1, label: "Host name")), "Main")
        labels.rename("c1", to: "x@y.example")
        XCTAssertEqual(labels.label(for: account("c1", .claude, 1)), "x@y.example")
        labels.rename("c1", to: String(repeating: "a", count: 90))
        XCTAssertEqual(labels.label(for: account("c1", .claude, 1)).count, AccountLabels.maxLength)
        labels.rename("c1", to: "  ")
        XCTAssertEqual(labels.label(for: account("c1", .claude, 1, label: "Host name")), "Host name")
    }

    // MARK: Usage rows

    private func usage(_ state: AccountState, _ windows: [UsageWindow], backAt: Date? = nil) -> AgentAccount {
        var a = AgentAccount(id: "a", tool: .claude, index: 1, label: nil, state: state, plan: nil, windows: windows,
                             sessionCount: 0, waitingCount: nil, active: false, inUseByOther: nil, checkedAt: nil)
        a.backAt = backAt
        return a
    }

    func testUsageRowsSayWhyThereAreNoBars() {
        XCTAssertEqual(UsageText.emptyReason(usage(.ok, [])), "No usage data yet")         // Codex: no windows
        XCTAssertEqual(UsageText.emptyReason(usage(.signedOut, [])), "Sign in to use")
        XCTAssertEqual(UsageText.emptyReason(usage(.reauth, [])), "Sign in again to use")
        XCTAssertEqual(UsageText.emptyReason(usage(.unknown, [])), "No usage data yet")
        XCTAssertNil(UsageText.emptyReason(usage(.limit, [UsageWindow(key: "week", label: "Week", pct: 100)])))
    }

    func testFiveHourWindowShowsFirstWhenPresent() {
        let a = usage(.ok, [UsageWindow(key: "opus", label: "Opus week", pct: 3),
                            UsageWindow(key: "week", label: "Week", pct: 40),
                            UsageWindow(key: "5h", label: "5 hours", pct: 12)])
        XCTAssertEqual(UsageText.windows(a).map(\.key), ["5h", "week", "opus"])
        XCTAssertEqual(UsageText.windows(a).map(UsageText.title), ["5 h", "Week", "Opus week"])
        XCTAssertEqual(UsageText.windows(usage(.ok, [UsageWindow(key: "week", label: "Week", pct: 40)])).map(\.key), ["week"])
    }

    func testMaxedWeekShowsItsResetTime() {
        let utc = TimeZone(identifier: "UTC")!, us = Locale(identifier: "en_US")
        let now = ISO8601DateFormatter().date(from: "2026-12-21T12:00:00Z")!         // a Monday
        let thu2pm = ISO8601DateFormatter().date(from: "2026-12-24T14:00:00Z")!
        XCTAssertEqual(UsageText.reset(thu2pm, now: now, locale: us, timeZone: utc), "resets Thu 2 PM")
        XCTAssertEqual(UsageText.reset(thu2pm.addingTimeInterval(1800), now: now, locale: us, timeZone: utc), "resets Thu 2:30 PM")
        XCTAssertEqual(UsageText.reset(now.addingTimeInterval(5 * 3600 + 600), now: now, locale: us, timeZone: utc), "resets in 5h 10m")
        XCTAssertEqual(UsageText.reset(now.addingTimeInterval(42 * 60), now: now, locale: us, timeZone: utc), "resets in 42m")
        // A maxed window without its own time uses the helper's "room again at".
        let week = UsageWindow(key: "week", label: "Week", pct: 100, resetsAt: nil)
        XCTAssertEqual(UsageText.resetDate(week, account: usage(.limit, [week], backAt: thu2pm)), thu2pm)
        let half = UsageWindow(key: "week", label: "Week", pct: 50, resetsAt: nil)
        XCTAssertNil(UsageText.resetDate(half, account: usage(.ok, [half], backAt: thu2pm)))
    }

    // MARK: Fit / Fill memory

    func testFitDefaultsPerDeviceClass() {
        let pad = FitPreference(pad: true, defaults: defaults), phone = FitPreference(pad: false, defaults: defaults)
        XCTAssertEqual(pad.fit(landscape: false), .fit, "iPad portrait shows the whole PC screen")
        XCTAssertEqual(pad.fit(landscape: true), .fit, "iPad landscape shows the whole PC screen")
        XCTAssertEqual(phone.fit(landscape: false), .fill, "iPhone keeps Fill")
        XCTAssertEqual(phone.fit(landscape: true), .fill)
    }

    func testFitChoiceIsRememberedPerOrientation() {
        let m = ScreenModel(defaults: defaults, pad: true)
        m.orientationChanged(landscape: false)
        XCTAssertEqual(m.fit, .fit)
        m.toggleFit()                                    // the user picks Fill in portrait
        XCTAssertEqual(m.fit, .fill)
        m.orientationChanged(landscape: true)
        XCTAssertEqual(m.fit, .fit, "landscape keeps its own default")
        m.orientationChanged(landscape: false)
        XCTAssertEqual(m.fit, .fill, "portrait remembers Fill")
        // A new launch reads the same choices; the phone's are separate.
        let again = ScreenModel(defaults: defaults, pad: true)
        again.orientationChanged(landscape: false)
        XCTAssertEqual(again.fit, .fill)
        let phone = ScreenModel(defaults: defaults, pad: false)
        phone.orientationChanged(landscape: false)
        XCTAssertEqual(phone.fit, .fill)
        phone.orientationChanged(landscape: true)
        XCTAssertEqual(phone.fit, .fill)
    }

    func testMockFeedsTheStore() {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        XCTAssertEqual(store.sessions.count, 7)
        XCTAssertEqual(store.waiting.map(\.name), ["ios-build", "api-refactor"], "oldest wait first")
        XCTAssertEqual(store.accounts(.claude).count, 11)
        XCTAssertEqual(store.accounts(.codex).count, 3)
        XCTAssertEqual(store.activeAccount(.claude)?.id, "c2")
        XCTAssertNotNil(store.pc)
        XCTAssertFalse(store.actions.isEmpty)
    }

    func testAnswerSendsRoleAndClearsTheWait() {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        let api = store.sessions.first { $0.id == "s-api" }!
        store.answer(api, .always)
        guard case .answer(let id, let role, let option, let since)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        XCTAssertNil(option)
        XCTAssertEqual(id, "s-api")
        XCTAssertEqual(role, .always)
        XCTAssertEqual(since, api.waitStart)
        XCTAssertFalse(store.sessions.first { $0.id == "s-api" }!.isWaiting)
    }

    func testReplyToAQuestionAnswersIt() {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        let ios = store.sessions.first { $0.id == "s-ios" }!
        store.reply(ios, text: "yes, bump it")
        guard case .answerText(let id, let text, _)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        XCTAssertEqual(id, "s-ios")
        XCTAssertEqual(text, "yes, bump it")
    }

    func testIslandSkipsDismissedWaits() {
        let store = PitWallStore(queueStore: defaults)
        store.attach(MockPitWallSource())
        let first = store.islandSession
        XCTAssertNotNil(first)
        store.dismissIsland(first!)
        XCTAssertNotEqual(store.islandSession?.id, first?.id)
    }

    func testFirstSnapshotDoesNotNotifyButANewWaitDoes() {
        let store = PitWallStore(queueStore: defaults)
        var notified: [String] = []
        store.onNewWait = { notified.append($0.id) }
        store.attach(MockPitWallSource())
        XCTAssertEqual(notified, [])
        var s = store.sessions.first { $0.id == "s-cart" }!
        s.status = .waiting
        s.waiting = WaitingPrompt(kind: .permission, tool: "Bash", command: "rm -rf build", question: nil,
                                  options: [], since: Date())
        store.apply(.sessionUpdated(s))
        XCTAssertEqual(notified, ["s-cart"])
    }

    func testBestAccountPicksHeadroom() {
        let store = PitWallStore(queueStore: defaults)
        store.attach(MockPitWallSource())
        let best = store.bestAccount(.claude)
        XCTAssertNotNil(best)
        XCTAssertFalse(best!.active)
        XCTAssertFalse(best!.isMaxed)
        XCTAssertTrue(best!.isSignedIn)
        XCTAssertNotEqual(best!.inUseByOther, true)
    }

    func testNotificationAnswerWaitsForTheConnection() {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        let api = store.sessions.first { $0.id == "s-api" }!
        let since = api.waitStart!.timeIntervalSince1970
        mock.isConnected = false
        store.connectionChanged(connected: false)
        store.notificationAnswer(sessionId: api.id, role: .yes, since: since)
        XCTAssertEqual(store.queuedAnswers.count, 1, "kept while the PC is away")
        XCTAssertFalse(mock.sent.contains { if case .answer = $0 { return true }; return false })
        XCTAssertEqual(QueuedAnswer.load(defaults).count, 1, "kept on disk too")
        // Back: the next session list delivers it.
        mock.isConnected = true
        store.apply(.sessions(store.sessions))
        XCTAssertTrue(store.queuedAnswers.isEmpty)
        guard case .answer(let id, let role, _, _)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        XCTAssertEqual(id, api.id)
        XCTAssertEqual(role, .yes)
    }

    func testNotificationAnswerForAChangedPromptIsNotSent() {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        let api = store.sessions.first { $0.id == "s-api" }!
        mock.isConnected = false
        store.notificationAnswer(sessionId: api.id, role: .yes, since: api.waitStart!.timeIntervalSince1970 - 60)
        mock.isConnected = true
        let before = mock.sent.count
        store.apply(.sessions(store.sessions))
        XCTAssertEqual(mock.sent.count, before, "an answer for an older prompt never goes out")
        XCTAssertNotNil(store.notice, "the user is told")
        XCTAssertTrue(store.queuedAnswers.isEmpty)
    }

    private struct Gate: ConfirmGate {
        var ok: Bool
        func authenticate(reason: String, requestId: String) async -> Bool { ok }
    }

    func testFaceIDFirstThenProofWithoutASecondPrompt() async {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        store.gate = Gate(ok: true)
        let restart = store.actions.first { $0.id == "wsl.restart" }!
        let id = "req-face"
        let ok = await store.authorize(id, reason: "test")
        XCTAssertTrue(ok)
        store.run(restart, confirmed: true, requestId: id)
        // The mock answers needsConfirm; the store sends the proof request.
        for _ in 0..<20 where !mock.sent.contains(where: { if case .confirm = $0 { return true }; return false }) {
            await Task.yield()
        }
        XCTAssertTrue(mock.sent.contains { if case .confirm(let p) = $0 { return p.requestId == id }; return false })
        XCTAssertNil(store.pendingConfirm)
    }

    func testNoFaceIDNoProof() async {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        store.gate = Gate(ok: false)
        await store.forceMove(.claude, sessionId: "s-docs", name: "docs-sweep")
        XCTAssertFalse(mock.sent.contains { if case .forceMove = $0 { return true }; return false })
        XCTAssertNotNil(store.notice)
        let p = PendingConfirm(requestId: "x", kind: .action, title: "Restart", summary: nil, nonce: String(repeating: "00", count: 32))
        await store.confirmPending(p)
        XCTAssertFalse(mock.sent.contains { if case .confirm = $0 { return true }; return false })
    }

    func testSwitchAllAndUndoNeedFaceIDFirst() async {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        store.gate = Gate(ok: false)
        await store.switchAll(.claude, to: nil, label: "Claude 6")
        await store.undoSwitch(.claude, label: "Claude 1")
        await store.answerSuggestion(.claude, accept: true, label: "Claude 6")
        XCTAssertTrue(mock.sent.isEmpty || !mock.sent.contains {
            switch $0 { case .switchAll, .undoSwitch, .answerSuggestion: return true; default: return false }
        }, "nothing goes out without Face ID")
        // Declining a suggestion moves nothing: no Face ID needed.
        await store.answerSuggestion(.claude, accept: false, label: "Claude 6")
        XCTAssertTrue(mock.sent.contains { if case .answerSuggestion(_, _, false) = $0 { return true }; return false })
        store.gate = Gate(ok: true)
        await store.switchAll(.claude, to: nil, label: "Claude 6")
        guard case .switchAll(let rid, .claude, nil)? = mock.sent.last else { return XCTFail("\(mock.sent)") }
        // The host asks for the proof: it goes out at once, no second prompt.
        store.apply(.needsConfirm(PendingConfirm(requestId: rid, kind: .accounts, title: "Switch accounts", summary: nil,
                                                 nonce: String(repeating: "00", count: 32))))
        for _ in 0..<20 where !mock.sent.contains(where: { if case .confirm = $0 { return true }; return false }) {
            await Task.yield()
        }
        XCTAssertTrue(mock.sent.contains { if case .confirm(let p) = $0 { return p.requestId == rid }; return false })
        store.banner = AccountsBanner(kind: "autoSwitched", from: "c1", canUndo: true, message: "Moved")
        await store.undoSwitch(.claude, label: "Claude 1")
        XCTAssertNil(store.banner, "the banner goes away once Undo is tapped")
        XCTAssertTrue(mock.sent.contains { if case .undoSwitch(_, .claude) = $0 { return true }; return false })
    }

    func testBestAccountUsesTheOrderForNearTies() {
        let store = PitWallStore(queueStore: defaults)
        let now = Date()
        func acct(_ id: String, _ pct: Double, rank: Int) -> AgentAccount {
            var a = AgentAccount(id: id, tool: .claude, index: Int(id.dropFirst()) ?? 0, label: nil, state: .ok, plan: nil,
                                 windows: [UsageWindow(key: "week", label: "Week", pct: pct, resetsAt: now.addingTimeInterval(86400))],
                                 sessionCount: 0, waitingCount: nil, active: false, inUseByOther: false, checkedAt: now)
            a.rank = rank
            return a
        }
        var active = acct("c1", 99, rank: 0)
        active.active = true
        store.apply(.accounts([active, acct("c2", 20, rank: 3), acct("c3", 23, rank: 1), acct("c4", 50, rank: 0)]))
        // c2 has the most room; c3 is within 5 points and higher in the order.
        XCTAssertEqual(store.bestAccount(.claude)?.id, "c3")
        XCTAssertEqual(store.ordered(.claude).map(\.id), ["c1", "c4", "c3", "c2"])
        store.apply(.accounts([active, acct("c2", 10, rank: 3), acct("c3", 23, rank: 1)]))
        XCTAssertEqual(store.bestAccount(.claude)?.id, "c2", "more than 5 points ahead: most room wins")
    }

    func testLoginWarningWords() {
        let now = Date()
        var a = AgentAccount(id: "c1", tool: .claude, index: 1, label: nil, state: .ok, plan: nil, windows: [],
                             sessionCount: 0, waitingCount: nil, active: false, inUseByOther: false, checkedAt: now)
        XCTAssertNil(UsageText.loginWarning(a, now: now))
        a.loginExpiresAt = now.addingTimeInterval(6.5 * 86400)
        XCTAssertEqual(UsageText.loginWarning(a, now: now), "Sign-in ends in 6 days")
        a.loginExpiresAt = now.addingTimeInterval(30 * 86400)
        XCTAssertNil(UsageText.loginWarning(a, now: now))
        a.loginExpiresAt = now.addingTimeInterval(-60)
        XCTAssertEqual(UsageText.loginWarning(a, now: now), "Sign-in has ended")
    }

    func testUsageSourceWords() {
        let now = Date()
        var a = AgentAccount(id: "c1", tool: .claude, index: 1, label: nil, state: .ok, plan: nil,
                             windows: [UsageWindow(key: "week", label: "Week", pct: 40, resetsAt: nil),
                                       UsageWindow(key: "5h", label: "5 hours", pct: 10, resetsAt: nil)],
                             sessionCount: 0, waitingCount: nil, active: false, inUseByOther: false, checkedAt: now)
        XCTAssertNil(UsageText.source(a, now: now), "an older host says nothing about the source")
        a.windows[0].from = "pc"; a.windows[0].at = now.addingTimeInterval(-180)
        a.windows[1].from = "pc"; a.windows[1].at = now.addingTimeInterval(-180)
        XCTAssertEqual(UsageText.source(a, now: now), "From the PC · \(now.addingTimeInterval(-180).shortAge(now: now)) ago")
        XCTAssertFalse(UsageText.sourceIsOld(a, now: now))
        a.windows[1].from = "tracker"; a.windows[1].at = now.addingTimeInterval(-2 * 86400)
        let mixed = UsageText.source(a, now: now) ?? ""
        XCTAssertTrue(mixed.hasPrefix("5 h from the tracker"), mixed)
        XCTAssertTrue(mixed.contains("Week from the PC"), mixed)
        XCTAssertTrue(UsageText.sourceIsOld(a, now: now), "a two-day-old tracker number is flagged")
    }

    func testMockShowsRemoteLinksAndTheLog() {
        let store = PitWallStore(queueStore: defaults)
        let mock = MockPitWallSource()
        store.attach(mock)
        XCTAssertFalse(store.remoteLinks.isEmpty)
        XCTAssertNotNil(store.remoteLink(for: store.sessions.first { $0.id == "s-api" }!)?.url)
        store.send(.requestLog)
        XCTAssertFalse(store.accountsLog.isEmpty)
        XCTAssertEqual(store.meta[.claude]?.lastSwitch?.canUndo, true)
    }
}
