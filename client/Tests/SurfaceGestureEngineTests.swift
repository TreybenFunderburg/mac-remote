import XCTest
@testable import MacRemote

final class SurfaceGestureEngineTests: XCTestCase {
    private var engine: SurfaceGestureEngine!
    private var events: [SurfaceEvent] = []

    override func setUp() {
        engine = SurfaceGestureEngine()
        events = []
        engine.emit = { [unowned self] in self.events.append($0) }
    }

    private func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    /// Runs the display-link timers from `from` to `to` at 120 Hz.
    private func run(_ from: TimeInterval, _ to: TimeInterval) {
        var t = from
        while t <= to { engine.tick(time: t); t += 1.0 / 120 }
    }

    func testTapIsALeftClick() {
        engine.began(1, at: p(100, 100), time: 0)
        run(0, 0.1)
        engine.ended(1, at: p(101, 100), time: 0.12)
        XCTAssertEqual(events, [.tap(at: p(100, 100), count: 1)])
    }

    func testDoubleTap() {
        engine.began(1, at: p(100, 100), time: 0)
        engine.ended(1, at: p(100, 100), time: 0.08)
        engine.began(1, at: p(104, 102), time: 0.2)
        engine.ended(1, at: p(104, 102), time: 0.26)
        XCTAssertEqual(events.last, .tap(at: p(100, 100), count: 2))
    }

    func testDragMovesWithoutClicking() {
        engine.began(1, at: p(100, 100), time: 0)
        engine.moved(1, at: p(130, 100), time: 0.05)
        engine.moved(1, at: p(150, 110), time: 0.1)
        engine.ended(1, at: p(150, 110), time: 0.15)
        XCTAssertEqual(events, [.drag(delta: p(30, 0), at: p(130, 100)), .drag(delta: p(20, 10), at: p(150, 110))])
    }

    func testHold350msOpensMagnifierAndLiftClicks() {
        engine.began(1, at: p(200, 300), time: 0)
        run(0, 0.34)
        XCTAssertFalse(engine.isMagnifierOpen)
        run(0.34, 0.36)
        XCTAssertTrue(engine.isMagnifierOpen)
        XCTAssertEqual(events, [.magnifierBegin(at: p(200, 300))])
        engine.moved(1, at: p(220, 300), time: 0.4)
        engine.ended(1, at: p(220, 300), time: 0.5)
        XCTAssertEqual(events.last, .magnifierEnd(result: .click))
        XCTAssertFalse(events.contains(.magnifierButtonDown))
    }

    func testSecondFingerTapInMagnifierIsRightClick() {
        engine.began(1, at: p(200, 300), time: 0)
        run(0, 0.4)
        engine.began(2, at: p(300, 320), time: 0.45)
        engine.ended(2, at: p(300, 320), time: 0.55)
        XCTAssertEqual(events.last, .rightClick(at: p(200, 300)))
        engine.ended(1, at: p(200, 300), time: 0.7)
        XCTAssertEqual(events.last, .magnifierEnd(result: .rightClicked))
    }

    func testHoldingStill0_6sMoreStartsADrag() {
        engine.began(1, at: p(200, 300), time: 0)
        run(0, 0.36)
        XCTAssertTrue(engine.isMagnifierOpen)
        run(0.36, 0.9)
        XCTAssertFalse(events.contains(.magnifierButtonDown))
        run(0.9, 1.0)
        XCTAssertTrue(events.contains(.magnifierButtonDown))
        engine.moved(1, at: p(260, 300), time: 1.1)
        engine.ended(1, at: p(260, 300), time: 1.2)
        XCTAssertEqual(events.last, .magnifierEnd(result: .drop))
    }

    func testMovingInMagnifierRestartsTheDragTimer() {
        engine.began(1, at: p(200, 300), time: 0)
        run(0, 0.36)
        engine.moved(1, at: p(230, 300), time: 0.8)   // moved before 0.6 s of stillness
        run(0.8, 1.3)
        XCTAssertFalse(events.contains(.magnifierButtonDown))
        run(1.3, 1.45)
        XCTAssertTrue(events.contains(.magnifierButtonDown))
    }

    func testTwoFingerTapIsARightClickAfterTheWindow() {
        engine.began(1, at: p(100, 100), time: 0)
        engine.began(2, at: p(160, 100), time: 0.01)
        engine.ended(1, at: p(100, 100), time: 0.1)
        engine.ended(2, at: p(160, 100), time: 0.11)
        XCTAssertTrue(events.isEmpty)
        run(0.12, 0.5)
        XCTAssertEqual(events, [.rightClick(at: p(130, 100))])
    }

    /// The view stops its display link when no finger is down; the pending
    /// right click must keep it running or it never fires.
    func testPendingRightClickKeepsTheTimerAlive() {
        engine.began(1, at: p(100, 100), time: 0)
        engine.began(2, at: p(160, 100), time: 0.01)
        engine.ended(1, at: p(100, 100), time: 0.1)
        engine.ended(2, at: p(160, 100), time: 0.11)
        XCTAssertEqual(engine.touchCount, 0)
        XCTAssertTrue(engine.hasPendingTimer)
        run(0.12, 0.5)
        XCTAssertFalse(engine.hasPendingTimer)
    }

    /// A second two-finger tap long after the first is a new right click,
    /// not Fit/Fill.
    func testLateSecondTwoFingerTapIsNotFitFill() {
        for t in [0.0, 2.0] {
            engine.began(1, at: p(100, 100), time: t)
            engine.began(2, at: p(160, 100), time: t + 0.01)
            engine.ended(1, at: p(100, 100), time: t + 0.08)
            engine.ended(2, at: p(160, 100), time: t + 0.09)
        }
        XCTAssertFalse(events.contains(.toggleFitFill))
    }

    func testTwoFingerDoubleTapTogglesFitFill() {
        for (t, _) in [(0.0, 1), (0.2, 2)] {
            engine.began(1, at: p(100, 100), time: t)
            engine.began(2, at: p(160, 100), time: t + 0.01)
            engine.ended(1, at: p(100, 100), time: t + 0.08)
            engine.ended(2, at: p(160, 100), time: t + 0.09)
            run(t + 0.1, t + 0.15)
        }
        run(0.4, 0.8)
        XCTAssertEqual(events, [.toggleFitFill])
    }

    func testTwoFingerPanScrollsWithPhases() {
        engine.began(1, at: p(100, 100), time: 0)
        engine.began(2, at: p(160, 100), time: 0)
        engine.moved(1, at: p(100, 130), time: 0.05)
        engine.moved(2, at: p(160, 130), time: 0.05)
        engine.ended(1, at: p(100, 130), time: 0.1)
        engine.ended(2, at: p(160, 130), time: 0.1)
        guard case .scroll(_, _, 1)? = events.first else { return XCTFail("no began phase: \(events)") }
        guard case .scroll(_, _, 4)? = events.last else { return XCTFail("no ended phase: \(events)") }
        XCTAssertTrue(events.contains { if case .scroll(_, _, 2) = $0 { return true }; return false })
    }

    func testThreeFingerHorizontalSwipeIsAltTab() {
        for i in 1...3 { engine.began(i, at: p(CGFloat(100 + i * 40), 300), time: 0) }
        for x in stride(from: 10, through: 140, by: 10) {
            for i in 1...3 { engine.moved(i, at: p(CGFloat(100 + i * 40 + x), 300), time: 0.01 * Double(x)) }
        }
        for i in 1...3 { engine.ended(i, at: p(CGFloat(240 + i * 40), 300), time: 1.5) }
        XCTAssertEqual(events.first, .altTabBegin(forward: true))
        XCTAssertTrue(events.contains(.altTabStep(forward: true)))
        XCTAssertEqual(events.last, .altTabEnd)
    }

    func testThreeFingerTapTogglesChrome() {
        for i in 1...3 { engine.began(i, at: p(CGFloat(100 + i * 40), 300), time: 0) }
        for i in 1...3 { engine.ended(i, at: p(CGFloat(100 + i * 40), 300), time: 0.1) }
        XCTAssertEqual(events, [.toggleChrome])
    }

    func testThreeFingerSwipeUpIsTaskView() {
        for i in 1...3 { engine.began(i, at: p(CGFloat(100 + i * 40), 400), time: 0) }
        for y in stride(from: 10, through: 80, by: 10) {
            for i in 1...3 { engine.moved(i, at: p(CGFloat(100 + i * 40), CGFloat(400 - y)), time: 0.01 * Double(y)) }
        }
        XCTAssertEqual(events, [.taskView])
    }

    func testCancelClosesMagnifier() {
        engine.began(1, at: p(200, 300), time: 0)
        run(0, 0.4)
        engine.cancelAll()
        XCTAssertEqual(events.last, .magnifierEnd(result: .cancelled))
        XCTAssertFalse(engine.isMagnifierOpen)
    }

    /// Sliding off the picture mid-drag must still release the PC's button.
    func testCancelDuringDragDropsTheButton() {
        engine.began(1, at: p(200, 300), time: 0)
        run(0, 1.0)
        XCTAssertEqual(events.last, .magnifierButtonDown)
        engine.cancelAll()
        XCTAssertEqual(events.last, .magnifierEnd(result: .drop))
    }
}
