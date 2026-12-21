import UIKit
import SwiftUI

/// A Magic Trackpad surface.
///
/// Built on raw touch handling rather than UIGestureRecognizers: a trackpad
/// needs exact finger counts and precise per-frame deltas, and overlapping
/// recognizers (pan-1 vs pan-2 vs pinch) spend their time failing each other
/// out, which shows up as dropped first-movement and misread taps.
final class TrackpadView: UIView {

    // MARK: Callbacks

    var onMove: ((Float, Float) -> Void)?
    var onScroll: ((Float, Float, UInt8) -> Void)?       // dx, dy, phase
    var onClick: ((MouseButton) -> Void)?
    var onButtonDown: ((MouseButton) -> Void)?
    var onButtonUp: ((MouseButton) -> Void)?
    var onZoom: ((Float) -> Void)?                        // magnification delta
    var onSwipe: ((Int, SwipeDirection) -> Void)?         // finger count, direction

    enum SwipeDirection { case up, down, left, right }

    // MARK: Tuning

    /// Pointer acceleration. macOS applies a velocity-dependent gain so slow
    /// movement is precise and fast movement crosses the screen; a flat
    /// multiplier feels either sluggish or uncontrollable, never both right.
    private let baseGain: CGFloat = 1.6
    private let accelFactor: CGFloat = 0.055
    private let maxGain: CGFloat = 6.0

    private let tapMaxDuration: TimeInterval = 0.30
    private let tapMaxDrift: CGFloat = 12.0
    private let swipeThreshold: CGFloat = 55.0
    private let pinchThreshold: CGFloat = 18.0

    // MARK: State

    private var touchStart: [ObjectIdentifier: CGPoint] = [:]
    private var gestureOrigin: CGPoint = .zero
    private var lastCentroid: CGPoint = .zero
    private var lastSpread: CGFloat = 0
    private var gestureStart = Date()
    private var maxTouchCount = 0
    private var hasDrifted = false
    private var scrolling = false
    private var zooming = false
    private var swipeFired = false
    private var lastMoveTime = CFAbsoluteTimeGetCurrent()

    /// Set while a one-finger drag is holding the left button (drag lock).
    private var buttonHeld = false
    private var dragLockArmed = false
    private var lastTapEnd = Date.distantPast

    // MARK: Haptics

    // Prepared up front: an unprepared generator has a noticeable first-fire
    // delay, which on a click reads as the trackpad being unresponsive.
    private let clickDown = UIImpactFeedbackGenerator(style: .rigid)
    private let clickUp = UIImpactFeedbackGenerator(style: .soft)
    private let gestureTick = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(white: 0.10, alpha: 1.0)
        [clickDown, clickUp, gestureTick].forEach { $0.prepare() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - Touch handling

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let all = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }
            ?? touches

        if touchStart.isEmpty {
            gestureStart = Date()
            gestureOrigin = .zero
            maxTouchCount = 0
            hasDrifted = false
            scrolling = false
            zooming = false
            swipeFired = false
            // A new touch landing right after a tap means tap-tap-hold: the
            // macOS drag-lock idiom.
            dragLockArmed = Date().timeIntervalSince(lastTapEnd) < 0.30
        }

        for t in all { touchStart[ObjectIdentifier(t)] = t.location(in: self) }
        maxTouchCount = max(maxTouchCount, all.count)
        lastCentroid = centroid(of: all)
        if gestureOrigin == .zero { gestureOrigin = lastCentroid }
        lastSpread = spread(of: all)

        if dragLockArmed && all.count == 1 && !buttonHeld {
            buttonHeld = true
            onButtonDown?(.left)
            clickDown.impactOccurred()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let all = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }
            ?? touches
        guard !all.isEmpty else { return }

        let c = centroid(of: all)
        var delta = CGPoint(x: c.x - lastCentroid.x, y: c.y - lastCentroid.y)
        lastCentroid = c

        // Drift is measured from where the gesture started, not per-event. A
        // per-event threshold this tight was tripped by ordinary finger roll,
        // so almost every tap was being discarded as a drag.
        if hypot(c.x - gestureOrigin.x, c.y - gestureOrigin.y) > tapMaxDrift {
            hasDrifted = true
        }
        maxTouchCount = max(maxTouchCount, all.count)

        switch all.count {
        case 1:
            let now = CFAbsoluteTimeGetCurrent()
            let dt = max(now - lastMoveTime, 1.0 / 240.0)
            lastMoveTime = now
            let speed = hypot(delta.x, delta.y) / CGFloat(dt)   // points/sec
            let gain = min(baseGain + accelFactor * sqrt(speed), maxGain)
            onMove?(Float(delta.x * gain), Float(delta.y * gain))

        case 2:
            // Two fingers are either a scroll or a pinch. Decide by which
            // dominates and then commit, so a gesture never oscillates midway.
            let newSpread = spread(of: all)
            let spreadDelta = newSpread - lastSpread

            if !scrolling && !zooming {
                if abs(spreadDelta) > pinchThreshold
                    && abs(spreadDelta) > hypot(delta.x, delta.y) {
                    zooming = true
                } else if hypot(delta.x, delta.y) > 2 {
                    scrolling = true
                    onScroll?(0, 0, 1)   // phase: began
                }
            }

            if zooming {
                onZoom?(Float(spreadDelta))
            } else if scrolling {
                // Natural scrolling: content follows the fingers.
                onScroll?(Float(delta.x), Float(delta.y), 2)   // phase: changed
            }
            lastSpread = newSpread

        case 3, 4:
            guard !swipeFired else { break }
            // Measure from the gesture's origin, not the last frame, so a slow
            // deliberate swipe registers the same as a flick.
            let origin = averageStart(of: all)
            let total = CGPoint(x: c.x - origin.x, y: c.y - origin.y)
            guard max(abs(total.x), abs(total.y)) > swipeThreshold else { break }

            let direction: SwipeDirection = abs(total.x) > abs(total.y)
                ? (total.x > 0 ? .right : .left)
                : (total.y > 0 ? .down : .up)
            swipeFired = true
            gestureTick.impactOccurred(intensity: 0.7)
            onSwipe?(all.count, direction)

        default:
            break
        }

        delta = .zero
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let remaining = event?.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled
        } ?? []

        if scrolling && remaining.isEmpty {
            onScroll?(0, 0, 4)   // phase: ended — lets macOS run momentum
        }

        if remaining.isEmpty {
            finishGesture()
        } else {
            lastCentroid = centroid(of: remaining)
            lastSpread = spread(of: remaining)
        }

        for t in touches { touchStart.removeValue(forKey: ObjectIdentifier(t)) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if buttonHeld {
            buttonHeld = false
            onButtonUp?(.left)
        }
        touchStart.removeAll()
        gestureOrigin = .zero
        scrolling = false
        zooming = false
    }

    private func finishGesture() {
        defer {
            touchStart.removeAll()
            gestureOrigin = .zero
            scrolling = false
            zooming = false
            swipeFired = false
            dragLockArmed = false
        }

        if buttonHeld {
            buttonHeld = false
            onButtonUp?(.left)
            clickUp.impactOccurred(intensity: 0.6)
            return
        }

        let duration = Date().timeIntervalSince(gestureStart)
        guard duration < tapMaxDuration, !hasDrifted, !swipeFired else { return }

        switch maxTouchCount {
        case 1:
            onClick?(.left)
            clickDown.impactOccurred()
            lastTapEnd = Date()
        case 2:
            // Two-finger tap is secondary click on macOS.
            onClick?(.right)
            clickDown.impactOccurred(intensity: 0.85)
        default:
            break
        }
    }

    // MARK: - Geometry helpers

    private func centroid(of touches: some Collection<UITouch>) -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var sum = CGPoint.zero
        for t in touches {
            let p = t.location(in: self)
            sum.x += p.x; sum.y += p.y
        }
        return CGPoint(x: sum.x / CGFloat(touches.count),
                       y: sum.y / CGFloat(touches.count))
    }

    private func averageStart(of touches: some Collection<UITouch>) -> CGPoint {
        var sum = CGPoint.zero
        var n = 0
        for t in touches {
            guard let s = touchStart[ObjectIdentifier(t)] else { continue }
            sum.x += s.x; sum.y += s.y; n += 1
        }
        guard n > 0 else { return lastCentroid }
        return CGPoint(x: sum.x / CGFloat(n), y: sum.y / CGFloat(n))
    }

    /// Mean distance of touches from their centroid — a finger-count-agnostic
    /// stand-in for pinch distance.
    private func spread(of touches: some Collection<UITouch>) -> CGFloat {
        guard touches.count > 1 else { return 0 }
        let c = centroid(of: touches)
        var total: CGFloat = 0
        for t in touches {
            let p = t.location(in: self)
            total += hypot(p.x - c.x, p.y - c.y)
        }
        return total / CGFloat(touches.count)
    }
}
