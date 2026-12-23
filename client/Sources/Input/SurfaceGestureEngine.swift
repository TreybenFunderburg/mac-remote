import CoreGraphics
import Foundation

/// What the remote surface does with a touch. Plain data, so the rules can be
/// unit-tested with made-up touches and times.
enum SurfaceEvent: Equatable {
    /// One finger moved past the slop. `delta` is finger movement in points;
    /// `at` is where the finger is now (Touch mode puts the cursor there).
    case drag(delta: CGPoint, at: CGPoint)
    /// Left click. `count` is 2 for the second tap of a double tap; its point
    /// is snapped to the first tap so Windows sees a double click.
    case tap(at: CGPoint, count: Int)
    case rightClick(at: CGPoint)
    case scroll(dx: CGFloat, dy: CGFloat, phase: UInt8)
    /// Local zoom only; never sent to the PC as Ctrl+wheel.
    case pinch(scale: CGFloat, center: CGPoint, pan: CGPoint)
    case toggleFitFill
    case toggleChrome
    case altTabBegin(forward: Bool)
    case altTabStep(forward: Bool)
    case altTabEnd
    case taskView
    case showDesktop
    case switchDesktop(next: Bool)
    /// Precision mode (magnifier). Hold 350 ms without moving to open it.
    case magnifierBegin(at: CGPoint)
    /// Finger movement while the magnifier is open (the view slows it).
    case magnifierMove(delta: CGPoint, at: CGPoint)
    /// Held still 0.6 s more: left button down; movement now drags.
    case magnifierButtonDown
    /// The finger lifted or slid off. `result` says what to do.
    case magnifierEnd(result: MagnifierResult)
}

enum MagnifierResult: Equatable {
    /// Lift = left click at the crosshair.
    case click
    /// A second finger already right-clicked; nothing more.
    case rightClicked
    /// The button was down for a drag: release it.
    case drop
    /// Slid off the picture (or the system took the touch) with no drag
    /// under way: nothing is clicked.
    case cancelled
}

struct GestureConfig {
    var slop: CGFloat = 10
    var tapMax: TimeInterval = 0.35
    var magnifierHold: TimeInterval = 0.35
    var dragHold: TimeInterval = 0.6
    /// Movement that restarts the 0.6 s hold timer inside the magnifier.
    var stillSlop: CGFloat = 6
    var doubleTapWindow: TimeInterval = 0.30
    var doubleTapRadius: CGFloat = 12
    /// A 2-finger tap waits this long for a second one (Fit/Fill toggle)
    /// before it becomes a right click.
    var twoFingerDoubleWindow: TimeInterval = 0.28
    var pinchThreshold: CGFloat = 18
    var altTabStart: CGFloat = 30
    var altTabStep: CGFloat = 60
    var swipeThreshold: CGFloat = 45
    /// iPadOS owns 4- and 5-finger swipes; only the phone uses them.
    var fourFingerDesktops = true
}

/// The gesture map of DESIGN.md section 7 plus the magnifier rules (hold
/// 350 ms = magnifier, lift = click, second-finger tap = right click, hold
/// 0.6 s more = drag). Feed it touches and call `tick` from a display link.
final class SurfaceGestureEngine {
    var config: GestureConfig
    var emit: (SurfaceEvent) -> Void = { _ in }

    private enum Phase {
        case idle
        case pending(start: CGPoint, t0: TimeInterval, last: CGPoint)
        case dragging(last: CGPoint)
        case magnifier(Magnifier)
        case multi(Multi)
        /// The gesture is over but fingers are still down; ignore them.
        case finished
    }

    private struct Magnifier {
        var last: CGPoint
        var stillAnchor: CGPoint
        var stillSince: TimeInterval
        var buttonDown = false
        var rightClicked = false
        var secondFinger: (id: Int, start: CGPoint, t0: TimeInterval)?
    }

    private struct Multi {
        enum Kind { case undecided, scroll, pinch, swipe3, swipe4, done }
        var kind: Kind = .undecided
        var t0: TimeInterval
        var maxCount: Int
        var startCentroid: CGPoint
        var lastCentroid: CGPoint
        var startSpread: CGFloat
        var lastSpread: CGFloat
        var drifted = false
        var altTabOrigin: CGFloat?
        var altTabForward = true
        var fired = false
    }

    private var phase: Phase = .idle
    private var touches: [Int: CGPoint] = [:]
    private var lastTap: (point: CGPoint, time: TimeInterval)?
    private var pendingRightClick: (point: CGPoint, time: TimeInterval)?

    init(config: GestureConfig = GestureConfig()) { self.config = config }

    var isMagnifierOpen: Bool { if case .magnifier = phase { return true }; return false }
    var touchCount: Int { touches.count }
    /// A two-finger tap is waiting out the double-tap window; `tick` must keep
    /// running after the fingers lift, or the right click never fires.
    var hasPendingTimer: Bool { pendingRightClick != nil }

    // MARK: Touches

    func began(_ id: Int, at p: CGPoint, time t: TimeInterval) {
        touches[id] = p
        switch phase {
        case .idle:
            phase = touches.count == 1 ? .pending(start: p, t0: t, last: p) : .multi(makeMulti(t))
        case .pending, .dragging:
            phase = .multi(makeMulti(t))
        case .magnifier(var m):
            if m.secondFinger == nil { m.secondFinger = (id, p, t) }
            phase = .magnifier(m)
        case .multi(var m):
            m.maxCount = max(m.maxCount, touches.count)
            m.lastCentroid = centroid()
            m.lastSpread = spread()
            if m.kind == .undecided { m.startCentroid = m.lastCentroid; m.startSpread = m.lastSpread }
            phase = .multi(m)
        case .finished:
            break
        }
    }

    func moved(_ id: Int, at p: CGPoint, time t: TimeInterval) {
        guard touches[id] != nil else { return }
        touches[id] = p
        switch phase {
        case .pending(let start, let t0, _):
            if dist(p, start) > config.slop {
                phase = .dragging(last: p)
                emit(.drag(delta: CGPoint(x: p.x - start.x, y: p.y - start.y), at: p))
            } else {
                phase = .pending(start: start, t0: t0, last: p)
            }
        case .dragging(let last):
            phase = .dragging(last: p)
            emit(.drag(delta: CGPoint(x: p.x - last.x, y: p.y - last.y), at: p))
        case .magnifier(var m):
            if let second = m.secondFinger, second.id == id { phase = .magnifier(m); return }
            let delta = CGPoint(x: p.x - m.last.x, y: p.y - m.last.y)
            m.last = p
            if dist(p, m.stillAnchor) > config.stillSlop {
                m.stillAnchor = p
                m.stillSince = t
            }
            phase = .magnifier(m)
            emit(.magnifierMove(delta: delta, at: p))
        case .multi(var m):
            movedMulti(&m)
            phase = .multi(m)
        case .idle, .finished:
            break
        }
    }

    func ended(_ id: Int, at p: CGPoint, time t: TimeInterval) {
        guard touches[id] != nil else { return }
        touches[id] = p
        defer {
            touches.removeValue(forKey: id)
            if touches.isEmpty { phase = .idle }
        }
        switch phase {
        case .pending(let start, _, _):
            emitTap(at: start, time: t)
            phase = .finished
        case .dragging:
            phase = .finished
        case .magnifier(var m):
            if let second = m.secondFinger, second.id == id {
                if t - second.t0 <= config.tapMax, dist(p, second.start) <= config.slop, !m.buttonDown {
                    m.rightClicked = true
                    emit(.rightClick(at: m.last))
                }
                m.secondFinger = nil
                phase = .magnifier(m)
                return
            }
            let result: MagnifierResult = m.buttonDown ? .drop : (m.rightClicked ? .rightClicked : .click)
            emit(.magnifierEnd(result: result))
            phase = .finished
        case .multi(var m):
            if touches.count == 1 { finishMulti(&m, time: t) }
            phase = .multi(m)
        case .idle, .finished:
            break
        }
    }

    /// The system took the touches, or the finger slid off the picture.
    func cancelAll() {
        switch phase {
        case .magnifier(let m):
            // A drag in progress still lets go of the button on the PC;
            // otherwise nothing is clicked.
            emit(.magnifierEnd(result: m.buttonDown ? .drop : .cancelled))
        case .multi(let m):
            if m.kind == .scroll { emit(.scroll(dx: 0, dy: 0, phase: 4)) }
            if m.altTabOrigin != nil { emit(.altTabEnd) }
        default:
            break
        }
        touches.removeAll()
        phase = .idle
    }

    /// Timers: the magnifier hold, the drag hold and the delayed right click.
    func tick(time t: TimeInterval) {
        if let pending = pendingRightClick, t - pending.time >= config.twoFingerDoubleWindow {
            pendingRightClick = nil
            emit(.rightClick(at: pending.point))
        }
        switch phase {
        case .pending(_, let t0, let last) where t - t0 >= config.magnifierHold:
            phase = .magnifier(Magnifier(last: last, stillAnchor: last, stillSince: t))
            emit(.magnifierBegin(at: last))
        case .magnifier(var m) where !m.buttonDown && !m.rightClicked && m.secondFinger == nil
                && t - m.stillSince >= config.dragHold:
            m.buttonDown = true
            phase = .magnifier(m)
            emit(.magnifierButtonDown)
        default:
            break
        }
    }

    // MARK: Helpers

    private func emitTap(at p: CGPoint, time t: TimeInterval) {
        if let last = lastTap, t - last.time <= config.doubleTapWindow, dist(p, last.point) <= config.doubleTapRadius {
            emit(.tap(at: last.point, count: 2))
            lastTap = nil
        } else {
            emit(.tap(at: p, count: 1))
            lastTap = (p, t)
        }
    }

    private func makeMulti(_ t: TimeInterval) -> Multi {
        let c = centroid()
        return Multi(t0: t, maxCount: touches.count, startCentroid: c, lastCentroid: c,
                     startSpread: spread(), lastSpread: spread())
    }

    private func movedMulti(_ m: inout Multi) {
        let c = centroid()
        let s = spread()
        let total = CGPoint(x: c.x - m.startCentroid.x, y: c.y - m.startCentroid.y)
        if hypot(total.x, total.y) > config.slop || abs(s - m.startSpread) > config.slop { m.drifted = true }
        let count = touches.count
        if m.kind == .undecided {
            if count == 2 {
                if abs(s - m.startSpread) > config.pinchThreshold && abs(s - m.startSpread) > hypot(total.x, total.y) {
                    m.kind = .pinch
                } else if hypot(total.x, total.y) > config.slop {
                    m.kind = .scroll
                    emit(.scroll(dx: 0, dy: 0, phase: 1))
                }
            } else if count == 3 {
                m.kind = .swipe3
            } else if count >= 4 {
                m.kind = .swipe4
            }
        }
        switch m.kind {
        case .scroll where count == 2:
            emit(.scroll(dx: c.x - m.lastCentroid.x, dy: c.y - m.lastCentroid.y, phase: 2))
        case .pinch where count == 2:
            let scale = m.lastSpread > 0 ? s / m.lastSpread : 1
            emit(.pinch(scale: scale, center: c, pan: CGPoint(x: c.x - m.lastCentroid.x, y: c.y - m.lastCentroid.y)))
        case .swipe3 where count == 3:
            if let origin = m.altTabOrigin {
                let step = c.x - origin
                if abs(step) >= config.altTabStep {
                    let forward = step > 0
                    m.altTabOrigin = c.x
                    emit(.altTabStep(forward: forward))
                }
            } else if !m.fired {
                if abs(total.x) > config.altTabStart && abs(total.x) > abs(total.y) {
                    m.altTabOrigin = c.x
                    m.altTabForward = total.x > 0
                    emit(.altTabBegin(forward: m.altTabForward))
                } else if abs(total.y) > config.swipeThreshold && abs(total.y) > abs(total.x) {
                    m.fired = true
                    emit(total.y < 0 ? .taskView : .showDesktop)
                }
            }
        case .swipe4 where count >= 4:
            if config.fourFingerDesktops, !m.fired, abs(total.x) > config.swipeThreshold, abs(total.x) > abs(total.y) {
                m.fired = true
                emit(.switchDesktop(next: total.x < 0))
            }
        default:
            break
        }
        m.lastCentroid = c
        m.lastSpread = s
    }

    private func finishMulti(_ m: inout Multi, time t: TimeInterval) {
        defer { m.kind = .done }
        switch m.kind {
        case .scroll:
            emit(.scroll(dx: 0, dy: 0, phase: 4))
        case .swipe3:
            if m.altTabOrigin != nil { emit(.altTabEnd) }
            else if !m.fired && !m.drifted && t - m.t0 <= config.tapMax { emit(.toggleChrome) }
        case .undecided:
            guard !m.drifted, t - m.t0 <= config.tapMax else { break }
            if m.maxCount == 2 {
                if let pending = pendingRightClick, t - pending.time < config.twoFingerDoubleWindow {
                    pendingRightClick = nil
                    emit(.toggleFitFill)
                } else {
                    pendingRightClick = (m.startCentroid, t)
                }
            } else if m.maxCount == 3 {
                emit(.toggleChrome)
            }
        default:
            break
        }
    }

    private func centroid() -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        let sum = touches.values.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(touches.count), y: sum.y / CGFloat(touches.count))
    }

    private func spread() -> CGFloat {
        guard touches.count > 1 else { return 0 }
        let c = centroid()
        return touches.values.reduce(0) { $0 + hypot($1.x - c.x, $1.y - c.y) } / CGFloat(touches.count)
    }

    private func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
