import Foundation
import ApplicationServices

/// Watches whether the Mac's focused UI element accepts typed text, so the
/// phone can raise its keyboard automatically.
///
/// Uses the Accessibility API, which needs the same permission the input
/// injection already requires — no additional grant.
final class FocusMonitor {

    /// Called with the new value only when it changes.
    var onChange: ((Bool) -> Void)?

    private let systemWide = AXUIElementCreateSystemWide()
    private let queue = DispatchQueue(label: "macremote.focus", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastValue: Bool?

    init() {
        // Without a timeout, querying an app that is busy or beachballing
        // blocks this thread indefinitely.
        AXUIElementSetMessagingTimeout(systemWide, 0.25)
    }

    /// Polled rather than observed: AXObserver notifications are per-process
    /// and would mean attaching to every app the user switches to, including
    /// ones that spawn mid-session. Polling is far simpler and, at this
    /// interval, cheap.
    func start() {
        stop()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.6)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let value = self.isTextInputFocused()
            guard value != self.lastValue else { return }
            self.lastValue = value
            self.onChange?(value)
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        lastValue = nil
    }

    // MARK: - Detection

    private func isTextInputFocused() -> Bool {
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &focused) == .success,
              CFGetTypeID(focused as CFTypeRef) == AXUIElementGetTypeID()
        else { return false }

        let element = focused as! AXUIElement

        var roleRef: AnyObject?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? ""

        // Native text controls answer directly.
        switch role {
        case kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole:
            return true
        case kAXStaticTextRole, kAXButtonRole, kAXMenuItemRole, kAXImageRole:
            return false
        default:
            break
        }

        // Web inputs and custom editors report assorted roles, so fall back to
        // the behavioural test: a focused element whose value is a settable
        // string is something you can type into. Checking the value is a string
        // matters — sliders and steppers also have settable values.
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(
                element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }

        var valueRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
                element, kAXValueAttribute as CFString, &valueRef) == .success
        else { return false }

        return valueRef is String
    }
}
