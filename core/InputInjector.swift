import Foundation
import CoreGraphics
import AppKit

/// Synthesizes mouse and keyboard events. Requires Accessibility permission —
/// CGEvent.post() is silently dropped without it (no error, events just vanish).
final class InputInjector {

    private let source = CGEventSource(stateID: .combinedSessionState)
    private var leftDown = false
    private var rightDown = false
    private var currentModifiers: CGEventFlags = []

    /// Display bounds in *points* — CGEvent positions are points, while
    /// ScreenCaptureKit reports pixels. Conflating them breaks cursor mapping
    /// on Retina displays by exactly the backing scale factor.
    private var displayBounds: CGRect {
        CGDisplayBounds(CGMainDisplayID())
    }

    /// Last known cursor position, so clicks land where the finger left off.
    private var cursor: CGPoint = .zero

    init() {
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents],
            state: .eventSuppressionStateSuppressionInterval)
        cursor = CGPoint(x: displayBounds.midX, y: displayBounds.midY)
    }

    // MARK: - Mouse

    /// `nx`/`ny` are normalized 0...1 in the captured display's space.
    func moveCursor(nx: Float, ny: Float) {
        let b = displayBounds
        let p = CGPoint(
            x: b.minX + CGFloat(max(0, min(1, nx))) * b.width,
            y: b.minY + CGFloat(max(0, min(1, ny))) * b.height)
        cursor = p
        let type: CGEventType = leftDown ? .leftMouseDragged
                              : (rightDown ? .rightMouseDragged : .mouseMoved)
        let button: CGMouseButton = rightDown ? .right : .left
        post(type: type, at: p, button: button)
    }

    /// Relative nudge in points — trackpad mode. Carries explicit deltas so
    /// apps that read mouse deltas (games, 3D viewports) behave correctly;
    /// position alone is not enough for them.
    func nudgeCursor(dx: Float, dy: Float) {
        let b = displayBounds
        let p = CGPoint(
            x: max(b.minX, min(b.maxX - 1, cursor.x + CGFloat(dx))),
            y: max(b.minY, min(b.maxY - 1, cursor.y + CGFloat(dy))))
        cursor = p

        let type: CGEventType = leftDown ? .leftMouseDragged
                              : (rightDown ? .rightMouseDragged : .mouseMoved)
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: p,
                                  mouseButton: leftDown ? .left : .right) else { return }
        event.flags = currentModifiers
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        event.post(tap: .cghidEventTap)
    }

    /// Phased scroll. macOS distinguishes a trackpad's phased scroll stream
    /// from a mouse wheel's discrete clicks; without phase you lose momentum
    /// and rubber-banding, and it feels wrong even at identical deltas.
    func scrollPhased(dx: Float, dy: Float, phase: UInt8, modifiers: UInt16 = 0) {
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: Int32(clamping: Int(dy)),
                                  wheel2: Int32(clamping: Int(dx)),
                                  wheel3: 0) else { return }
        // Carried per-event rather than read from held state: pinch-to-zoom is
        // Cmd+scroll, and it must not depend on a stray modifier being latched.
        event.flags = modifiers == 0 ? currentModifiers : Self.flags(from: modifiers)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.post(tap: .cghidEventTap)
    }

    func mouseDown(_ button: MouseButton, nx: Float?, ny: Float?) {
        if let nx, let ny { moveCursorSilently(nx: nx, ny: ny) }
        switch button {
        case .left:
            leftDown = true
            post(type: .leftMouseDown, at: cursor, button: .left)
        case .right:
            rightDown = true
            post(type: .rightMouseDown, at: cursor, button: .right)
        }
    }

    func mouseUp(_ button: MouseButton, nx: Float?, ny: Float?) {
        if let nx, let ny { moveCursorSilently(nx: nx, ny: ny) }
        switch button {
        case .left:
            leftDown = false
            post(type: .leftMouseUp, at: cursor, button: .left)
        case .right:
            rightDown = false
            post(type: .rightMouseUp, at: cursor, button: .right)
        }
    }

    func scroll(dx: Float, dy: Float) {
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: Int32(clamping: Int(dy)),
                                  wheel2: Int32(clamping: Int(dx)),
                                  wheel3: 0) else { return }
        event.flags = currentModifiers
        event.post(tap: .cghidEventTap)
    }

    private func moveCursorSilently(nx: Float, ny: Float) {
        let b = displayBounds
        cursor = CGPoint(
            x: b.minX + CGFloat(max(0, min(1, nx))) * b.width,
            y: b.minY + CGFloat(max(0, min(1, ny))) * b.height)
    }

    private func post(type: CGEventType, at point: CGPoint, button: CGMouseButton) {
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: point,
                                  mouseButton: button) else { return }
        event.flags = currentModifiers
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Keyboard

    /// `modifiers` is a bitmask from the client: 1=cmd 2=shift 4=option 8=control
    static func flags(from modifiers: UInt16) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers & 1 != 0 { flags.insert(.maskCommand) }
        if modifiers & 2 != 0 { flags.insert(.maskShift) }
        if modifiers & 4 != 0 { flags.insert(.maskAlternate) }
        if modifiers & 8 != 0 { flags.insert(.maskControl) }
        return flags
    }

    func key(down: Bool, keyCode: UInt16, modifiers: UInt16) {
        let flags = Self.flags(from: modifiers)
        currentModifiers = flags

        // Real modifier key events, not just flags. System-level shortcut
        // handlers watch for actual modifier keystrokes, and flags alone are
        // silently ignored by some of them.
        let modifierKeys: [(UInt16, CGKeyCode)] = [(1, 55), (2, 56), (4, 58), (8, 59)]

        if down {
            for (bit, code) in modifierKeys where modifiers & bit != 0 {
                let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
                e?.flags = flags
                e?.post(tap: .cghidEventTap)
            }
        }

        if let event = CGEvent(keyboardEventSource: source,
                               virtualKey: CGKeyCode(keyCode),
                               keyDown: down) {
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }

        if !down {
            for (bit, code) in modifierKeys.reversed() where modifiers & bit != 0 {
                let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
                e?.flags = []
                e?.post(tap: .cghidEventTap)
            }
            // Release the latch. Leaving it set meant every subsequent click
            // carried the modifier — after one Ctrl+Arrow, plain taps were
            // arriving as Ctrl+click, which macOS treats as a right-click.
            currentModifiers = []
        }
    }

    /// Types arbitrary text without needing a keycode map — the only sane way to
    /// handle an iOS soft keyboard, which gives us characters, not scan codes.
    func type(text: String) {
        for scalarChunk in text.chunked(by: 20) {
            guard let down = CGEvent(keyboardEventSource: source,
                                     virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source,
                                   virtualKey: 0, keyDown: false) else { continue }
            var utf16 = Array(scalarChunk.utf16)
            down.keyboardSetUnicodeString(stringLength: utf16.count,
                                          unicodeString: &utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count,
                                        unicodeString: &utf16)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}

private extension String {
    func chunked(by size: Int) -> [String] {
        guard count > size else { return isEmpty ? [] : [self] }
        var out: [String] = []
        var current = ""
        for ch in self {
            current.append(ch)
            if current.count == size { out.append(current); current = "" }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}
